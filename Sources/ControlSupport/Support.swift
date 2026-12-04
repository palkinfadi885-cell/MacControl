import Darwin
import Foundation
import IOKit.ps
import SystemConfiguration

public func isConsoleUser(_ uid: uid_t) -> Bool {
    var current: uid_t = 0
    return uid != 0 && SCDynamicStoreCopyConsoleUser(nil, &current, nil) != nil && current == uid
}

public struct SupportError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

// The requirement comes from the root-owned launchd configuration.
public func peerSigningRequirement(arguments: [String]) -> String? {
    guard arguments.count == 2 else { return nil }
    let value = arguments[1]
    switch arguments[0] {
    case "--cdhash":
        guard value.utf8.count == 40, value.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return "cdhash H\"\(value)\""
    case "--team":
        guard value.utf8.count == 10, value.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
        }) else { return nil }
        return "anchor apple generic and identifier \"local.maccontrol.unified-host\" and certificate leaf[subject.OU] = \"\(value)\""
    default:
        return nil
    }
}

public func configurePeer(_ connection: NSXPCConnection, arguments: [String]) -> Bool {
    guard isConsoleUser(connection.effectiveUserIdentifier),
          let requirement = peerSigningRequirement(arguments: arguments) else { return false }
    connection.setCodeSigningRequirement(requirement)
    return true
}

public final class RootState {
    public let directory: URL
    private let descriptor: Int32
    private let lock: Int32

    public init(path: String) throws {
        guard geteuid() == 0, mkdir(path, 0o700) == 0 || errno == EEXIST else {
            throw SupportError("无法创建特权服务状态目录")
        }
        let dir = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw SupportError("无法打开特权服务状态目录") }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == 0, info.st_mode & 0o777 == 0o700 else {
            close(dir)
            throw SupportError("特权服务状态目录权限不符")
        }
        let fd = openat(dir, "lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            close(dir)
            throw SupportError("无法独占特权服务状态")
        }
        directory = URL(fileURLWithPath: path, isDirectory: true)
        descriptor = dir
        lock = fd
    }

    deinit {
        close(lock)
        close(descriptor)
    }

    public func write(_ data: Data, name: String) throws {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
        try syncDirectory()
    }

    public func remove(_ name: String) throws {
        if unlinkat(descriptor, name, 0) != 0 && errno != ENOENT {
            throw SupportError("无法清理恢复记录")
        }
        try syncDirectory()
    }

    private func syncDirectory() throws {
        guard fsync(descriptor) == 0 else { throw SupportError("无法同步恢复记录") }
    }
}

@MainActor
public final class PowerObservation {
    private let source: CFRunLoopSource

    public init?(_ receive: @escaping @MainActor () -> Void) {
        // The retained context is the callback alone. It is released after the source is invalidated.
        let context = Unmanaged.passRetained(Callback(receive))
        guard let source = IOPSNotificationCreateRunLoopSource({ pointer in
            guard let pointer else { return }
            MainActor.assumeIsolated {
                Unmanaged<Callback>.fromOpaque(pointer).takeUnretainedValue().run()
            }
        }, context.toOpaque())?.takeRetainedValue() else {
            context.release()
            return nil
        }
        self.source = source
        self.context = context
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private final class Callback {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
    }

    private var context: Unmanaged<Callback>?

    public func stop() {
        guard let context else { return }
        self.context = nil
        CFRunLoopSourceInvalidate(source)
        context.release()
    }

}

// Fixed executable paths and argument lists are supplied by the two backends.
public func runSystemCommand(_ path: String, _ arguments: [String], timeout: TimeInterval) -> (Int32, String)? {
    guard let stream = tmpfile() else { return nil }
    defer { fclose(stream) }
    let output = FileHandle(fileDescriptor: fileno(stream), closeOnDealloc: false)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    do { try process.run() } catch { return nil }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        return nil
    }
    guard process.terminationReason == .exit else { return nil }
    do {
        try output.seek(toOffset: 0)
        let maxBytes = 2 * 1024 * 1024
        let data = try output.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { return nil }
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    } catch {
        return nil
    }
}

@MainActor
public final class ConsoleObservation {
    private final class Callback {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
    }

    private let store: SCDynamicStore
    private let source: CFRunLoopSource
    private var context: Unmanaged<Callback>?

    public init?(_ receive: @escaping @MainActor () -> Void) {
        let pointer = Unmanaged.passRetained(Callback(receive))
        var settings = SCDynamicStoreContext(version: 0, info: pointer.toOpaque(),
                                             retain: nil, release: nil, copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "Mac Control console session" as CFString, { _, _, info in
            guard let info else { return }
            MainActor.assumeIsolated {
                Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().run()
            }
        }, &settings),
              SCDynamicStoreSetNotificationKeys(store, [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray, nil),
              let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) else {
            pointer.release()
            return nil
        }
        self.store = store
        self.source = source
        self.context = pointer
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    public func stop() {
        guard let context else { return }
        self.context = nil
        CFRunLoopSourceInvalidate(source)
        context.release()
    }
}
