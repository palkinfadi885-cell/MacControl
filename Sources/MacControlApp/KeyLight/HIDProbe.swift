import Foundation
import IOKit.hid
import IOKit.hidsystem

private enum InputKind: String, CaseIterable {
    case builtInKeyboard = "built-in-keyboard"
    case externalKeyboard = "external-keyboard"
    case mouse
    case trackpad
    case unknown
}

private func classify(_ device: IOHIDDevice) -> InputKind {
    let builtIn = (IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) as? NSNumber)?.boolValue
    let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String
    let physicalExternal = builtIn != true && ["USB", "Bluetooth", "Bluetooth Low Energy", "BluetoothLE"].contains(transport)
    let keyboard = IOHIDDeviceConformsTo(device, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Keyboard))
    let trackpad = IOHIDDeviceConformsTo(device, UInt32(kHIDPage_Digitizer), UInt32(kHIDUsage_Dig_TouchPad))
    let mouse = IOHIDDeviceConformsTo(device, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Mouse))

    if keyboard {
        if builtIn == true { return .builtInKeyboard }
        return physicalExternal ? .externalKeyboard : .unknown
    }
    if trackpad { return .trackpad }
    if mouse && physicalExternal { return .mouse }
    // A built-in mouse-compatible interface can belong to a trackpad.
    return .unknown
}

private final class HIDCounts {
    let onBuiltInKey: (() -> Void)?
    let diagnostics: Bool
    var devices: [ObjectIdentifier: InputKind] = [:]
    var matched: [InputKind: Int] = [:]
    var removed: [InputKind: Int] = [:]
    var activity: [InputKind: Int] = [:]

    init(onBuiltInKey: (() -> Void)?, diagnostics: Bool) {
        self.onBuiltInKey = onBuiltInKey
        self.diagnostics = diagnostics
    }
}

// Create and release on the run loop that receives the HID callbacks.
final class HIDMonitor {
    private let manager: IOHIDManager
    private let loop: CFRunLoop
    private let counts: HIDCounts

    init(keyboardOnly: Bool, onBuiltInKey: (() -> Void)? = nil) throws {
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            throw ProbeError("当前运行上下文未通过 IOHID 输入监控预检")
        }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var keyboardMatch: [String: Any] = [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard]
        if keyboardOnly { keyboardMatch[kIOHIDBuiltInKey] = true }
        let matches = keyboardOnly ? [keyboardMatch] : [
            keyboardMatch,
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchPad],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let inputPages = keyboardOnly ? [kHIDPage_KeyboardOrKeypad] :
            [kHIDPage_KeyboardOrKeypad, kHIDPage_GenericDesktop, kHIDPage_Button, kHIDPage_Digitizer]
        let inputMatches = inputPages.map { [kIOHIDElementUsagePageKey: $0] }
        IOHIDManagerSetInputValueMatchingMultiple(manager, inputMatches as CFArray)

        let counts = HIDCounts(onBuiltInKey: onBuiltInKey, diagnostics: !keyboardOnly)
        let context = Unmanaged.passUnretained(counts).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard result == kIOReturnSuccess, let context else { return }
            let counts = Unmanaged<HIDCounts>.fromOpaque(context).takeUnretainedValue()
            let kind = classify(device)
            let previous = counts.devices.updateValue(kind, forKey: ObjectIdentifier(device))
            if counts.diagnostics && previous == nil { counts.matched[kind, default: 0] += 1 }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, result, _, device in
            guard result == kIOReturnSuccess, let context else { return }
            let counts = Unmanaged<HIDCounts>.fromOpaque(context).takeUnretainedValue()
            let kind = counts.devices.removeValue(forKey: ObjectIdentifier(device)) ?? .unknown
            if counts.diagnostics { counts.removed[kind, default: 0] += 1 }
        }, context)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let element = IOHIDValueGetElement(value)
            let device = IOHIDElementGetDevice(element)
            let counts = Unmanaged<HIDCounts>.fromOpaque(context).takeUnretainedValue()
            let kind = counts.devices[ObjectIdentifier(device)] ?? .unknown
            let isKeyboardPage = IOHIDElementGetUsagePage(element) == UInt32(kHIDPage_KeyboardOrKeypad)
            if isKeyboardPage {
                let usage = IOHIDElementGetUsage(element)
                // Apple built-in keyboards report normal keys as Input_Button with isArray == true.
                // Require key-down (1) on valid HID key usages (>= 4) to exclude rollover/error codes.
                guard IOHIDElementGetType(element) == kIOHIDElementTypeInput_Button,
                      usage >= 4,
                      IOHIDValueGetIntegerValue(value) == 1 else { return }
            } else if kind == .builtInKeyboard || kind == .externalKeyboard {
                return
            }
            if counts.diagnostics { counts.activity[kind, default: 0] += 1 }
            if kind == .builtInKeyboard {
                counts.onBuiltInKey?()
            }
        }, context)

        guard let loop = CFRunLoopGetCurrent() else { throw ProbeError("当前线程无可用事件循环") }
        IOHIDManagerScheduleWithRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
            throw ProbeError("IOHIDManager 打开失败，状态 \(opened)")
        }
        self.manager = manager
        self.loop = loop
        self.counts = counts
    }

    deinit {
        IOHIDManagerUnscheduleFromRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        withExtendedLifetime(counts) {}
    }

    fileprivate func printCounts() {
        print("category matched removed activity")
        for kind in InputKind.allCases {
            print("\(kind.rawValue) \(counts.matched[kind, default: 0]) \(counts.removed[kind, default: 0]) \(counts.activity[kind, default: 0])")
        }
    }
}

func runHIDProbe(seconds: Int, onBuiltInKey: (() -> Void)? = nil) throws {
    let monitor = try HIDMonitor(keyboardOnly: false, onBuiltInKey: onBuiltInKey)
    print("HID 前台探针，\(seconds) 秒")
    CFRunLoopRunInMode(.defaultMode, Double(seconds), false)
    monitor.printCounts()
}
