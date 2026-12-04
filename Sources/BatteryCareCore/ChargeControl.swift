import Foundation

public struct ChargeSettings: Equatable {
    public static let defaultLimit = 80
    public static let defaultGap = 5
    public static let limits = 50...100
    public static let gaps = 2...15

    public let upper: Int
    public let gap: Int
    public var lower: Int { upper - gap }

    public init?(upper: Int, gap: Int) {
        guard Self.limits.contains(upper), Self.gaps.contains(gap) else { return nil }
        self.upper = upper
        self.gap = gap
    }
}

public struct ChargeSample: Equatable {
    public let percentage: Int
    public let isOnAC: Bool

    public init?(percentage: Int, isOnAC: Bool) {
        guard (0...100).contains(percentage) else { return nil }
        self.percentage = percentage
        self.isOnAC = isOnAC
    }
}

public enum ChargeConflict: Equatable {
    case clear, competingController, unknown
}

public enum ChargeJournalState: String {
    case clean, mayHaveWritten, ownershipUncertain
}

public protocol ChargeBackend: AnyObject {
    func conflict() -> ChargeConflict
    func inhibition() throws -> Bool
    func setInhibition(_ inhibited: Bool, expecting previous: Bool) throws
    func journal() throws -> ChargeJournalState
    func writeJournal(_ state: ChargeJournalState) throws
}

public enum ChargeControlError: Error {
    case badReadback, invalidJournal, ownershipChanged, unavailable
}

public enum ChargeStatus: String {
    case disabled, belowLimit, holding, onBattery, toppingUp, waitingForSample
    case competingController, observationUnavailable, unknownInitialInhibition
    case recoveryRequired, invalidSettings, helperUnavailable, controllerBusy
}

@MainActor
public final class ChargeController {
    public private(set) var status: ChargeStatus = .disabled
    public private(set) var isEnabled = false

    private let backend: ChargeBackend
    private var settings: ChargeSettings?
    private var inhibitionOwned = false
    private var topUpUntil: TimeInterval?
    private let topUpDuration: TimeInterval = 4 * 60 * 60

    public init(backend: ChargeBackend) {
        self.backend = backend
    }

    /// Run before accepting a new session, including after a helper restart.
    public func recover() {
        guard !isEnabled else { return }
        do {
            switch try backend.journal() {
            case .clean:
                status = .disabled
            case .mayHaveWritten:
                if inhibitionOwned {
                    try restore()
                    status = .disabled
                } else if try !backend.inhibition() {
                    try backend.writeJournal(.clean)
                    status = .disabled
                } else {
                    try backend.writeJournal(.ownershipUncertain)
                    status = .recoveryRequired
                }
            case .ownershipUncertain:
                if try !backend.inhibition() {
                    try backend.writeJournal(.clean)
                    inhibitionOwned = false
                    status = .disabled
                } else {
                    status = .recoveryRequired
                }
            }
        } catch {
            status = .recoveryRequired
        }
    }

    public func enable(_ settings: ChargeSettings, sample: ChargeSample?, now: TimeInterval) {
        if isEnabled {
            let raised = self.settings.map { settings.upper > $0.upper } ?? false
            self.settings = settings
            evaluate(sample, now: now, raisedLimit: raised)
            return
        }
        recover()
        guard status == .disabled else { return }
        switch backend.conflict() {
        case .competingController:
            status = .competingController
            return
        case .unknown:
            status = .observationUnavailable
            return
        case .clear:
            break
        }
        do {
            guard try !backend.inhibition() else {
                status = .unknownInitialInhibition
                return
            }
        } catch {
            status = .observationUnavailable
            return
        }
        self.settings = settings
        isEnabled = true
        update(sample, now: now)
    }

    public func chargeToFull(_ sample: ChargeSample?, now: TimeInterval) {
        guard isEnabled, sample?.isOnAC == true else { return }
        topUpUntil = now + topUpDuration
        update(sample, now: now)
    }

    public func cancelTopUp(_ sample: ChargeSample?, now: TimeInterval) {
        guard isEnabled else { return }
        topUpUntil = nil
        update(sample, now: now)
    }

    public func update(_ sample: ChargeSample?, now: TimeInterval) {
        evaluate(sample, now: now, raisedLimit: false)
    }

    private func evaluate(_ sample: ChargeSample?, now: TimeInterval, raisedLimit: Bool) {
        guard isEnabled, let settings else { return }
        let conflict = backend.conflict()
        guard conflict == .clear else {
            stopForConflict(conflict)
            return
        }
        do {
            // An unexpected gate change may belong to another writer. Do not reassert a value.
            guard try backend.inhibition() == inhibitionOwned else {
                stopForConflict(.competingController)
                return
            }
            guard let sample else {
                if inhibitionOwned { try restore() }
                status = .waitingForSample
                return
            }
            if !sample.isOnAC {
                topUpUntil = nil
                if inhibitionOwned { try restore() }
                status = .onBattery
                return
            }
            if let deadline = topUpUntil {
                if now < deadline, sample.percentage < 100 {
                    if inhibitionOwned { try restore() }
                    status = .toppingUp
                    return
                }
                topUpUntil = nil
            }

            if inhibitionOwned && (sample.percentage <= settings.lower
                || (raisedLimit && sample.percentage < settings.upper)
                || settings.upper == 100) {
                try restore()
            } else if !inhibitionOwned && sample.percentage >= settings.upper && settings.upper < 100 {
                try backend.writeJournal(.mayHaveWritten)
                try backend.setInhibition(true, expecting: false)
                guard try backend.inhibition() else { throw ChargeControlError.badReadback }
                inhibitionOwned = true
            }
            status = inhibitionOwned ? .holding : .belowLimit
        } catch {
            isEnabled = false
            topUpUntil = nil
            status = .recoveryRequired
            if let error = error as? ChargeControlError, error == .ownershipChanged {
                stopForConflict(.competingController)
            } else if (try? backend.journal()) == .mayHaveWritten {
                do {
                    if inhibitionOwned {
                        try restore()
                        status = .observationUnavailable
                    } else {
                        recover()
                    }
                } catch {
                    status = .recoveryRequired
                }
            }
        }
    }

    public func disable() {
        isEnabled = false
        topUpUntil = nil
        recover()
    }

    private func restore() throws {
        do {
            if try backend.inhibition() {
                // The backend rechecks exclusivity immediately before every actual write.
                try backend.setInhibition(false, expecting: true)
            }
        } catch let error as ChargeControlError where error == .ownershipChanged {
            inhibitionOwned = false
            try backend.writeJournal(.ownershipUncertain)
            throw error
        }
        guard try !backend.inhibition() else { throw ChargeControlError.badReadback }
        try backend.writeJournal(.clean)
        inhibitionOwned = false
    }

    private func stopForConflict(_ conflict: ChargeConflict) {
        isEnabled = false
        topUpUntil = nil
        status = conflict == .competingController ? .competingController : .observationUnavailable
        if inhibitionOwned {
            inhibitionOwned = false
            try? backend.writeJournal(.ownershipUncertain)
            status = .recoveryRequired
        }
    }
}

@objc public protocol ChargeHelperProtocol {
    func setEnabled(_ enabled: Bool, upper: Int, gap: Int,
                    reply: @escaping @Sendable (String, Bool) -> Void)
    func topUp(_ enabled: Bool, reply: @escaping @Sendable (String, Bool) -> Void)
    func heartbeat(reply: @escaping @Sendable (String, Bool) -> Void)
}

public let chargeHelperService = "com.maccontrol.batterycare.helper"
