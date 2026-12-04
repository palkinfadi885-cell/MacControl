import Foundation

public enum HardwareResource: String, CaseIterable, Comparable, Sendable {
    case keyboardBacklight, builtInDisplayBrightness, displaySleepPolicy
    case systemSleepPolicy, lowPowerMode, batteryChargingPolicy

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct HardwareControlError: LocalizedError {
    public let errorDescription: String?

    init(_ description: String) {
        errorDescription = description
    }
}

@MainActor
final class HardwareArbiter {
    private enum Occupancy {
        case leased(token: UUID, owner: ModuleID)
        case restoring
        case recovery(restore: @MainActor () throws -> Void)
    }

    private var occupancy: [HardwareResource: Occupancy] = [:]

    var pendingRecovery: [HardwareResource] {
        occupancy.compactMap { resource, state in
            if case .recovery = state { return resource }
            return nil
        }.sorted()
    }

    func acquire(_ resources: Set<HardwareResource>, owner: ModuleID) throws -> HardwareLease {
        guard !resources.isEmpty else { throw HardwareControlError("未指定要控制的系统设置。") }
        for resource in resources.sorted() {
            switch occupancy[resource] {
            case let .leased(_, current):
                throw HardwareControlError("\(resource.rawValue) 正由 \(current.rawValue) 控制。")
            case .restoring, .recovery:
                throw HardwareControlError("\(resource.rawValue) 正在恢复或等待恢复。")
            case nil:
                break
            }
        }
        let token = UUID()
        for resource in resources { occupancy[resource] = .leased(token: token, owner: owner) }
        return HardwareLease(token: token, resources: resources, arbiter: self)
    }

    func release(_ resource: HardwareResource, token: UUID, restore: (@MainActor () throws -> Void)?) throws {
        guard case let .leased(active, _) = occupancy[resource], active == token else { return }
        guard let restore else {
            occupancy[resource] = nil
            return
        }
        try recover(resource, restore: restore)
    }

    func retryRecovery() -> [String] {
        pendingRecovery.compactMap { resource in
            guard case let .recovery(restore) = occupancy[resource] else { return nil }
            do {
                try recover(resource, restore: restore)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private func recover(_ resource: HardwareResource, restore: @MainActor @escaping () throws -> Void) throws {
        occupancy[resource] = .restoring
        do {
            try restore()
            occupancy[resource] = nil
        } catch {
            occupancy[resource] = .recovery(restore: restore)
            throw HardwareControlError("\(resource.rawValue) 恢复失败：\(error.localizedDescription)")
        }
    }
}

@MainActor
public final class HardwareLease {
    private let token: UUID
    private let resources: Set<HardwareResource>
    private weak var arbiter: HardwareArbiter?
    private var restorations: [HardwareResource: @MainActor () throws -> Void] = [:]
    private var mutationOrder: [HardwareResource] = []
    private var mutating = false
    var sessionIsActive: (@MainActor () -> Bool)?
    var onRelease: (@MainActor () -> Void)?
    public private(set) var isActive = true

    fileprivate init(token: UUID, resources: Set<HardwareResource>, arbiter: HardwareArbiter) {
        self.token = token
        self.resources = resources
        self.arbiter = arbiter
    }

    /// Capture the original value once, immediately before the first write.
    /// The returned closure must restore and verify that original value.
    public func mutate(
        _ resource: HardwareResource,
        captureRestore: @MainActor () throws -> (@MainActor () throws -> Void),
        apply: @MainActor () throws -> Void
    ) throws {
        guard isActive, resources.contains(resource), !mutating, sessionIsActive?() != false else {
            throw HardwareControlError("当前租约无法写入 \(resource.rawValue)。")
        }
        mutating = true
        defer { mutating = false }
        if restorations[resource] == nil {
            restorations[resource] = try captureRestore()
            mutationOrder.append(resource)
        }
        do {
            try apply()
        } catch let writeError {
            // A failed write may have partly succeeded. Revoke the entire lease.
            mutating = false
            do { try release() } catch {
                throw HardwareControlError("\(writeError.localizedDescription)；\(error.localizedDescription)")
            }
            throw writeError
        }
    }

    public func release() throws {
        guard !mutating else { throw HardwareControlError("硬件写入期间无法释放租约。") }
        guard isActive else { return }
        isActive = false
        defer {
            onRelease?()
            onRelease = nil
        }
        let untouched = resources.subtracting(mutationOrder).sorted()
        var failures: [String] = []
        for resource in Array(mutationOrder.reversed()) + untouched {
            do {
                try arbiter?.release(resource, token: token, restore: restorations[resource])
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        restorations.removeAll()
        mutationOrder.removeAll()
        if !failures.isEmpty { throw HardwareControlError(failures.joined(separator: "；")) }
    }
}
