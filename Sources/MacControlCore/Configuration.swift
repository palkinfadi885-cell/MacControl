import Foundation

public enum ModuleID: String, CaseIterable, Equatable, Sendable {
    case keyLight, energyDetective, cinemaMode, installTracker, deviceProfiles
    case autoPerformance, smartSleep, batteryCare
}

public struct ConfigurationError: LocalizedError {
    public let errorDescription: String?

    init(_ description: String) {
        errorDescription = description
    }
}

@MainActor
final class Configuration {
    private struct Preferences: Codable {
        var version = 1
        var enabled: [String: Bool] = [:]
    }

    private let directory: URL
    private var preferences = Preferences()
    private(set) var loadError: String?

    init(directory: URL) {
        self.directory = directory
        do {
            let data = try Data(contentsOf: preferencesURL)
            let stored = try JSONDecoder().decode(Preferences.self, from: data)
            guard stored.version == preferences.version else {
                throw ConfigurationError("主程序配置版本不受支持。")
            }
            preferences = stored
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A fresh installation starts with all modules disabled.
        } catch {
            loadError = "读取主程序配置失败：\(error.localizedDescription)"
        }
    }

    func isEnabled(_ id: ModuleID) -> Bool {
        preferences.enabled[id.rawValue] == true
    }

    func setEnabled(_ enabled: Bool, for id: ModuleID) throws {
        var updated = preferences
        updated.enabled[id.rawValue] = enabled
        try write(updated, to: preferencesURL)
        preferences = updated
    }

    func settings<Value: Decodable>(_ type: Value.Type, for id: ModuleID, default defaultValue: Value) throws -> Value {
        try validate()
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: settingsURL(id)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return defaultValue
        }
    }

    func saveSettings<Value: Encodable>(_ value: Value, for id: ModuleID) throws {
        try write(value, to: settingsURL(id))
    }

    func validate() throws {
        if let loadError { throw ConfigurationError(loadError) }
    }

    private var preferencesURL: URL {
        directory.appendingPathComponent("Modules.json")
    }

    private func settingsURL(_ id: ModuleID) -> URL {
        directory.appendingPathComponent("\(id.rawValue).json")
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
