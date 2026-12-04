import Foundation
import SmartSleepKit
import Testing

@MainActor
struct SleepLeaseTests {
    @MainActor private final class Fixture {
        var mode = PowerMode.native
        var journal = SleepLease.Journal.absent
        var allowed = true
        var console: UInt32 = 501
        var writes: [Bool] = []
        var revision = "initial"
        var revisionAvailable = true
        var failedRestores = 0
        var recordFailure: SleepLease.Journal?
        var afterWrite: (() -> Void)?
        var afterRecord: (() -> Void)?
        var reportWriteFailure = false

        func engine() -> SleepLease {
            SleepLease(read: { self.mode }, revision: {
                guard self.revisionAvailable,
                      self.mode == ($0 ? .globallyDisabled : .native) else { return nil }
                return self.revision
            }, write: {
                self.writes.append($0)
                if !$0, self.failedRestores > 0 {
                    self.failedRestores -= 1
                    return false
                }
                self.mode = $0 ? .globallyDisabled : .native
                self.revision = "write-\(self.writes.count)"
                self.afterWrite?()
                return !self.reportWriteFailure
            }, safe: { self.allowed ? nil : "保护触发" }, console: { self.console == $0 },
            journal: { self.journal }, record: {
                if self.recordFailure == $0 { throw CocoaError(.fileWriteUnknown) }
                self.journal = $0
                self.afterRecord?()
            })
        }
    }

    @Test func repeatedRequestsAndForeignConnectionsCannotChangeAnotherLease() {
        let fixture = Fixture()
        let engine = fixture.engine()
        let first = UUID()
        let second = UUID()
        #expect(engine.set(true, id: first, uid: 501).0 == .awake)
        #expect(engine.set(true, id: first, uid: 501).0 == .awake)
        #expect(engine.set(true, id: second, uid: 501).0 == .busy)
        #expect(engine.set(false, id: second, uid: 501).0 == .busy)
        #expect(engine.release(second).0 == .busy)
        #expect(engine.release(first).0 == .native)
        #expect(engine.release(first).0 == .native)
        #expect(engine.set(true, id: second, uid: 501).0 == .awake)
        #expect(fixture.writes == [true, false, true])
    }

