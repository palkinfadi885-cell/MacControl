import AppKit
import Darwin
import MacControlCore

@main
@MainActor
enum MacControlApp {
    static func main() {
        let fixture = CommandLine.arguments.contains("--benchmark-fixture")
        let directory = fixture
            ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            : AppDelegate.configurationDirectory
        defer { if fixture { try? FileManager.default.removeItem(at: directory) } }
        let lockName = fixture ? "MacControlHost-benchmark.lock" : "MacControlHost.lock"
        let lockURL = FileManager.default.temporaryDirectory.appendingPathComponent(lockName)
        let lock = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard lock >= 0 else {
            FileHandle.standardError.write(Data("Mac Control 无法打开实例锁。\n".utf8))
            return
        }
        defer { Darwin.close(lock) }
        guard Darwin.lockf(lock, F_TLOCK, 0) == 0 else { return }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let host = makeProductionHost(directory: directory, fixture: fixture)
        if fixture && !CommandLine.arguments.contains("--benchmark-empty") {
            do {
                for id in [ModuleID.keyLight, .smartSleep, .batteryCare] { try host.setEnabled(true, for: id) }
            } catch {
                fputs("Mac Control fixture: cannot enable modules\n", stderr)
                exit(1)
            }
        }
        let delegate = AppDelegate(host: host)
        app.delegate = delegate
        let signals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    if fixture {
                        _ = host.shutdown()
                        try? FileManager.default.removeItem(at: directory)
                        exit(0)
                    }
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            return source
        }
        withExtendedLifetime((delegate, signals)) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let host: ModuleHost
    private let menu = NSMenu()
    private(set) var statusItem: NSStatusItem?
    private var recoveryMessage: String?
    private var waitingForRestore = false

    static let configurationDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("Mac Control", isDirectory: true)
        .appendingPathComponent("Unified Host", isDirectory: true)

    init(host: ModuleHost = ModuleHost(configurationDirectory: configurationDirectory)) {
        self.host = host
        super.init()
    }

    private static let modules: [(ModuleID, String)] = [
        (.keyLight, "KeyLight"),
        (.smartSleep, "Smart Sleep"),
        (.batteryCare, "Battery Care"),
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        host.startEnabledModules()
        menu.delegate = self
        menu.autoenablesItems = false
        rebuildMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Mac Control") {
            image.isTemplate = true
            item.button?.image = image
        } else {
            item.button?.title = "MC"
        }
        item.button?.toolTip = "Mac Control"
        item.button?.setAccessibilityLabel("Mac Control")
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !waitingForRestore else { return .terminateCancel }
        let modules = Self.modules.reversed().compactMap { id, _ in
            host.runningModule(for: id) as? any RestoringMacControlModule
        }.filter(\.requiresPreparation)
        guard !modules.isEmpty else { return finishShutdown() }
        waitingForRestore = true
        menu.cancelTracking()
        Task {
            defer { waitingForRestore = false; rebuildMenu() }
            do {
                for module in modules { try await module.prepareToStop() }
                sender.reply(toApplicationShouldTerminate: finishShutdown() == .terminateNow)
            } catch {
                recoveryMessage = error.localizedDescription
                rebuildMenu()
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    private func finishShutdown() -> NSApplication.TerminateReply {
        let failures = host.shutdown()
        if !failures.isEmpty { recoveryMessage = failures.joined(separator: "；") }
        guard host.pendingRecovery.isEmpty && failures.isEmpty else {
            rebuildMenu()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        if waitingForRestore {
            menu.addItem(menuLabel("正在核对恢复状态"))
            return
        }
        if let error = host.configurationError {
            addLabel("配置读取失败", help: error)
            menu.addItem(.separator())
        }
        for (id, title) in Self.modules {
            let state = host.status(for: id)
            let toggle = menuAction(state.running ? "停用模块" : "启用模块", target: self,
                                    action: #selector(toggleModule(_:)), enabled: state.installed && host.configurationError == nil)
            toggle.representedObject = id.rawValue
            if let module = host.runningModule(for: id) as? any MenuModule {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                module.populate(submenu)
                submenu.addItem(.separator())
                submenu.addItem(toggle)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = submenu
                menu.addItem(item)
            } else {
                toggle.title = moduleTitle(title, state: state)
                toggle.toolTip = state.error
                toggle.state = state.running ? .on : state.enabled && state.installed ? .mixed : .off
                menu.addItem(toggle)
            }
        }
        if recoveryMessage != nil || !host.pendingRecovery.isEmpty {
            menu.addItem(.separator())
            addLabel("系统设置等待恢复", help: recoveryMessage ?? host.pendingRecovery.map(\.rawValue).joined(separator: "、"))
            if !host.pendingRecovery.isEmpty { addAction("重试恢复", action: #selector(retryRecovery)) }
        }
        menu.addItem(.separator())
        addAction("退出 Mac Control", action: #selector(quit), key: "q")
    }

    private func moduleTitle(_ title: String, state: ModuleHost.Status) -> String {
        if !state.installed { return "\(title) · 待接入" }
        if state.error != nil { return "\(title) · 操作失败" }
        if state.enabled && !state.running { return "\(title) · 已停止" }
        return title
    }

    private func addLabel(_ title: String, help: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.toolTip = help
        menu.addItem(item)
    }

    private func addAction(_ title: String, action: Selector, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    @objc private func toggleModule(_ sender: NSMenuItem) {
        guard let rawID = sender.representedObject as? String, let id = ModuleID(rawValue: rawID) else { return }
        guard !waitingForRestore else { return }
        let enabled = host.status(for: id).enabled
        if enabled, let module = host.runningModule(for: id) as? any RestoringMacControlModule,
           module.requiresPreparation {
            waitingForRestore = true
            Task {
                defer { waitingForRestore = false; rebuildMenu() }
                do {
                    try await module.prepareToStop()
                    try host.setEnabled(false, for: id)
                    recoveryMessage = nil
                } catch { recoveryMessage = error.localizedDescription }
            }
            return
        }
        try? host.setEnabled(!enabled, for: id)
        rebuildMenu()
    }

    @objc private func retryRecovery() {
        let failures = host.retryRecovery()
        recoveryMessage = failures.isEmpty ? nil : failures.joined(separator: "；")
        rebuildMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
