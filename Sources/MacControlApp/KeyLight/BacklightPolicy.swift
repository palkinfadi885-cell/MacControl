import Foundation

// Use on the same run loop as the HID callbacks.
@MainActor
final class BacklightPolicy {
    enum Intent {
        case lightOn
        case lightOff
    }

    private var idleInterval: TimeInterval
    private let emit: (Intent) -> Void
    private var idleTimer: Timer?
    private var isLit = false

    init(idleInterval: TimeInterval, emit: @escaping (Intent) -> Void) {
        self.idleInterval = idleInterval
        self.emit = emit
    }

    func stop() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    func setIdleInterval(_ interval: TimeInterval) {
        idleInterval = interval
        if idleTimer != nil { startIdleCountdown() }
    }

    func startIdleCountdown() {
        if let idleTimer {
            idleTimer.fireDate = Date(timeIntervalSinceNow: idleInterval)
            return
        }
        let timer = Timer(timeInterval: idleInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleTimer = nil
                self.isLit = false
                self.emit(.lightOff)
            }
        }
        idleTimer = timer
        RunLoop.current.add(timer, forMode: .common)
    }

    func builtInKeyPressed() {
        let needsLight = !isLit
        isLit = true
        startIdleCountdown()
        if needsLight { emit(.lightOn) }
    }
}
