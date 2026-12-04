import Foundation
import IOKit

public enum PowerMode: String, Equatable {
    case native
    case globallyDisabled
    case uncertain

    public init(configured: Bool, kernel: Bool) {
        if configured != kernel {
            self = .uncertain
        } else {
            self = configured ? .globallyDisabled : .native
        }
    }
}

public enum PowerStateReader {
    private enum ReadError: Error {
        case unexpectedValue
        case unavailableRegistry
    }

    public static func read() -> PowerMode {
        do {
            let configured = try configuredFlagFromCFPrefs()
            return try PowerMode(configured: configured, kernel: kernelFlag())
        } catch {
            return .uncertain
        }
    }

    private static func configuredFlagFromCFPrefs() throws -> Bool {
        let domain = "com.apple.PowerManagement" as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost) else {
            throw ReadError.unexpectedValue
        }
        guard let system = CFPreferencesCopyValue(
            "SystemPowerSettings" as CFString,
            domain,
            kCFPreferencesAnyUser,
            kCFPreferencesCurrentHost
        ) else {
            return false
        }
        guard let settings = system as? [String: Any] else {
            throw ReadError.unexpectedValue
        }
        return try flag(settings["SleepDisabled"])
    }

    public static func configuredFlag(in data: Data) throws -> Bool {
        guard let preferences = try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any] else { throw ReadError.unexpectedValue }
        guard let system = preferences["SystemPowerSettings"] else { return false }
        guard let settings = system as? [String: Any] else { throw ReadError.unexpectedValue }
        return try flag(settings["SleepDisabled"])
    }

    private static func kernelFlag() throws -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { throw ReadError.unavailableRegistry }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        let result = IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0)
        guard result == kIOReturnSuccess, let properties else { throw ReadError.unavailableRegistry }
        let dictionary = properties.takeRetainedValue() as NSDictionary
        return try flag(dictionary["SleepDisabled"])
    }

    private static func flag(_ value: Any?) throws -> Bool {
        guard let value else { return false }
        guard let number = value as? NSNumber else {
            throw ReadError.unexpectedValue
        }
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        // pmset -a disablesleep writes an integer 0/1 to SystemPowerSettings in com.apple.PowerManagement.plist.
        guard !CFNumberIsFloatType(number), number.intValue == 0 || number.intValue == 1 else {
            throw ReadError.unexpectedValue
        }
        return number.intValue == 1
    }
}
