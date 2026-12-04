import Darwin
import Foundation
import ObjectiveC

struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class CoreBrightness {
    static let settlingTime: TimeInterval = 0.25
    private typealias CopyIDs = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
    private typealias IsBuiltIn = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    private typealias Read = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias Write = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool

    private let client: NSObject
    let keyboardID: UInt64
    private let read: Read
    private let write: Write?
    private let backlightLevel: Read?
    private let readSelector = NSSelectorFromString("brightnessForKeyboard:")
    private let writeSelector = NSSelectorFromString("setBrightness:forKeyboard:")
    private let backlightSelector = NSSelectorFromString("backlightLevelForKeyboard:")

    private static let clientType: NSObject.Type? = {
        let path = "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
        guard dlopen(path, RTLD_NOW | RTLD_LOCAL) != nil else { return nil }
        return NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type
    }()

    init() throws {
        guard let type = Self.clientType else { throw ProbeError("CoreBrightness 键盘客户端不可用") }

        let idsSelector = NSSelectorFromString("copyKeyboardBacklightIDs")
        let builtInSelector = NSSelectorFromString("isKeyboardBuiltIn:")
        let copyIDs = try Self.implementation(type, idsSelector, ["@", "@", ":"], as: CopyIDs.self)
        let isBuiltIn = try Self.implementation(type, builtInSelector, ["B", "@", ":", "Q"], as: IsBuiltIn.self)
        read = try Self.implementation(type, readSelector, ["f", "@", ":", "Q"], as: Read.self)
        write = try? Self.implementation(type, writeSelector, ["B", "@", ":", "f", "Q"], as: Write.self)
        backlightLevel = try? Self.implementation(type, backlightSelector, ["f", "@", ":", "Q"], as: Read.self)

        let client = type.init()
        guard let ids = copyIDs(client, idsSelector)?.takeRetainedValue() as? [NSNumber] else {
            throw ProbeError("无法枚举键盘背光设备")
        }
        let builtIn = ids.map(\.uint64Value).filter { isBuiltIn(client, builtInSelector, $0) }
        guard builtIn.count == 1, let id = builtIn.first else {
            throw ProbeError("需要唯一的内置背光设备，发现 \(builtIn.count) 个")
        }
        self.client = client
        keyboardID = id
    }

    func brightness() throws -> Float {
        let value = read(client, readSelector, keyboardID)
        guard value.isFinite, (0...1).contains(value) else {
            throw ProbeError("当前亮度超出有效范围")
        }
        return value
    }

    func reportedBacklightLevel() -> Float? {
        backlightLevel?(client, backlightSelector, keyboardID)
    }

    func verifyBrightness(_ target: Float) throws {
        try Self.verifyBrightness(target, actual: brightness(), level: reportedBacklightLevel())
    }

    static func verifyBrightness(_ target: Float, actual: Float, level: Float?) throws {
        let matched = target == 0 ? actual == 0 : actual > 0 && abs(actual - target) <= 0.005
        let offConfirmed = target != 0 || level == nil || level == 0
        guard matched, offConfirmed else { throw ProbeError("背光读回与目标不符") }
    }

    func requireWriteSupport() throws {
        guard write != nil else { throw ProbeError("写入方法缺失或 ABI 不匹配") }
    }

    func setBrightness(_ value: Float) throws {
        guard let write, value.isFinite, (0...1).contains(value) else {
            throw ProbeError("写入方法不可用或目标亮度无效")
        }
        guard write(client, writeSelector, value, keyboardID) else {
            throw ProbeError("CoreBrightness 拒绝写入 \(value)")
        }
    }

    private static func implementation<T>(_ type: NSObject.Type, _ selector: Selector,
                                          _ expected: [String], as _: T.Type) throws -> T {
        guard let method = class_getInstanceMethod(type, selector),
              Int(method_getNumberOfArguments(method)) == expected.count - 1 else {
            throw ProbeError("方法不可用或参数数量不匹配，\(selector)")
        }
        let encodings = [method_copyReturnType(method)] + (0..<method_getNumberOfArguments(method)).map {
            method_copyArgumentType(method, $0)
        }
        let actual = encodings.map { pointer in
            guard let pointer else { return "?" }
            defer { free(pointer) }
            return String(cString: pointer)
        }
        guard actual == expected else {
            throw ProbeError("ABI 不匹配，\(selector) 返回及参数类型为 \(actual)")
        }
        return unsafeBitCast(method_getImplementation(method), to: T.self)
    }
}
