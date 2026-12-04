import ControlSupport
import Foundation
import Security

@MainActor
final class HelperClient<Reply: Sendable> {
    private struct Pending {
        let id: UUID
        let timeout: Task<Void, Never>
        let continuation: CheckedContinuation<Reply, any Error>
    }

    private let name: String
    private let interface: NSXPCInterface
    private var connection: NSXPCConnection?
    private var generation: UUID?
    private var pending: Pending?

    init(name: String, interface: NSXPCInterface) {
        self.name = name
        self.interface = interface
    }

    private func connect() throws -> NSXPCConnection {
        if let connection { return connection }
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices")
            .appendingPathComponent(name)
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(embedded as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { throw SupportError("无法验证随附辅助服务的签名") }
        let hashText = hash.map { String(format: "%02x", $0) }.joined()
        let current = UUID()
        let next = NSXPCConnection(machServiceName: name, options: .privileged)
        next.setCodeSigningRequirement("cdhash H\"\(hashText)\"")
        next.remoteObjectInterface = interface
        next.invalidationHandler = { [weak self] in
            DispatchQueue.main.async { self?.disconnect(generation: current) }
        }
        next.interruptionHandler = next.invalidationHandler
        generation = current
        connection = next
        next.resume()
        return next
    }

    func call(_ send: (Any, @escaping @Sendable (Reply) -> Void) -> Void) async throws -> Reply {
        guard pending == nil else { throw SupportError("辅助服务正在处理上一条请求") }
        let connection = try connect()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) }
                    catch { return }
                    guard let self, self.pending?.id == id else { return }
                    self.finish(id, .failure(SupportError("辅助服务回复超时，状态待核对")))
                    self.close()
                }
                pending = Pending(id: id, timeout: timeout, continuation: continuation)
                let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self, self.pending?.id == id else { return }
                        self.close()
                    }
                }
                send(proxy) { [weak self] reply in
                    DispatchQueue.main.async { self?.finish(id, .success(reply)) }
                }
            }
        } onCancel: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.pending?.id == id else { return }
                self.close()
            }
        }
    }

    private func finish(_ id: UUID, _ result: Result<Reply, any Error>) {
        guard let pending, pending.id == id else { return }
        self.pending = nil
        pending.timeout.cancel()
        pending.continuation.resume(with: result)
    }

    private func disconnect(generation: UUID) {
        if self.generation == generation { close() }
    }

    func close() {
        generation = nil
        let connection = connection
        self.connection = nil
        connection?.invalidate()
        if let pending { finish(pending.id, .failure(SupportError("辅助服务已断开，状态待核对"))) }
    }
}
