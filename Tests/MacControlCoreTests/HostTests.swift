import Foundation
import Testing
import MacControlCore

@MainActor
struct HostTests {
    private enum FixtureError: Error { case start, restore, write }

    private final class Fixture: MacControlModule {
        let begin: (ModuleContext) throws -> Void
        let end: () -> Void

        init(start: @escaping (ModuleContext) throws -> Void, stop: @escaping () -> Void = {}) {
            begin = start
            end = stop
        }

        func start(in context: ModuleContext) throws { try begin(context) }
        func stop() { end() }
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test func disabledModulesStayColdAndShareOnlyActiveEventSources() throws {
        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        var deliveries: [ModuleID] = []
        var creations: [ModuleID] = []
        var callbacks: [@MainActor (ModuleEvent) -> Void] = []
        var sourceStops = 0

        func make(_ id: ModuleID) -> ModuleHost.Factory {
            {
                creations.append(id)
                return Fixture { context in
                    try context.subscribe(to: .didWake) { _ in deliveries.append(id) }
                }
            }
        }

        let factories: [ModuleID: ModuleHost.Factory] = [
            .keyLight: make(.keyLight), .smartSleep: make(.smartSleep),
        ]
        let sources: [ModuleEvent.Kind: ModuleHost.EventSource] = [
            .didWake: { publish in
                callbacks.append(publish)
                return { sourceStops += 1 }
            },
        ]
        let host = ModuleHost(configurationDirectory: location, factories: factories, eventSources: sources)
        host.startEnabledModules()
        host.publish(.didWake)
        #expect(creations.isEmpty && deliveries.isEmpty && callbacks.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: location.path))

        try host.setEnabled(true, for: .keyLight)
        try host.setEnabled(true, for: .smartSleep)
        #expect(callbacks.count == 1)
        let old = try #require(callbacks.first)
        old(.willSleep)
        old(.didWake)
        try host.setEnabled(false, for: .keyLight)
        old(.didWake)
        #expect(deliveries == [.keyLight, .smartSleep, .smartSleep])
        #expect(sourceStops == 0)
        #expect(host.shutdown().isEmpty)
        #expect(sourceStops == 1)

        let relaunched = ModuleHost(configurationDirectory: location, factories: factories, eventSources: sources)
        relaunched.startEnabledModules()
        #expect(!relaunched.status(for: .keyLight).running && relaunched.status(for: .smartSleep).running)
        #expect(callbacks.count == 2)
        old(.didWake)
        #expect(deliveries.count == 3)
        callbacks.last?(.didWake)
        #expect(deliveries.count == 4)
        #expect(relaunched.shutdown().isEmpty && sourceStops == 2)
    }

    @Test func failedStartAndFailedPersistenceUndoSessionResources() throws {
        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        var steps: [Int] = []
        let factories: [ModuleID: ModuleHost.Factory] = [
            .keyLight: {
                Fixture { context in
                    context.onStop { steps.append(1) }
                    context.onStop { steps.append(2) }
                    throw FixtureError.start
                } stop: {
                    steps.append(3)
                }
            },
            .smartSleep: {
                Fixture { context in context.onStop { steps.append(4) } }
            },
        ]
        let host = ModuleHost(configurationDirectory: location, factories: factories)
        #expect(throws: FixtureError.start) { try host.setEnabled(true, for: .keyLight) }
        #expect(steps == [3, 2, 1])
        #expect(!host.status(for: .keyLight).enabled && !host.status(for: .keyLight).running)

        try Data().write(to: location)
        #expect(throws: (any Error).self) { try host.setEnabled(true, for: .smartSleep) }
        #expect(steps == [3, 2, 1, 4])
        #expect(!host.status(for: .smartSleep).enabled && !host.status(for: .smartSleep).running)
    }

    @Test func configurationRoundTripsAndCorruptDataFailsClosed() throws {
        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        var context: ModuleContext?
        let factories: [ModuleID: ModuleHost.Factory] = [
            .keyLight: { Fixture { context = $0 } },
            .smartSleep: { Fixture { _ in Issue.record("禁用模块被创建") } },
        ]
        let host = ModuleHost(configurationDirectory: location, factories: factories)
        try host.setEnabled(true, for: .keyLight)
        let firstContext = try #require(context)
        #expect(try firstContext.settings(Int.self, default: 5) == 5)
        try firstContext.saveSettings(7)
        #expect(host.shutdown().isEmpty)
        #expect(throws: (any Error).self) { try firstContext.saveSettings(8) }

        let reloaded = ModuleHost(configurationDirectory: location, factories: factories)
        reloaded.startEnabledModules()
        let secondContext = try #require(context)
        #expect(try secondContext.settings(Int.self, default: 5) == 7)
        #expect(reloaded.shutdown().isEmpty)

        let malformed = Data("{".utf8)
        let manifest = location.appendingPathComponent("Modules.json")
        try malformed.write(to: manifest)
        let broken = ModuleHost(configurationDirectory: location, factories: factories)
        broken.startEnabledModules()
        #expect(broken.configurationError != nil)
        #expect(!broken.status(for: .keyLight).running)
        #expect(throws: (any Error).self) { try broken.setEnabled(true, for: .keyLight) }
        #expect(try Data(contentsOf: manifest) == malformed)
    }

