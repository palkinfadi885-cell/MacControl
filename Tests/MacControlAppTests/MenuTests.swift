import AppKit
import Testing
import MacControlCore
@testable import MacControlApp

@MainActor
struct MenuTests {
    private final class Fixture: MacControlModule {
        func start(in context: ModuleContext) throws {}
    }

    @Test func statusMenuReflectsAvailabilityAndRunsModuleActions() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: location) }

        let app = NSApplication.shared
        let host = ModuleHost(configurationDirectory: location, factories: [.keyLight: { Fixture() }])
        let delegate = AppDelegate(host: host)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            #expect(delegate.statusItem == nil)
        }

        let item = try #require(delegate.statusItem)
        #expect(item.button?.accessibilityLabel() == "Mac Control")
        let menu = try #require(item.menu)
        #expect(menu.items.filter { $0.representedObject != nil }.count == 3)
        #expect(menu.items.filter { $0.title.hasSuffix("待接入") }.count == 2)
        #expect(menu.items.filter { $0.title.hasSuffix("待接入") }.allSatisfy { !$0.isEnabled })
        #expect(menu.items.last?.title == "退出 Mac Control")

        let index = try #require(menu.items.firstIndex { ($0.representedObject as? String) == ModuleID.keyLight.rawValue })
        #expect(menu.items[index].isEnabled && menu.items[index].state == .off)
        menu.performActionForItem(at: index)
        #expect(host.status(for: .keyLight).running && menu.items[index].state == .on)
        menu.performActionForItem(at: index)
        #expect(!host.status(for: .keyLight).running && menu.items[index].state == .off)
        #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    }

    @Test func productionMenuContainsThreeModulesAndDisablesHardwareInFixture() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: location) }
        let host = makeProductionHost(directory: location, fixture: true)
        for module in [ModuleID.keyLight, .smartSleep, .batteryCare] { try host.setEnabled(true, for: module) }
        let delegate = AppDelegate(host: host)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            _ = host.shutdown()
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        let menu = try #require(delegate.statusItem?.menu)
        let wired: [(String, String)] = [
            ("KeyLight", "智能背光"), ("Smart Sleep", "合盖保持唤醒"), ("Battery Care", "启用限充"),
        ]
        for (title, action) in wired {
            let child = try #require(menu.item(withTitle: title)?.submenu)
            #expect(child.item(withTitle: action)?.isEnabled == false)
            #expect(child.item(withTitle: "停用模块") != nil)
        }
    }

    @Test func repeatedModuleStopReleasesInstances() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: location) }
        let host = makeProductionHost(directory: location, fixture: true)
        for _ in 0..<10 {
            for id in [ModuleID.keyLight, .smartSleep, .batteryCare] {
                try host.setEnabled(true, for: id)
                weak var session = host.runningModule(for: id)
                #expect(session != nil)
                try host.setEnabled(false, for: id)
                #expect(session == nil)
            }
        }
    }
}
