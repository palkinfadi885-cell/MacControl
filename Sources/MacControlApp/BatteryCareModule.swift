import AppKit
import BatteryCareCore
import ControlSupport
import MacControlCore

@MainActor
final class BatteryCareModule: NSObject, MenuModule, RestoringMacControlModule {
    private enum Command { case status, enable(Bool), topUp(Bool) }
    private struct SavedSettings: Codable { let upper: Int; let gap: Int }
    private static let presets = [70, 80, 90, 100]
    private let writable: Bool
    private let fixture: Bool
    private let client = HelperClient<(String, Bool)>(
        name: chargeHelperService, interface: NSXPCInterface(with: ChargeHelperProtocol.self)
    )
    private var context: ModuleContext?
    private var settings = ChargeSettings(upper: ChargeSettings.defaultLimit, gap: ChargeSettings.defaultGap)!
    private var lease: HardwareLease?
    private var active = false
    private var pending = false
    private var needsConfirmation = false
    private var status = ChargeStatus.disabled
    private var message: String?
    private var heartbeat: Timer?

    init(writable: Bool, fixture: Bool) {
        self.writable = writable
        self.fixture = fixture
    }

    func start(in context: ModuleContext) throws {
        self.context = context
        let previous = UserDefaults(suiteName: "com.maccontrol.batterycare")
        let legacy = ChargeSettings(upper: previous?.integer(forKey: "hardware.upper") ?? 0,
                                    gap: previous?.integer(forKey: "hardware.gap") ?? 0) ?? settings
        let saved = try context.settings(SavedSettings.self, default: .init(upper: legacy.upper, gap: legacy.gap))
        settings = ChargeSettings(upper: saved.upper, gap: saved.gap) ?? legacy
    }

    func populate(_ menu: NSMenu) {
        if !fixture, let sample = BatterySnapshot.chargeSample() {
            menu.addItem(menuLabel("电量 \(sample.percentage)% · \(sample.isOnAC ? "已插电" : "电池供电")"))
        }
        menu.addItem(menuLabel(message ?? statusText))
        if !writable { menu.addItem(menuLabel("限充控制等待现场交接")) }
        menu.addItem(menuAction("启用限充", target: self, action: #selector(toggle),
                                enabled: writable && !pending && !needsConfirmation, on: active))
        menu.addItem(menuAction(status == .toppingUp ? "取消临时充满" : "临时充电至 100%",
                                target: self, action: #selector(topUp),
                                enabled: writable && active && !pending && !needsConfirmation))
        if needsConfirmation {
            menu.addItem(menuAction("核对充电恢复", target: self, action: #selector(reconcile), enabled: !pending))
        }
        let control = NSSegmentedControl(labels: Self.presets.map { "\($0)%" }, trackingMode: .selectOne,
                                         target: self, action: #selector(selectLimit(_:)))
        control.selectedSegment = Self.presets.firstIndex(of: settings.upper) ?? -1
        control.isEnabled = !pending && !needsConfirmation
        menu.addItem(controlRow("上限 \(settings.upper)%", control: control))
    }

    private var statusText: String {
        switch status {
        case .disabled: "限充已停用"
        case .belowLimit: "允许系统充电"
        case .holding: "已达到限额 · 暂停充电"
        case .onBattery: "电池供电 · 已释放限充"
        case .toppingUp: "临时允许充至 100%"
        case .waitingForSample: "等待电池读数"
        case .competingController: "检测到其他充电控制器"
        case .unknownInitialInhibition: "当前已有停充状态，等待交接"
        case .recoveryRequired: "充电状态等待核对"
        case .observationUnavailable: "控制状态待核对"
        case .controllerBusy: "另一会话正在控制限充"
        case .invalidSettings: "充电设置超出范围"
        case .helperUnavailable: "限充辅助服务不可用"
        }
    }

    @objc private func toggle() { run(.enable(!active)) }
    @objc private func topUp() { run(.topUp(status != .toppingUp)) }
    @objc private func reconcile() { run(.enable(false)) }

    @objc private func selectLimit(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard !pending, let context, Self.presets.indices.contains(index),
              let updated = ChargeSettings(upper: Self.presets[index], gap: settings.gap) else { return }
        do {
            try context.saveSettings(SavedSettings(upper: updated.upper, gap: updated.gap))
            settings = updated
            if active { run(.enable(true)) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func run(_ command: Command) {
        guard writable, !pending, let context, context.isActive else { return }
        pending = true
        Task {
            defer { pending = false }
            do {
                switch command {
                case .enable(true):
                    if lease == nil { lease = try context.acquireControl(of: [.batteryChargingPolicy]) }
                    try await update(command)
                case .enable(false):
                    try await releaseControl()
                default:
                    try await update(command)
                }
                message = nil
            } catch {
                needsConfirmation = lease != nil
                stopHeartbeat()
                message = error.localizedDescription
            }
        }
    }

    var requiresPreparation: Bool { pending || lease != nil }

    func prepareToStop() async throws {
        guard !pending else { throw SupportError("BatteryCare 正在处理控制请求，请等待回复") }
        if lease != nil {
            pending = true
            defer { pending = false }
            try await releaseControl()
        }
    }

    func stop() {
        stopHeartbeat()
        client.close()
    }

    private func releaseControl() async throws {
        stopHeartbeat()
        let (result, enabled) = try await request(.enable(false))
        status = result
        guard !enabled, result == .disabled else {
            needsConfirmation = true
            throw SupportError(statusText)
        }
        try relinquish()
    }

    private func update(_ command: Command) async throws {
        let (result, enabled) = try await request(command)
        status = result
        active = enabled
        if enabled {
            needsConfirmation = false
            startHeartbeat()
            return
        }
        stopHeartbeat()
        switch result {
        case .recoveryRequired, .observationUnavailable, .helperUnavailable:
            needsConfirmation = lease != nil
        default:
            try relinquish()
        }
    }

    private func relinquish() throws {
        try lease?.release()
        lease = nil
        active = false
        needsConfirmation = false
        client.close()
    }

    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.pending else { return }
                self.run(.status)
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func stopHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = nil
    }

    private func request(_ command: Command) async throws -> (ChargeStatus, Bool) {
        let settings = self.settings
        let (raw, enabled) = try await client.call { proxy, finish in
            guard let proxy = proxy as? ChargeHelperProtocol else { finish(("helperUnavailable", false)); return }
            switch command {
            case .status: proxy.heartbeat { finish(($0, $1)) }
            case let .enable(value):
                proxy.setEnabled(value, upper: settings.upper, gap: settings.gap) { finish(($0, $1)) }
            case let .topUp(value): proxy.topUp(value) { finish(($0, $1)) }
            }
        }
        return (ChargeStatus(rawValue: raw) ?? .helperUnavailable, enabled)
    }
}
