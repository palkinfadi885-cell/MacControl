import AppKit
import ControlSupport
import MacControlCore
import SmartSleepKit

@MainActor
final class SmartSleepModule: NSObject, MenuModule, RestoringMacControlModule {
    private let writable: Bool
    private let fixture: Bool
    private let client = HelperClient<(String, String)>(
        name: smartSleepHelperService, interface: NSXPCInterface(with: SleepHelperProtocol.self)
    )
    private var context: ModuleContext?
    private var lease: HardwareLease?
    private var active = false
    private var pending = false
    private var needsConfirmation = false
    private var message: String?
    private var cancelObservation: (@MainActor () -> Void)?
    private var statusTask: Task<Void, Never>?

    init(writable: Bool, fixture: Bool) {
        self.writable = writable
        self.fixture = fixture
    }

    func start(in context: ModuleContext) throws { self.context = context }

    func populate(_ menu: NSMenu) {
        let snapshot = fixture ? PowerMode.native : PowerStateReader.read()
        let text: String
        switch snapshot {
        case .native: text = "原生休眠"
        case .globallyDisabled: text = active ? "保持唤醒（合盖不休眠）" : "系统休眠已禁用，等待核对"
        case .uncertain: text = "系统休眠状态不一致"
        }
        if active, snapshot != .globallyDisabled { refreshStatus() }
        menu.addItem(menuLabel(message ?? text))
        if !writable { menu.addItem(menuLabel("保持唤醒等待现场交接")) }
        menu.addItem(menuAction("合盖保持唤醒", target: self, action: #selector(toggle),
                                enabled: writable && !pending && !needsConfirmation, on: active))
        if needsConfirmation {
            menu.addItem(menuAction("核对休眠恢复", target: self, action: #selector(reconcile), enabled: !pending))
        }
    }

    @objc private func toggle() {
        guard writable, !pending, !needsConfirmation, let context, context.isActive else { return }
        pending = true
        Task {
            defer { pending = false }
            if active {
                do { try await releaseControl() }
                catch { message = error.localizedDescription }
                return
            }
            do {
                lease = try context.acquireControl(of: [.systemSleepPolicy])
                let (code, detail) = try await request(true)
                active = code == .awake
                needsConfirmation = code == .unconfirmed
                if active { startStatusObservation() }
                if !active && !needsConfirmation { try relinquish() }
                message = detail.isEmpty ? nil : detail
            } catch {
                needsConfirmation = lease != nil
                message = error.localizedDescription
            }
        }
    }

    @objc private func reconcile() {
        guard !pending else { return }
        pending = true
        Task {
            defer { pending = false }
            do { try await releaseControl() }
            catch { message = error.localizedDescription }
        }
    }

    var requiresPreparation: Bool { pending || lease != nil }

    func prepareToStop() async throws {
        guard !pending else { throw SupportError("Smart Sleep 正在处理控制请求，请等待回复") }
        if lease != nil {
            pending = true
            defer { pending = false }
            try await releaseControl()
        }
    }

    func stop() {
        cancelObservation?()
        cancelObservation = nil
        statusTask?.cancel()
        statusTask = nil
        client.close()
    }

    private func releaseControl() async throws {
        if let statusTask { await statusTask.value }
        let (code, detail) = try await request(active ? false : nil)
        guard code == .native, PowerStateReader.read() == .native else {
            needsConfirmation = true
            throw SupportError(detail.isEmpty ? "休眠恢复未确认" : detail)
        }
        message = nil
        try relinquish()
    }

    private func relinquish() throws {
        cancelObservation?()
        cancelObservation = nil
        try lease?.release()
        lease = nil
        active = false
        needsConfirmation = false
        client.close()
    }

    private func startStatusObservation() {
        // The helper protects the hardware on its own. The UI asks on the next relevant power event.
        guard let context else { return }
        do {
            cancelObservation = try context.observe(.powerSourceChanged) { [weak self] _ in self?.refreshStatus() }
        } catch {
            message = error.localizedDescription
        }
    }

    private func refreshStatus() {
        guard active, !pending, statusTask == nil else { return }
        statusTask = Task {
            defer { statusTask = nil }
            do {
                let (code, detail) = try await request(nil)
                guard !Task.isCancelled else { return }
                if code == .native { try relinquish() }
                else if code != .awake { needsConfirmation = true; message = detail }
            } catch {
                guard !Task.isCancelled else { return }
                needsConfirmation = true
                message = error.localizedDescription
            }
        }
    }

    private func request(_ enabled: Bool?) async throws -> (HelperReplyCode, String) {
        let (raw, detail) = try await client.call { proxy, finish in
            guard let proxy = proxy as? SleepHelperProtocol else { finish(("failed", "辅助服务接口不可用")); return }
            if let enabled { proxy.setClamshellAwake(enabled) { finish(($0, $1)) } }
            else { proxy.queryStatus { finish(($0, $1)) } }
        }
        return (HelperReplyCode(rawValue: raw) ?? .unconfirmed, detail)
    }
}
