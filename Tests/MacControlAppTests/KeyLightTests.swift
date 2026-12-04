import Foundation
import Testing
@testable import MacControlApp

@MainActor
struct KeyLightTests {
    final class Device: BacklightDevice {
        let keyboardID: UInt64 = 7
        var value: Float = 0.25
        var writes: [Float] = []
        func brightness() throws -> Float { value }
        func requireWriteSupport() throws {}
        func setBrightness(_ value: Float) throws { self.value = value; writes.append(value) }
        func verifyBrightness(_ target: Float) throws {
            try CoreBrightness.verifyBrightness(target, actual: value, level: value)
        }
    }

    @Test func sliderWriteIsTrackedAndRestoredBeforeFirstIdleEvent() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: location) }
        let device = Device()
        let session = try BacklightSession(delaySeconds: 5, directory: location, makeDevice: { device },
                                           mayWrite: { true }, onFailure: { Issue.record("\($0)") })
        try session.setOnBrightness(0.5)
        #expect(throws: ProbeError.self) {
            try BacklightSession.setManually(0.4, directory: location, makeDevice: { device })
        }
        try session.stop()
        #expect(device.writes == [0.5, 0.25])
        #expect(!FileManager.default.fileExists(atPath: location.appendingPathComponent("KeyLight-recovery.json").path))
    }

    @Test func externalValueIsPreservedWithSnapshot() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: location) }
        let device = Device()
        let session = try BacklightSession(delaySeconds: 5, directory: location, makeDevice: { device },
                                           mayWrite: { true }, onFailure: { Issue.record("\($0)") })
        try session.setOnBrightness(0.5)
        device.value = 0.7
        #expect(throws: ProbeError.self) { try session.stop() }
        #expect(device.value == 0.7)
        #expect(FileManager.default.fileExists(atPath: location.appendingPathComponent("KeyLight-recovery.json").path))
    }
}
