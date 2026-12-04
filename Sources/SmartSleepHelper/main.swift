import ControlSupport
import Darwin
import Foundation
import SmartSleepKit

@MainActor
private final class Helper: NSObject, NSXPCListenerDelegate {
    let engine: SleepLease
    let arguments: [String]
    private var power: PowerObservation?
    private var console: ConsoleObservation?
    private var thermal: NSObjectProtocol?
    private var watchdog: Timer?
    private var recoveryTimer: Timer?

    init(engine: SleepLease, arguments: [String]) {
        self.engine = engine
        self.arguments = arguments
    }

    nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard configurePeer(connection, arguments: arguments) else { return false }
        let session = Session(helper: self, uid: uid)
        connection.exportedInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        connection.exportedObject = session
        connection.interruptionHandler = { session.close() }
        connection.invalidationHandler = { session.close() }
        connection.resume()
        return true
    }

    func startObservation() -> Bool {
        if power != nil { return true }
        power = PowerObservation { [weak self] in self?.checkSafety() }
        console = ConsoleObservation { [weak self] in self?.checkSafety() }
        guard power != nil, console != nil else { trimObservation(); return false }
        thermal = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.checkSafety() } }
        // Reconcile a missed notification or a previous unsuccessful release.
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSafety() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        return true
    }

    func checkSafety() {
        engine.checkSafety()
        trimObservation()
    }

    func trimObservation() {
        scheduleRecovery()
        guard !engine.active else { return }
        watchdog?.invalidate()
        watchdog = nil
        if let thermal { NotificationCenter.default.removeObserver(thermal) }
        thermal = nil
        power?.stop()
        power = nil
        console?.stop()
        console = nil
    }

    func scheduleRecovery() {
        guard let interval = engine.recoveryInterval else {
            recoveryTimer?.invalidate()
            recoveryTimer = nil
            return
        }
        guard recoveryTimer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recoveryTimer = nil
                self.engine.retryRecovery()
                self.scheduleRecovery()
            }
        }
        timer.tolerance = min(5, interval / 10)
        RunLoop.main.add(timer, forMode: .common)
        recoveryTimer = timer
    }
}

private final class Session: NSObject, SleepHelperProtocol, @unchecked Sendable {
    private weak var helper: Helper?
    private let uid: UInt32
    private let id = UUID()
    @MainActor private var closed = false

    init(helper: Helper, uid: UInt32) {
        self.helper = helper
        self.uid = uid
    }

    func close() {
        DispatchQueue.main.async {
            guard !self.closed else { return }
            self.closed = true
            guard let helper = self.helper else { return }
            helper.engine.release(self.id)
            helper.trimObservation()
        }
    }

    private func perform(_ reply: @escaping @Sendable (String, String) -> Void,
                         _ action: @escaping @MainActor (Session, Helper) -> SleepLease.Result) {
        DispatchQueue.main.async {
            guard !self.closed, isConsoleUser(self.uid), let helper = self.helper else {
                reply(HelperReplyCode.failed.rawValue, "当前用户会话已失效")
                return
            }
            let result = action(self, helper)
            helper.trimObservation()
            reply(result.0.rawValue, result.1)
        }
    }

    func queryStatus(reply: @escaping @Sendable (String, String) -> Void) {
        perform(reply) { session, helper in helper.engine.status(session.id) }
    }

    func setClamshellAwake(_ enabled: Bool, reply: @escaping @Sendable (String, String) -> Void) {
        perform(reply) { session, helper in
            guard !enabled || helper.startObservation() else {
                return (.failed, "无法启动电源安全监听")
            }
            return helper.engine.set(enabled, id: session.id, uid: session.uid)
        }
    }
}

private func writeMode(_ disabled: Bool) -> Bool {
    guard runSystemCommand("/usr/bin/pmset", ["-a", "disablesleep", disabled ? "1" : "0"],
                           timeout: 2)?.0 == 0 else { return false }
    let expected: PowerMode = disabled ? .globallyDisabled : .native
    for _ in 0..<8 {
        if PowerStateReader.read() == expected { return true }
        Thread.sleep(forTimeInterval: 0.15)
    }
    // The caller checks whether both readbacks agree. Command success and convergence differ.
    return true
}

private func sleepJournal(in state: RootState) -> SleepLease.Journal {
    let url = state.directory.appendingPathComponent("awake_owned")
    do {
        let value = try String(contentsOf: url, encoding: .utf8)
        let digest = value.dropFirst(3)
        guard value.hasPrefix("v2:"), digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return .unverified
        }
        return .owned(String(digest))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return .absent
    } catch {
        return .unverified
    }
}

MainActor.assumeIsolated {
    let args = Array(CommandLine.arguments.dropFirst())
    let engine: SleepLease
    if args == ["--benchmark-fixture"] {
        var mode = PowerMode.native
        var journal = SleepLease.Journal.absent
        engine = SleepLease(read: { mode }, revision: { $0 && mode == .globallyDisabled ? "disabled" : "native" },
                            write: { mode = $0 ? .globallyDisabled : .native; return true },
                            safe: { nil }, console: { _ in true }, journal: { journal }, record: { journal = $0 })
    } else {
        guard geteuid() == 0, peerSigningRequirement(arguments: args) != nil else { exit(64) }
        do {
            let state = try RootState(path: "/var/db/com.maccontrol.smartsleep.helper")
            let name = "awake_owned"
            engine = SleepLease(read: PowerStateReader.read, revision: PowerPreferenceRevision.read, write: writeMode,
                                safe: { SafetyGuard.enableDenialReason(for: SafetyReader.current()) },
                                console: isConsoleUser,
                                journal: { sleepJournal(in: state) },
                                record: { value in
                                    switch value {
                                    case .absent: try state.remove(name)
                                    case .unverified: try state.write(Data("1".utf8), name: name)
                                    case let .owned(digest): try state.write(Data("v2:\(digest)".utf8), name: name)
                                    }
                                })
        } catch {
            fputs("Smart Sleep helper: cannot lock or validate state directory\n", stderr)
            exit(1)
        }
    }

    let helper = Helper(engine: engine, arguments: args)
    engine.recoverOnStartup()
    helper.scheduleRecovery()
    let signals = [SIGTERM, SIGINT, SIGHUP].map { sig in
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { exit(helper.engine.shutdown() ? 0 : 1) }
        source.resume()
        return source
    }
    let listener = args == ["--benchmark-fixture"] ? nil : NSXPCListener(machServiceName: smartSleepHelperService)
    listener?.delegate = helper
    listener?.resume()
    let keepAlive = Port()
    RunLoop.main.add(keepAlive, forMode: .default)
    withExtendedLifetime((helper, signals, listener, keepAlive)) { RunLoop.main.run() }
}
