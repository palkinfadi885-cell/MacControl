import BatteryCareCore
import ControlSupport
import Darwin
import Foundation
import IOKit
import SystemConfiguration

final class HardwareBackend: ChargeBackend {
    private let state: RootState
    private var journalURL: URL { state.directory.appendingPathComponent("inhibition") }

    init() throws {
        #if arch(arm64)
        guard BatterySnapshot.sysctlString("kern.osversion") == "24G84",
              BatterySnapshot.sysctlString("hw.model") == "Mac16,7",
              Self.firmware() == "iBoot-11881.140.96" else {
            throw ChargeControlError.unavailable
        }
        state = try RootState(path: "/var/db/com.maccontrol.batterycare.helper")
        #else
        throw ChargeControlError.unavailable
        #endif
    }

    private static func firmware() -> String? {
        let chosen = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen")
        guard chosen != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(chosen) }
        let value = IORegistryEntryCreateCFProperty(
            chosen, "system-firmware-version" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        if let string = value as? String { return string }
        guard let bytes = value as? Data else { return nil }
        return String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8)
    }

    func conflict() -> ChargeConflict {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid != 0,
              let account = getpwuid(uid),
              let home = account.pointee.pw_dir else { return .unknown }
        let launchFile = String(cString: home) + "/Library/LaunchAgents/battery.plist"
        var info = stat()
        if lstat(launchFile, &info) == 0 { return .competingController }
        guard errno == ENOENT else { return .unknown }

        guard let job = runSystemCommand("/bin/launchctl", ["print", "gui/\(uid)/com.battery.app"], timeout: 0.7) else {
            return .unknown
        }
        if job.0 == 0 { return .competingController }
        guard job.1.contains("Could not find service"), job.1.contains("com.battery.app") else {
            return .unknown
        }

        guard let list = runSystemCommand("/bin/ps", ["-axo", "comm=,args="], timeout: 0.7), list.0 == 0 else { return .unknown }
        for line in list.1.split(separator: "\n") {
            if line.contains("/usr/local/co.palokaj.battery/battery")
                || line.contains("/usr/local/bin/battery")
                || line.contains("co.palokaj.battery")
                || line.localizedCaseInsensitiveContains("apphousekitchen.aldente")
                || line.contains("/AlDente.app/")
                || line.contains("/batt.app/")
                || line.contains("/batt daemon")
                || line.contains("/chargectl.app/") {
                return .competingController
            }
        }
        return .clear
    }

    func inhibition() throws -> Bool {
        let snapshot = SMCReadback.read(build: "24G84", model: "Mac16,7", keys: ["CHTE"])
        switch snapshot.keys?["CHTE"]?.hex {
        case "00000000": return false
        case "01000000": return true
        default: throw ChargeControlError.badReadback
        }
    }

    func setInhibition(_ inhibited: Bool, expecting previous: Bool) throws {
        guard conflict() == .clear, try inhibition() == previous else {
            throw ChargeControlError.ownershipChanged
        }
        let smc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard smc != IO_OBJECT_NULL else { throw ChargeControlError.unavailable }
        defer { IOObjectRelease(smc) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(smc, mach_task_self_, 0, &connection) == KERN_SUCCESS else {
            throw ChargeControlError.unavailable
        }
        defer { IOServiceClose(connection) }

        // This acceptance backend only addresses the verified 4-byte CHTE key.
        var input = [UInt8](repeating: 0, count: 80)
        var output = input
        var outputSize = output.count
        input[42] = 6
        input[48] = inhibited ? 1 : 0
        let result = input.withUnsafeMutableBytes { request in
            request.storeBytes(of: UInt32(0x43485445).littleEndian, toByteOffset: 0, as: UInt32.self)
            request.storeBytes(of: UInt32(4).littleEndian, toByteOffset: 28, as: UInt32.self)
            return output.withUnsafeMutableBytes { response in
                IOConnectCallStructMethod(connection, 2, request.baseAddress, request.count,
                                          response.baseAddress, &outputSize)
            }
        }
        guard result == KERN_SUCCESS, outputSize == 80, output[40] == 0 else {
            throw ChargeControlError.badReadback
        }
        guard try inhibition() == inhibited else { throw ChargeControlError.badReadback }
    }

    func journal() throws -> ChargeJournalState {
        do {
            let raw = try String(contentsOf: journalURL, encoding: .utf8)
            guard let value = ChargeJournalState(rawValue: raw) else {
                throw ChargeControlError.invalidJournal
            }
            return value
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .clean
        }
    }

    func writeJournal(_ state: ChargeJournalState) throws {
        try self.state.write(Data(state.rawValue.utf8), name: "inhibition")
    }
}
