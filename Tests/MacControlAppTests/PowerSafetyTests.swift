import BatteryCareCore
import ControlSupport
import Foundation
import SmartSleepKit
import Testing

@MainActor
struct PowerSafetyTests {
    @Test func rootHelperSigningArgumentsRejectInvalidShapes() {
        let hash = String(repeating: "a", count: 40)
        #expect(peerSigningRequirement(arguments: ["--cdhash", hash]) == "cdhash H\"\(hash)\"")
        #expect(peerSigningRequirement(arguments: ["--team", "ABCD123456"])?.contains("certificate leaf[subject.OU] = \"ABCD123456\"") == true)
        for input in [[], ["--team"], ["--team", "ABCDEFGHIJ", "extra"], ["--fixture", hash],
                      ["--cdhash", hash.uppercased()], ["--cdhash", "A\" or true"],
                      ["--team", "abcd123456"], ["--team", "ABCD12345é"]] {
            #expect(peerSigningRequirement(arguments: input) == nil)
        }
    }

    private final class PowerFixture: ChargeBackend {
        var ac = true
        var inhibited = false
        var chargeState = ChargeJournalState.clean
        var sleepMode = PowerMode.native
        var sleepState = SleepLease.Journal.absent
        var sleepRevision = 0

        func conflict() -> ChargeConflict { .clear }
        func inhibition() throws -> Bool { inhibited }
        func setInhibition(_ value: Bool, expecting previous: Bool) throws {
            guard inhibited == previous else { throw ChargeControlError.ownershipChanged }
            inhibited = value
        }
        func journal() throws -> ChargeJournalState { chargeState }
        func writeJournal(_ state: ChargeJournalState) throws { chargeState = state }

        @MainActor func sleepLease() -> SleepLease {
            SleepLease(read: { self.sleepMode }, revision: { _ in String(self.sleepRevision) }, write: {
                self.sleepMode = $0 ? .globallyDisabled : .native
                self.sleepRevision += 1
                return true
            }, safe: { self.ac ? nil : "电池供电" }, console: { $0 == 501 },
            journal: { self.sleepState }, record: { self.sleepState = $0 })
        }

        var sample: ChargeSample? { ChargeSample(percentage: 84, isOnAC: ac) }
    }

    @Test func simultaneousPowerModulesReleaseOnUnplugInEitherCallbackOrder() throws {
        let settings = try #require(ChargeSettings(upper: 80, gap: 5))
        for sleepFirst in [true, false] {
            let fixture = PowerFixture()
            let sleep = fixture.sleepLease()
            let charge = ChargeController(backend: fixture)
            let id = UUID()
            #expect(sleep.set(true, id: id, uid: 501).0 == .awake)
            charge.enable(settings, sample: fixture.sample, now: 1)
            #expect(fixture.sleepMode == .globallyDisabled)
            #expect(fixture.inhibited)

            fixture.ac = false
            if sleepFirst {
                sleep.checkSafety()
                charge.update(fixture.sample, now: 2)
            } else {
                charge.update(fixture.sample, now: 2)
                sleep.checkSafety()
            }
            #expect(fixture.sleepMode == .native)
            #expect(fixture.sleepState == .absent)
            #expect(fixture.chargeState == .clean)
            #expect(!fixture.inhibited)
            #expect(charge.status == .onBattery)

            fixture.ac = true
            charge.update(fixture.sample, now: 3)
            #expect(fixture.inhibited)
            #expect(fixture.sleepMode == .native)
            charge.disable()
            #expect(!fixture.inhibited)
            #expect(fixture.chargeState == .clean)
        }
    }

    @Test func restartRecoversConfirmedSleepButPreservesUnknownBatteryOwnership() throws {
        let settings = try #require(ChargeSettings(upper: 80, gap: 5))
        let fixture = PowerFixture()
        #expect(fixture.sleepLease().set(true, id: UUID(), uid: 501).0 == .awake)
        ChargeController(backend: fixture).enable(settings, sample: fixture.sample, now: 1)
        #expect(fixture.inhibited)

        fixture.sleepLease().recoverOnStartup()
        let restartedCharge = ChargeController(backend: fixture)
        restartedCharge.recover()
        #expect(fixture.sleepMode == .native)
        #expect(fixture.sleepState == .absent)
        #expect(restartedCharge.status == .recoveryRequired)
        #expect(fixture.chargeState == .ownershipUncertain)
        #expect(fixture.inhibited)
    }
}
