import Darwin
import Foundation

struct Snapshot: Codable {
    let keyboardID: UInt64
    let brightness: Float
    var target: Float? = nil
}

final class BacklightLock {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacControl", isDirectory: true)
    private let descriptor: Int32

    init(directory: URL = BacklightLock.directory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ProbeError("无法打开亮度恢复目录") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ProbeError("另一个背光测试、恢复或控制会话正在运行")
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

enum IdleDelay {
    static let defaultSeconds = 5
    static let range = 1...3600

    static func clamped(_ seconds: Int) -> Int {
        min(max(seconds, range.lowerBound), range.upperBound)
    }
}

protocol BacklightDevice {
    var keyboardID: UInt64 { get }
    func brightness() throws -> Float
    func requireWriteSupport() throws
    func setBrightness(_ value: Float) throws
    func verifyBrightness(_ target: Float) throws
}

extension CoreBrightness: BacklightDevice {}

// Control and verification run on the same run loop as the policy.
@MainActor
final class BacklightSession {
    private static func recoveryFile(in directory: URL) -> URL {
        directory.appendingPathComponent("KeyLight-recovery.json")
    }
    static var hasRecovery: Bool { FileManager.default.fileExists(atPath: recoveryFile(in: BacklightLock.directory).path) }

    private static func requireNoCinemaRecovery(in directory: URL) throws {
        let cinema = directory.appendingPathComponent("CinemaMode-recovery.json")
        guard !FileManager.default.fileExists(atPath: cinema.path) else {
            throw ProbeError("Cinema Mode 背光恢复待核对")
        }
    }

    private let recoveryFile: URL
    private let client: any BacklightDevice
    private let lock: BacklightLock
    private var original: Snapshot
    private let mayWrite: () -> Bool
    private let onFailure: (Error) -> Void
    private var policy: BacklightPolicy?
    private var verification: Timer?
    private var onBrightness: Float
    var initialBrightness: Float { original.brightness }

    init(delaySeconds: Int, rememberedBrightness: Float? = nil,
         directory: URL = BacklightLock.directory, makeDevice: () throws -> any BacklightDevice = { try CoreBrightness() },
         mayWrite: @escaping () -> Bool, onFailure: @escaping (Error) -> Void) throws {
        lock = try BacklightLock(directory: directory)
        recoveryFile = Self.recoveryFile(in: directory)
        try Self.requireNoCinemaRecovery(in: directory)
        guard !FileManager.default.fileExists(atPath: recoveryFile.path) else {
            throw ProbeError("请先恢复上次会话保存的亮度")
        }
        client = try makeDevice()
        try client.requireWriteSupport()
        original = Snapshot(keyboardID: client.keyboardID, brightness: try client.brightness())
        self.mayWrite = mayWrite
        self.onFailure = onFailure
        onBrightness = original.brightness > 0 ? original.brightness : rememberedBrightness ?? 0.25
        let policy = BacklightPolicy(idleInterval: TimeInterval(IdleDelay.clamped(delaySeconds))) { [weak self] intent in
            self?.apply(intent)
        }
        self.policy = policy
        policy.startIdleCountdown()
    }


    func currentBrightness() throws -> Float { try client.brightness() }

    func setOnBrightness(_ value: Float) throws {
        onBrightness = value
        if try client.brightness() > 0 { try write(value) }
    }

    static func setManually(_ value: Float, directory: URL = BacklightLock.directory,
                            makeDevice: () throws -> any BacklightDevice = { try CoreBrightness() }) throws {
        let lock = try BacklightLock(directory: directory)
        try withExtendedLifetime(lock) {
            let recoveryFile = recoveryFile(in: directory)
            try requireNoCinemaRecovery(in: directory)
            guard !FileManager.default.fileExists(atPath: recoveryFile.path) else {
                throw ProbeError("请先核对上次亮度")
            }
            let client = try makeDevice()
            try client.requireWriteSupport()
            let snapshot = Snapshot(keyboardID: client.keyboardID, brightness: try client.brightness(), target: value)
            try save(snapshot, at: recoveryFile)
            try client.setBrightness(value)
            Thread.sleep(forTimeInterval: CoreBrightness.settlingTime)
            try client.verifyBrightness(value)
            try FileManager.default.removeItem(at: recoveryFile)
        }
    }

    private static func save(_ snapshot: Snapshot, at recoveryFile: URL) throws {
        try JSONEncoder().encode(snapshot).write(to: recoveryFile, options: .atomic)
    }

    func selectDelay(seconds: Int) {
        policy?.setIdleInterval(TimeInterval(IdleDelay.clamped(seconds)))
    }

    func builtInKeyPressed() {
        policy?.builtInKeyPressed()
    }

    func stop() throws {
        policy?.stop()
        policy = nil
        verification?.invalidate()
        verification = nil
        guard FileManager.default.fileExists(atPath: recoveryFile.path) else { return }
        guard mayWrite() else { throw ProbeError("背光控制权已变化，恢复快照已保留") }
        try Self.restore(original, using: client)
        try FileManager.default.removeItem(at: recoveryFile)
    }

    static func recover() throws {
        let lock = try BacklightLock()
        try withExtendedLifetime(lock) {
            let recoveryFile = recoveryFile(in: BacklightLock.directory)
            try requireNoCinemaRecovery(in: BacklightLock.directory)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: recoveryFile))
            try restore(snapshot, using: CoreBrightness())
            try FileManager.default.removeItem(at: recoveryFile)
        }
    }

    private static func restore(_ snapshot: Snapshot, using client: any BacklightDevice) throws {
        guard snapshot.keyboardID == client.keyboardID else {
            throw ProbeError("保存的亮度属于不同的键盘设备")
        }
        if (try? client.verifyBrightness(snapshot.brightness)) != nil { return }
        guard let target = snapshot.target, (try? client.verifyBrightness(target)) != nil else {
            throw ProbeError("当前亮度与记录不符，等待人工核对")
        }
        try client.setBrightness(snapshot.brightness)
        Thread.sleep(forTimeInterval: CoreBrightness.settlingTime)
        try client.verifyBrightness(snapshot.brightness)
    }

    private func apply(_ intent: BacklightPolicy.Intent) {
        do { try write(intent == .lightOn ? onBrightness : 0) }
        catch { fail(error) }
    }

    private func write(_ target: Float) throws {
        guard mayWrite() else { throw ProbeError("背光控制权已变化") }
        verification?.invalidate()
        verification = nil
        if (try? client.verifyBrightness(target)) != nil { return }
        if let prior = original.target,
           (try? client.verifyBrightness(prior)) == nil,
           (try? client.verifyBrightness(original.brightness)) == nil {
            throw ProbeError("检测到背光已被外部修改")
        }
        original.target = target
        try Self.save(original, at: recoveryFile)
        try client.setBrightness(target)
        let timer = Timer(timeInterval: CoreBrightness.settlingTime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.verification = nil
                do { try self.client.verifyBrightness(target) }
                catch { self.fail(error) }
            }
        }
        verification = timer
        RunLoop.current.add(timer, forMode: .common)
    }

    private func fail(_ error: Error) {
        policy?.stop()
        policy = nil
        verification?.invalidate()
        verification = nil
        onFailure(error)
    }
}
