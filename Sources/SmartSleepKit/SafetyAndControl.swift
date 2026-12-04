import Foundation
import IOKit.ps

public let smartSleepHelperService = "com.maccontrol.smartsleep.helper"

@objc public protocol SleepHelperProtocol {
    func queryStatus(reply: @escaping @Sendable (String, String) -> Void)
    func setClamshellAwake(_ enabled: Bool, reply: @escaping @Sendable (String, String) -> Void)
}

public enum HelperReplyCode: String {
    case native
    case awake
    case busy
    case failed
    case unconfirmed
}

public enum ProtectionReason: String, Equatable {
    case unplugged = "断电保护开启"
    case lowBattery = "电量过低（≤20%），已恢复原生休眠"
    case thermalPressure = "热压力过高，已提前恢复原生休眠"
    case helperDisconnected = "辅助服务异常中断，正在核对恢复原生休眠"
    case writeFailed = "写入或读回系统休眠状态失败"
}

public struct SafetySnapshot: Equatable {
    public let isOnAC: Bool
    public let batteryPercent: Int?
    public let thermalState: ProcessInfo.ThermalState

    public init(isOnAC: Bool, batteryPercent: Int?, thermalState: ProcessInfo.ThermalState) {
        self.isOnAC = isOnAC
        self.batteryPercent = batteryPercent
        self.thermalState = thermalState
    }
}

public enum SafetyGuard {
    public static let lowBatteryThreshold = 20

    public static func protectionReason(for snapshot: SafetySnapshot) -> ProtectionReason? {
        if !snapshot.isOnAC { return .unplugged }
        if (snapshot.batteryPercent ?? 0) <= lowBatteryThreshold { return .lowBattery }
        if snapshot.thermalState == .serious || snapshot.thermalState == .critical {
            return .thermalPressure
        }
        return nil
    }

    public static func enableDenialReason(for snapshot: SafetySnapshot) -> String? {
        if !snapshot.isOnAC { return "未插电禁止开启" }
        guard let percent = snapshot.batteryPercent else { return "无法读取电池电量，拒绝开启" }
        if percent <= lowBatteryThreshold { return "当前电量 \(percent)%（≤20%），拒绝开启" }
        if snapshot.thermalState == .serious || snapshot.thermalState == .critical {
            return "当前设备热压力过高，拒绝开启"
        }
        return nil
    }
}

public enum SafetyReader {
    public static func current() -> SafetySnapshot {
        let thermal = ProcessInfo.processInfo.thermalState
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return SafetySnapshot(isOnAC: false, batteryPercent: nil, thermalState: thermal)
        }
        let providingType = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let isOnAC = providingType == kIOPSACPowerValue

        var percent: Int?
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            if let current = desc[kIOPSCurrentCapacityKey] as? Int {
                percent = current
            }
            if let state = desc[kIOPSPowerSourceStateKey] as? String {
                return SafetySnapshot(isOnAC: state == kIOPSACPowerValue && isOnAC,
                                      batteryPercent: percent,
                                      thermalState: thermal)
            }
        }
        return SafetySnapshot(isOnAC: isOnAC, batteryPercent: percent, thermalState: thermal)
    }
}

