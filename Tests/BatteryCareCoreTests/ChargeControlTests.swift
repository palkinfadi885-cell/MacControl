import BatteryCareCore
import XCTest

final class ChargeControlTests: XCTestCase {
    private final class Stub: ChargeBackend {
        var health: ChargeConflict = .clear
        var value = false
        var state: ChargeJournalState = .clean
        var changes: [Bool] = []
        var failRestore = false
        var failAfterApplying = false
        var failJournal = false

        func conflict() -> ChargeConflict { health }
        func inhibition() throws -> Bool { value }
        func journal() throws -> ChargeJournalState { state }

        func writeJournal(_ state: ChargeJournalState) throws {
            if failJournal { throw ChargeControlError.invalidJournal }
            self.state = state
        }

        func setInhibition(_ inhibited: Bool, expecting previous: Bool) throws {
            guard health == .clear, value == previous else { throw ChargeControlError.ownershipChanged }
            if failRestore && !inhibited { throw ChargeControlError.badReadback }
            changes.append(inhibited)
            value = inhibited
            if failAfterApplying && inhibited { throw ChargeControlError.badReadback }
        }
    }

    private func sample(_ percentage: Int, ac: Bool = true) -> ChargeSample {
        ChargeSample(percentage: percentage, isOnAC: ac)!
    }

    private var settings: ChargeSettings { ChargeSettings(upper: 80, gap: 5)! }

