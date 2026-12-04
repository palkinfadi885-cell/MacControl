import Foundation
import IOKit.ps

public enum BatterySnapshot {
    public static func chargeSample() -> ChargeSample? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
              source == kIOPSACPowerValue || source == kIOPSBatteryPowerValue,
              let percentage = InternalBattery.percentage(info) else { return nil }
        return ChargeSample(percentage: percentage, isOnAC: source == kIOPSACPowerValue)
    }

    package static func sysctlString(_ name: String) -> String? {
        var length = 0
        guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: length)
        guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

private enum InternalBattery {
    static func percentage(_ info: CFTypeRef) -> Int? {
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [AnyObject]? else { return nil }
        for source in sources {
            guard let values = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                as? [String: Any], values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            guard let current = integer(values[kIOPSCurrentCapacityKey]),
                  let max = integer(values[kIOPSMaxCapacityKey]), max > 0, (0...max).contains(current) else { return nil }
            return Int((Double(current) / Double(max) * 100).rounded())
        }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        return Int(value.stringValue)
    }
}