    @Test func exclusiveLeasesRestoreOnceAndBlockConflictsUntilRecovery() throws {
        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        var value = 42
        var restoreFails = true
        var lease: HardwareLease?
        var simulatedDisplayLease: HardwareLease?
        let factories: [ModuleID: ModuleHost.Factory] = [
            .keyLight: {
                Fixture { context in
                    let control = try context.acquireControl(of: [.keyboardBacklight])
                    lease = control
                    for requested in [0, 25] {
                        try control.mutate(.keyboardBacklight, captureRestore: {
                            let original = value
                            return {
                                if restoreFails { throw FixtureError.restore }
                                value = original
                            }
                        }, apply: { value = requested })
                    }
                }
            },
            .cinemaMode: {
                Fixture { context in
                    try context.acquireControl(of: [.keyboardBacklight, .builtInDisplayBrightness]).release()
                }
            },
            .deviceProfiles: {
                Fixture { context in
                    simulatedDisplayLease = try context.acquireControl(of: [.builtInDisplayBrightness])
                }
            },
        ]
        let host = ModuleHost(configurationDirectory: location, factories: factories)
        try host.setEnabled(true, for: .keyLight)
        #expect(value == 25)
        #expect(throws: HardwareControlError.self) { try host.setEnabled(true, for: .cinemaMode) }
        try host.setEnabled(true, for: .deviceProfiles)
        try simulatedDisplayLease?.release()

        #expect(throws: (any Error).self) { try host.setEnabled(false, for: .keyLight) }
        #expect(!host.status(for: .keyLight).enabled && !host.status(for: .keyLight).running)
        #expect(host.pendingRecovery == [.keyboardBacklight])
        #expect(throws: HardwareControlError.self) { try host.setEnabled(true, for: .cinemaMode) }
        #expect(host.retryRecovery().count == 1)
        let expired = try #require(lease)
        #expect(throws: HardwareControlError.self) {
            try expired.mutate(.keyboardBacklight, captureRestore: { {} }, apply: { value = 99 })
        }

        restoreFails = false
        #expect(host.retryRecovery().isEmpty)
        #expect(value == 42 && host.pendingRecovery.isEmpty)
        try host.setEnabled(true, for: .cinemaMode)
        #expect(host.shutdown().isEmpty)
    }

    @Test func partiallyFailedHardwareWriteRevokesLeaseAndRestoresBeforeStartingAnotherModule() throws {
        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        var value = 42
        let factories: [ModuleID: ModuleHost.Factory] = [
            .keyLight: {
                Fixture { context in
                    let control = try context.acquireControl(of: [.keyboardBacklight])
                    #expect(throws: FixtureError.write) {
                        try control.mutate(.keyboardBacklight, captureRestore: {
                            { value = 42 }
                        }, apply: {
                            value = 0
                            throw FixtureError.write
                        })
                    }
                    #expect(!control.isActive)
                }
            },
            .cinemaMode: {
                Fixture { context in
                    try context.acquireControl(of: [.keyboardBacklight]).release()
                }
            },
        ]
        let host = ModuleHost(configurationDirectory: location, factories: factories)
        try host.setEnabled(true, for: .keyLight)
        #expect(value == 42 && host.pendingRecovery.isEmpty)
        try host.setEnabled(true, for: .cinemaMode)
        #expect(host.shutdown().isEmpty)
    }

    @Test func powerModuleMustConfirmReleaseBeforeSynchronousStop() async throws {
        final class RestoringFixture: RestoringMacControlModule {
            var requiresPreparation = true
            func start(in context: ModuleContext) throws {}
            func prepareToStop() async throws { requiresPreparation = false }
        }

        let location = directory()
        defer { try? FileManager.default.removeItem(at: location) }
        let fixture = RestoringFixture()
        let host = ModuleHost(configurationDirectory: location, factories: [.smartSleep: { fixture }])
        try host.setEnabled(true, for: .smartSleep)
        #expect(throws: (any Error).self) { try host.setEnabled(false, for: .smartSleep) }
        #expect(!host.shutdown().isEmpty)
        #expect(host.status(for: .smartSleep).running && host.status(for: .smartSleep).enabled)
        try await fixture.prepareToStop()
        try host.setEnabled(false, for: .smartSleep)
        #expect(!host.status(for: .smartSleep).running)
    }
}