    @Test func orphanedSessionRetriesOnACWithBackoffAndStopsAfterSuccess() {
        let fixture = Fixture()
        fixture.failedRestores = 3
        let engine = fixture.engine()
        let id = UUID()
        #expect(engine.set(true, id: id, uid: 501).0 == .awake)
        #expect(engine.release(id).0 == .unconfirmed)
        #expect(!engine.active)
        #expect(engine.recoveryInterval == 15)
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .unconfirmed)
        engine.retryRecovery()
        #expect(engine.recoveryInterval == 60)
        engine.retryRecovery()
        #expect(engine.recoveryInterval == 300)
        engine.retryRecovery()
        #expect(engine.recoveryInterval == nil)
        #expect(fixture.mode == .native)
        #expect(fixture.journal == .absent)
        #expect(fixture.writes == [true, false, false, false, false])
    }

    @Test func restartedHelperRestoresExactOwnedRevisionWithoutTakingAnotherLease() {
        let fixture = Fixture()
        let id = UUID()
        #expect(fixture.engine().set(true, id: id, uid: 501).0 == .awake)
        let restarted = fixture.engine()
        restarted.recoverOnStartup()
        #expect(restarted.status(id).0 == .native)
        #expect(fixture.journal == .absent)
        #expect(fixture.writes == [true, false])
        fixture.engine().recoverOnStartup()
        #expect(fixture.writes == [true, false])
    }

    @Test func restartedHelperRetriesUncertainBootState() {
        let fixture = Fixture()
        fixture.journal = .owned(fixture.revision)
        fixture.mode = .uncertain
        let restarted = fixture.engine()
        restarted.recoverOnStartup()
        #expect(restarted.recoveryInterval == 15)
        #expect(fixture.writes.isEmpty)
        fixture.mode = .globallyDisabled
        restarted.retryRecovery()
        #expect(restarted.recoveryInterval == nil)
        #expect(fixture.writes == [false])
    }

    @Test func externalChangeToSameValueInvalidatesOwnership() {
        let fixture = Fixture()
        let id = UUID()
        let engine = fixture.engine()
        #expect(engine.set(true, id: id, uid: 501).0 == .awake)
        fixture.revision = "new-external-revision"
        #expect(engine.release(id).0 == .unconfirmed)
        #expect(engine.recoveryInterval == nil)
        #expect(fixture.journal == .unverified)
        fixture.engine().recoverOnStartup()
        #expect(fixture.writes == [true])
        #expect(fixture.mode == .globallyDisabled)
    }

    @Test func mismatchedPersistedRevisionDoesNotAuthorizeStartupWrite() {
        let fixture = Fixture()
        fixture.journal = .owned("previous-revision")
        fixture.mode = .globallyDisabled
        fixture.engine().recoverOnStartup()
        #expect(fixture.journal == .unverified)
        #expect(fixture.writes.isEmpty)
    }

    @Test func legacyJournalAndExternalDisabledBaselineArePreserved() {
        let fixture = Fixture()
        fixture.mode = .globallyDisabled
        let id = UUID()
        #expect(fixture.engine().set(true, id: id, uid: 501).0 == .busy)
        fixture.journal = .unverified
        let restarted = fixture.engine()
        restarted.recoverOnStartup()
        #expect(restarted.set(false, id: id, uid: 501).0 == .unconfirmed)
        #expect(restarted.shutdown())
        #expect(fixture.journal == .unverified)
        #expect(fixture.writes.isEmpty)
        fixture.mode = .native
        #expect(restarted.status(id).0 == .native)
        #expect(fixture.journal == .absent)
    }

    @Test func unacknowledgedEnableDoesNotGuessAtOwnership() {
        let fixture = Fixture()
        fixture.reportWriteFailure = true
        let id = UUID()
        #expect(fixture.engine().set(true, id: id, uid: 501).0 == .unconfirmed)
        #expect(fixture.journal == .unverified)
        let restarted = fixture.engine()
        restarted.recoverOnStartup()
        #expect(restarted.recoveryInterval == nil)
        #expect(fixture.writes == [true])
    }

    @Test func missingRevisionOrJournalWritePreventsEnable() {
        let fixture = Fixture()
        fixture.revisionAvailable = false
        let engine = fixture.engine()
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .failed)
        fixture.revisionAvailable = true
        fixture.recordFailure = .unverified
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .failed)
        #expect(fixture.writes.isEmpty)
    }

    @Test func changeDuringPreparationDoesNotWrite() {
        let fixture = Fixture()
        fixture.afterRecord = {
            if fixture.journal == .unverified { fixture.mode = .globallyDisabled }
        }
        defer { fixture.afterRecord = nil }
        #expect(fixture.engine().set(true, id: UUID(), uid: 501).0 == .failed)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.journal == .absent)
        #expect(fixture.mode == .globallyDisabled)
    }

    @Test func failedReceiptPersistenceReleasesLiveWrite() {
        let fixture = Fixture()
        fixture.recordFailure = .owned("write-1")
        let engine = fixture.engine()
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .unconfirmed)
        #expect(fixture.writes == [true, false])
        #expect(fixture.journal == .absent)
        #expect(fixture.mode == .native)
    }

    @Test func failedCleanupRetriesWithoutRewritingAlreadyNativeState() {
        let fixture = Fixture()
        let id = UUID()
        let engine = fixture.engine()
        #expect(engine.set(true, id: id, uid: 501).0 == .awake)
        fixture.recordFailure = .absent
        #expect(engine.release(id).0 == .unconfirmed)
        #expect(engine.recoveryInterval == 15)
        fixture.recordFailure = nil
        engine.retryRecovery()
        #expect(fixture.journal == .absent)
        #expect(fixture.writes == [true, false])
    }

    @Test func unplugDuringEnableRollsBackBeforeReply() {
        let fixture = Fixture()
        fixture.afterWrite = { [weak fixture] in fixture?.allowed = false }
        let engine = fixture.engine()
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .native)
        #expect(fixture.writes == [true, false])
        #expect(fixture.journal == .absent)
    }

    @Test func consoleSwitchRevokesLeaseAndRejectsStaleMessages() {
        let fixture = Fixture()
        let engine = fixture.engine()
        let id = UUID()
        #expect(engine.set(true, id: id, uid: 501).0 == .awake)
        fixture.console = 502
        engine.checkSafety()
        #expect(engine.set(true, id: id, uid: 501).0 == .failed)
        #expect(fixture.writes == [true, false])
    }

    @Test func shutdownFailureLeavesReceiptForRelaunch() {
        let fixture = Fixture()
        let engine = fixture.engine()
        #expect(engine.set(true, id: UUID(), uid: 501).0 == .awake)
        fixture.failedRestores = 1
        #expect(!engine.shutdown())
        #expect(fixture.journal == .owned("write-1"))
        let restarted = fixture.engine()
        restarted.recoverOnStartup()
        #expect(restarted.recoveryInterval == nil)
        #expect(fixture.mode == .native)
        #expect(fixture.writes == [true, false, false])
    }
}
