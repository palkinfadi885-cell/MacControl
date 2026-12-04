import AppKit
import ControlSupport
import MacControlCore

@MainActor
func makeProductionHost(directory: URL, fixture: Bool = false) -> ModuleHost {
    ModuleHost(configurationDirectory: directory, factories: [
        .batteryCare: { BatteryCareModule(writable: !fixture && CommandLine.arguments.contains("--battery-care-control"), fixture: fixture) },
        .smartSleep: { SmartSleepModule(writable: !fixture && CommandLine.arguments.contains("--smart-sleep-control"), fixture: fixture) },
        .keyLight: { KeyLightModule(controlAllowed: !fixture && CommandLine.arguments.contains("--keylight-control")) },
    ], eventSources: [
        .willSleep: workspaceSource(NSWorkspace.willSleepNotification, .willSleep),
        .sessionResigned: workspaceSource(NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
        .applicationLaunched: workspaceSource(NSWorkspace.didLaunchApplicationNotification, .applicationLaunched),
        .powerSourceChanged: { receive in
            guard let observer = PowerObservation({ receive(.powerSourceChanged) }) else {
                throw SupportError("无法监听电源状态")
            }
            return { observer.stop() }
        },
    ])
}

@MainActor
private func workspaceSource(_ name: Notification.Name, _ event: ModuleEvent) -> ModuleHost.EventSource {
    { receive in
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { receive(event) }
        }
        return { center.removeObserver(token) }
    }
}
