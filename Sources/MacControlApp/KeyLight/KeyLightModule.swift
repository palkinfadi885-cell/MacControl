import AppKit
import MacControlCore

@MainActor
final class KeyLightModule: NSObject, MenuModule {
    private struct Settings: Codable {
        var idleSeconds = IdleDelay.defaultSeconds
        var remembered: Float?
    }

    private var context: ModuleContext?
    private var settings = Settings()
    private var session: BacklightSession?
    private var monitor: HIDMonitor?
    private var lease: HardwareLease?
    private var failure: String?
    private var selectedBrightness: Float = 0.25
    private let controlAllowed: Bool

    init(controlAllowed: Bool) {
        self.controlAllowed = controlAllowed
    }

    private var exclusive: Bool {
        controlAllowed && NSRunningApplication.runningApplications(withBundleIdentifier: "org.maccontrol.keylight").isEmpty
    }

    func start(in context: ModuleContext) throws {
        self.context = context
        let baseline = UserDefaults(suiteName: "org.maccontrol.keylight")
        let delay = baseline?.integer(forKey: "idleDelay") ?? 0
        let stored = (baseline?.object(forKey: "rememberedBrightness") as? NSNumber)?.floatValue
        let remembered = stored.flatMap { $0.isFinite && $0 > 0 && $0 <= 1 ? $0 : nil }
        settings = try context.settings(Settings.self, default: Settings(
            idleSeconds: IdleDelay.range.contains(delay) ? delay : IdleDelay.defaultSeconds, remembered: remembered
        ))
        settings.idleSeconds = IdleDelay.clamped(settings.idleSeconds)
        selectedBrightness = settings.remembered ?? 0.25
        guard controlAllowed else { return }
        try context.subscribe(to: .willSleep) { [weak self] _ in self?.endSession() }
        try context.subscribe(to: .sessionResigned) { [weak self] _ in self?.endSession() }
        try context.subscribe(to: .applicationLaunched) { [weak self] _ in
            if self?.exclusive == false { self?.endSession() }
        }
    }

    func stop() { endSession() }

    func populate(_ menu: NSMenu) {
        let brightness = (try? session?.currentBrightness()) ?? (try? CoreBrightness().brightness())
        let detail = failure ?? brightness.map { "当前亮度 \(Int(($0 * 100).rounded()))%" } ?? "背光读数不可用"
        menu.addItem(menuLabel(detail))
        let recoverable = session == nil && BacklightSession.hasRecovery
        let writable = exclusive && !recoverable
        if !exclusive { menu.addItem(menuLabel("背光控制等待独立版交接")) }
        menu.addItem(menuAction("智能背光", target: self, action: #selector(toggle), enabled: writable, on: session != nil))
        menu.addItem(menuAction("开关键盘背光", target: self, action: #selector(toggleManual),
                                enabled: writable && session == nil))
        if recoverable {
            menu.addItem(menuAction("恢复上次亮度", target: self, action: #selector(recover), enabled: exclusive))
        }
        let slider = NSSlider(value: Double(selectedBrightness), minValue: 0.05, maxValue: 1,
                              target: self, action: #selector(sliderChanged))
        slider.isContinuous = false
        slider.isEnabled = writable
        let delay = NSTextField(string: String(settings.idleSeconds))
        delay.target = self
        delay.action = #selector(delayChanged)
        delay.isEnabled = writable
        menu.addItem(controlRow("亮度", control: slider))
        menu.addItem(controlRow("闲置秒数", control: delay))
    }

    @objc private func toggle() {
        if session != nil { endSession(); return }
        guard exclusive, let context else { return }
        perform {
            let lease = try context.acquireControl(of: [.keyboardBacklight])
            do {
                let monitor = try HIDMonitor(keyboardOnly: true) { [weak self] in
                    guard let self, self.exclusive else { self?.endSession(); return }
                    self.session?.builtInKeyPressed()
                }
                let session = try BacklightSession(delaySeconds: settings.idleSeconds,
                                                   rememberedBrightness: settings.remembered,
                                                   mayWrite: { [weak self] in self?.exclusive == true }) { [weak self] error in
                    let description = error.localizedDescription
                    DispatchQueue.main.async { [weak self] in
                        self?.endSession()
                        self?.failure = description
                    }
                }
                try lease.mutate(.keyboardBacklight, captureRestore: { { try session.stop() } }, apply: {})
                self.session = session
                self.monitor = monitor
                self.lease = lease
            } catch {
                try? lease.release()
                throw error
            }
        }
    }

    private func endSession() {
        monitor = nil
        session = nil
        let active = lease
        lease = nil
        perform { try active?.release() }
    }

    @objc private func toggleManual() {
        guard exclusive else { return }
        perform {
            let value = try CoreBrightness().brightness()
            if value > 0 {
                settings.remembered = value
                selectedBrightness = value
                try context?.saveSettings(settings)
            }
            try manualWrite(value > 0 ? 0 : selectedBrightness)
        }
    }

    @objc private func recover() {
        guard exclusive else { return }
        perform {
            guard let lease = try context?.acquireControl(of: [.keyboardBacklight]) else { return }
            defer { try? lease.release() }
            try BacklightSession.recover()
        }
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        guard exclusive else { return }
        perform {
            let value = Float(sender.doubleValue)
            if let session { try session.setOnBrightness(value) }
            else { try manualWrite(value) }
            selectedBrightness = value
            settings.remembered = value
            try context?.saveSettings(settings)
        }
    }

    @objc private func delayChanged(_ sender: NSTextField) {
        let value = Int(sender.stringValue.trimmingCharacters(in: .whitespaces)) ?? settings.idleSeconds
        settings.idleSeconds = IdleDelay.clamped(value)
        sender.stringValue = String(settings.idleSeconds)
        session?.selectDelay(seconds: settings.idleSeconds)
        perform { try context?.saveSettings(settings) }
    }

    private func manualWrite(_ value: Float) throws {
        guard let lease = try context?.acquireControl(of: [.keyboardBacklight]) else { return }
        defer { try? lease.release() }
        try BacklightSession.setManually(value)
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation(); failure = nil }
        catch { failure = error.localizedDescription }
    }
}