    @MainActor func testHysteresisAndDisable() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(79), now: 0)
            XCTAssertEqual(controller.status, .belowLimit)
            controller.update(sample(80), now: 1)
            for (time, level) in [79, 80, 76].enumerated() {
                controller.update(sample(level), now: Double(time + 2))
                XCTAssertEqual(controller.status, .holding)
            }
            controller.update(sample(75), now: 5)
            XCTAssertEqual(hardware.changes, [true, false])
            controller.update(sample(80), now: 6)
            controller.disable()
            XCTAssertEqual(controller.status, .disabled)
            XCTAssertEqual(hardware.changes, [true, false, true, false])
            XCTAssertEqual(hardware.state, .clean)
        }
    }

    @MainActor func testTemporaryFullReappliesTargetAndTimesOut() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(80), now: 0)
            controller.chargeToFull(sample(80), now: 1)
            XCTAssertEqual(controller.status, .toppingUp)
            controller.update(sample(99), now: 2)
            XCTAssertEqual(controller.status, .toppingUp)
            controller.update(sample(100), now: 3)
            XCTAssertEqual(controller.status, .holding)
            controller.chargeToFull(sample(89), now: 4)
            controller.update(sample(91), now: 14_405)
            XCTAssertEqual(controller.status, .holding)
            XCTAssertEqual(hardware.changes, [true, false, true, false, true])
        }
    }

    @MainActor func testDisconnectClearsTemporaryFullAndHold() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(81), now: 0)
            controller.chargeToFull(sample(81), now: 1)
            controller.update(sample(85, ac: false), now: 2)
            XCTAssertEqual(controller.status, .onBattery)
            controller.update(sample(85), now: 3)
            XCTAssertEqual(controller.status, .holding)
            controller.update(sample(85, ac: false), now: 4)
            XCTAssertEqual(hardware.state, .clean)
            XCTAssertEqual(hardware.changes, [true, false, true, false])
        }
    }

    @MainActor func testKnownOrUnknownExternalControlDeniesStart() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            hardware.health = .competingController
            controller.enable(settings, sample: sample(91), now: 0)
            XCTAssertEqual(controller.status, .competingController)
            hardware.health = .unknown
            controller.enable(settings, sample: sample(91), now: 1)
            XCTAssertEqual(controller.status, .observationUnavailable)
            hardware.health = .clear
            hardware.value = true
            controller.enable(settings, sample: sample(91), now: 2)
            XCTAssertEqual(controller.status, .unknownInitialInhibition)
            XCTAssertTrue(hardware.changes.isEmpty)
        }
    }

    @MainActor func testExternalWriterAppearsWhileHolding() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(92), now: 0)
            hardware.health = .competingController
            controller.update(sample(92), now: 1)
            XCTAssertFalse(controller.isEnabled)
            XCTAssertEqual(controller.status, .recoveryRequired)
            hardware.health = .clear
            controller.disable()
            XCTAssertEqual(hardware.state, .ownershipUncertain)
            XCTAssertEqual(hardware.changes, [true])
        }
    }

    @MainActor func testFailedRestoreIsRetriedAndVerified() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(80), now: 0)
            hardware.failRestore = true
            controller.disable()
            XCTAssertEqual(controller.status, .recoveryRequired)
            XCTAssertEqual(hardware.state, .mayHaveWritten)
            hardware.failRestore = false
            controller.recover()
            XCTAssertEqual(controller.status, .disabled)
            XCTAssertEqual(hardware.changes, [true, false])
        }
    }

    @MainActor func testMissingSampleReleasesHoldAndCanResume() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(81), now: 0)
            controller.update(nil, now: 1)
            XCTAssertEqual(controller.status, .waitingForSample)
            controller.update(sample(81), now: 2)
            XCTAssertEqual(controller.status, .holding)
            XCTAssertEqual(hardware.changes, [true, false, true])
        }
    }

    @MainActor func testJournalFailurePreventsWrite() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            hardware.failJournal = true
            controller.enable(settings, sample: sample(80), now: 0)
            XCTAssertTrue(hardware.changes.isEmpty)
            XCTAssertFalse(controller.isEnabled)
        }
    }

    @MainActor func testAmbiguousWritePreservesInhibitionForManualReconciliation() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            hardware.failAfterApplying = true
            controller.enable(settings, sample: sample(80), now: 0)
            XCTAssertEqual(hardware.changes, [true])
            XCTAssertEqual(hardware.state, .ownershipUncertain)
            XCTAssertFalse(controller.isEnabled)
        }
    }

    @MainActor func testRestartDoesNotClaimExistingInhibition() async {
        await MainActor.run {
            let hardware = Stub()
            hardware.state = .mayHaveWritten
            hardware.value = true
            let restarted = ChargeController(backend: hardware)
            restarted.recover()
            XCTAssertEqual(restarted.status, .recoveryRequired)
            XCTAssertEqual(hardware.state, .ownershipUncertain)
            XCTAssertTrue(hardware.changes.isEmpty)
            hardware.value = false
            restarted.recover()
            XCTAssertEqual(restarted.status, .disabled)
        }
    }

    @MainActor func testChangeTo100DoesNotInhibitAndValidation() async {
        await MainActor.run {
            XCTAssertNil(ChargeSettings(upper: 49, gap: 5))
            XCTAssertNil(ChargeSettings(upper: 80, gap: 1))
            XCTAssertNil(ChargeSettings(upper: 80, gap: 16))
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(80), now: 0)
            controller.enable(ChargeSettings(upper: 100, gap: 5)!, sample: sample(95), now: 1)
            controller.update(sample(100), now: 2)
            XCTAssertEqual(hardware.changes, [true, false])
            XCTAssertEqual(controller.status, .belowLimit)
        }
    }

    @MainActor func testRaisingTargetResumesFromPreviousHold() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(80), now: 0)
            controller.enable(ChargeSettings(upper: 83, gap: 5)!, sample: sample(80), now: 1)
            XCTAssertEqual(controller.status, .belowLimit)
            XCTAssertEqual(hardware.changes, [true, false])
        }
    }

    @MainActor func testUncertainJournalClearsOnlyAfterNeutralReadback() async {
        await MainActor.run {
            let hardware = Stub()
            hardware.state = .ownershipUncertain
            hardware.value = true
            let controller = ChargeController(backend: hardware)
            controller.disable()
            XCTAssertEqual(controller.status, .recoveryRequired)
            hardware.value = false
            controller.disable()
            XCTAssertEqual(controller.status, .disabled)
            XCTAssertEqual(hardware.state, .clean)
            XCTAssertTrue(hardware.changes.isEmpty)
        }
    }

    @MainActor func testCancelTemporaryFullReappliesLimit() async {
        await MainActor.run {
            let hardware = Stub()
            let controller = ChargeController(backend: hardware)
            controller.enable(settings, sample: sample(80), now: 0)
            controller.chargeToFull(sample(81), now: 1)
            controller.cancelTopUp(sample(82), now: 2)
            XCTAssertEqual(controller.status, .holding)
            XCTAssertEqual(hardware.changes, [true, false, true])
        }
    }
}
