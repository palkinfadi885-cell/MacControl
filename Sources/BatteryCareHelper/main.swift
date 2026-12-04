import BatteryCareCore
import ControlSupport
import Darwin
import Foundation
import IOKit.ps
import SystemConfiguration

@MainActor
private final class Helper: NSObject, NSXPCListenerDelegate {
    let controller: ChargeController
    let arguments: [String]
    private var owner: UUID?
    private var ownerUID: uid_t?
    private let uptime = { ProcessInfo.processInfo.systemUptime }
    private var lastHeartbeat: TimeInterval = 0
    private var timer: Timer?
    private var powerSource: PowerObservation?
    private var consoleSource: ConsoleObservation?
    private var pendingRefresh: DispatchWorkItem?

    init(backend: ChargeBackend, arguments: [String]) {
        controller = ChargeController(backend: backend)
        self.arguments = arguments
        super.init()
        controller.recover()
    }

    nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard configurePeer(connection, arguments: arguments) else { return false }
        connection.exportedInterface = NSXPCInterface(with: ChargeHelperProtocol.self)
        let session = Session(helper: self, uid: uid)
        connection.exportedObject = session
        connection.invalidationHandler = { session.close() }
        connection.interruptionHandler = { session.close() }
        connection.resume()
        return true
    }

    func setEnabled(_ enabled: Bool, settings: ChargeSettings, id: UUID, uid: uid_t) -> (ChargeStatus, Bool) {
        guard owner == nil || owner == id else { return (.controllerBusy, false) }
        if enabled {
            guard startObserving() else { return (.observationUnavailable, false) }
            controller.enable(settings, sample: BatterySnapshot.chargeSample(), now: uptime())
            if controller.isEnabled {
                owner = id
                ownerUID = uid
                lastHeartbeat = uptime()
            } else {
                if owner == id { end(id, restore: false) }
                else { stopObserving() }
            }
        } else {
            controller.disable()
            end(id, restore: false)
        }
        return (controller.status, controller.isEnabled)
    }

    func heartbeat(_ id: UUID) -> (ChargeStatus, Bool) {
        guard owner == nil || owner == id else { return (.controllerBusy, false) }
        if owner == id { lastHeartbeat = uptime() }
        return (controller.status, controller.isEnabled)
    }

    func topUp(_ enabled: Bool, id: UUID) -> (ChargeStatus, Bool) {
        guard owner == id else { return heartbeat(id) }
        let sample = BatterySnapshot.chargeSample()
        if enabled {
            controller.chargeToFull(sample, now: uptime())
        } else {
            controller.cancelTopUp(sample, now: uptime())
        }
        if !controller.isEnabled { end(id, restore: false) }
        return (controller.status, controller.isEnabled)
    }

    func scheduleRefresh() {
        guard owner != nil, pendingRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRefresh = nil
            self?.refresh()
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func refresh() {
        guard let id = owner, let ownerUID else { return }
        if !isConsoleUser(ownerUID) || uptime() - lastHeartbeat > 65 {
            end(id)
            return
        }
        controller.update(BatterySnapshot.chargeSample(), now: uptime())
        if !controller.isEnabled { end(id, restore: false) }
    }

    func end(_ id: UUID, restore: Bool = true) {
        guard owner == id else { return }
        if restore { controller.disable() }
        owner = nil
        ownerUID = nil
        stopObserving()
    }

    private func stopObserving() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        timer?.invalidate()
        timer = nil
        powerSource?.stop()
        powerSource = nil
        consoleSource?.stop()
        consoleSource = nil
    }

    func stop() {
        if let owner { end(owner) } else { controller.disable() }
    }

    private func startObserving() -> Bool {
        if timer != nil { return true }
        powerSource = PowerObservation { [weak self] in self?.scheduleRefresh() }
        consoleSource = ConsoleObservation { [weak self] in
            guard let self, let id = self.owner, let uid = self.ownerUID, !isConsoleUser(uid) else { return }
            self.end(id)
        }
        guard powerSource != nil, consoleSource != nil else { stopObserving(); return false }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return true
    }
}

// The caller identity is immutable; mutable session state is accessed on the main actor.
private final class Session: NSObject, ChargeHelperProtocol, @unchecked Sendable {
    let id = UUID()
    let uid: uid_t
    private weak var helper: Helper?
    @MainActor var closed = false

    init(helper: Helper, uid: uid_t) {
        self.helper = helper
        self.uid = uid
    }

    func close() {
        DispatchQueue.main.async {
            guard !self.closed else { return }
            self.closed = true
            self.helper?.end(self.id)
        }
    }

    private func perform(_ reply: @escaping @Sendable (String, Bool) -> Void,
                         _ action: @escaping @MainActor (Helper, UUID) -> (ChargeStatus, Bool)) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed, isConsoleUser(self.uid), let helper = self.helper else {
                reply(ChargeStatus.helperUnavailable.rawValue, false)
                return
            }
            let (status, enabled) = action(helper, self.id)
            reply(status.rawValue, enabled)
        }
    }

    func setEnabled(_ enabled: Bool, upper: Int, gap: Int, reply: @escaping @Sendable (String, Bool) -> Void) {
        guard let settings = ChargeSettings(upper: upper, gap: gap) else {
            reply(ChargeStatus.invalidSettings.rawValue, false)
            return
        }
        perform(reply) { $0.setEnabled(enabled, settings: settings, id: $1, uid: self.uid) }
    }

    func topUp(_ enabled: Bool, reply: @escaping @Sendable (String, Bool) -> Void) {
        perform(reply) { $0.topUp(enabled, id: $1) }
    }

    func heartbeat(reply: @escaping @Sendable (String, Bool) -> Void) {
        perform(reply) { $0.heartbeat($1) }
    }
}

private final class FixtureBackend: ChargeBackend {
    private var inhibited = false
    private var state = ChargeJournalState.clean
    func conflict() -> ChargeConflict { .clear }
    func inhibition() throws -> Bool { inhibited }
    func setInhibition(_ value: Bool, expecting previous: Bool) throws { inhibited = value }
    func journal() throws -> ChargeJournalState { state }
    func writeJournal(_ state: ChargeJournalState) throws { self.state = state }
}

let args = Array(CommandLine.arguments.dropFirst())

MainActor.assumeIsolated {
    do {
        let fixture = args == ["--benchmark-fixture"]
        guard fixture || (geteuid() == 0 && peerSigningRequirement(arguments: args) != nil) else { exit(64) }
        let backend: any ChargeBackend = fixture ? FixtureBackend() : try HardwareBackend()
        let helper = Helper(backend: backend, arguments: args)
        let listener = fixture ? nil : NSXPCListener(machServiceName: chargeHelperService)
        listener?.delegate = helper
        listener?.resume()
        let handles = [SIGINT, SIGTERM].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                helper.stop()
                exit(helper.controller.status == .recoveryRequired ? 1 : 0)
            }
            source.resume()
            return source
        }
        let keepAlive = Port()
        RunLoop.main.add(keepAlive, forMode: .default)
        withExtendedLifetime((listener, helper, handles)) { RunLoop.main.run() }
    } catch {
        fputs("BatteryCare hardware acceptance helper could not start: \(error)\n", stderr)
        exit(1)
    }
}
