import Foundation
import IOKit

public struct SMCReadback: Encodable {
    public let state: String
    public let keys: [String: KeyReading]?

    public struct KeyReading: Encodable {
        public let state: String
        public let hex: String?
    }

    private enum ReadCommand: UInt8 {
        case keyInfo = 9
        case readKey = 5
    }

    // AppleSMC user-client packet layout described in the BatteryCare research report.
    private enum Packet {
        static let size = 80
        static let key = 0
        static let dataSize = 28
        static let result = 40
        static let command = 42
        static let data = 48
        static let keyNotFound: UInt8 = 132
    }

    package static func read(
        build: String?, model: String?,
        keys allowlist: [String] = ["CH0B", "CH0C", "CHTE", "CH0I", "CH0J", "CHIE", "CHWA"]
    ) -> Self {
        #if arch(arm64)
        guard build == "24G84" else {
            return Self(state: "unvalidatedBuild", keys: nil)
        }
        guard model == "Mac16,7" else { return Self(state: "unvalidatedModel", keys: nil) }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { return Self(state: "serviceUnavailable", keys: nil) }
        defer { IOObjectRelease(service) }

        var connection: io_connect_t = 0
        let status = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard status == KERN_SUCCESS else { return Self(state: "openFailed", keys: nil) }
        defer { IOServiceClose(connection) }

        var keys: [String: KeyReading] = [:]
        for key in allowlist {
            keys[key] = readKey(key, connection: connection)
        }
        return Self(state: "sampled", keys: keys)
        #else
        return Self(state: "unvalidatedArchitecture", keys: nil)
        #endif
    }

    private static func readKey(_ key: String, connection: io_connect_t) -> KeyReading {
        let code = key.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard let info = request(.keyInfo, code: code, connection: connection) else {
            return KeyReading(state: "metadataUnavailable", hex: nil)
        }
        if info[Packet.result] == Packet.keyNotFound {
            return KeyReading(state: "keyNotFound", hex: nil)
        }
        guard info[Packet.result] == 0 else {
            return KeyReading(state: "metadataRejected", hex: nil)
        }
        let size = info.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: Packet.dataSize, as: UInt32.self))
        }
        guard (1...UInt32(Packet.size - Packet.data)).contains(size) else {
            return KeyReading(state: "unexpectedLength", hex: nil)
        }
        guard let value = request(.readKey, code: code, length: size, connection: connection),
              value[Packet.result] == 0 else {
            return KeyReading(state: "readFailed", hex: nil)
        }
        let hex = value[Packet.data..<Packet.data + Int(size)].map { String(format: "%02x", $0) }.joined()
        return KeyReading(state: "observed", hex: hex)
    }

    private static func request(
        _ command: ReadCommand, code: UInt32, length: UInt32 = 0, connection: io_connect_t
    ) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: Packet.size)
        var output = input
        var outputSize = Packet.size
        input[Packet.command] = command.rawValue
        let status = input.withUnsafeMutableBytes { request in
            request.storeBytes(of: code.littleEndian, toByteOffset: Packet.key, as: UInt32.self)
            request.storeBytes(of: length.littleEndian, toByteOffset: Packet.dataSize, as: UInt32.self)
            return output.withUnsafeMutableBytes { response in
                IOConnectCallStructMethod(connection, 2, request.baseAddress, request.count,
                                          response.baseAddress, &outputSize)
            }
        }
        guard status == KERN_SUCCESS, outputSize == Packet.size else { return nil }
        return output
    }
}
