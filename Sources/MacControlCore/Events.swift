import Foundation

public enum ModuleEvent: Sendable {
    case willSleep
    case sessionResigned
    case applicationLaunched
    case didWake
    case powerSourceChanged
    case displayTopologyChanged
    case deviceTopologyChanged

    public enum Kind: Hashable, Sendable {
        case willSleep, sessionResigned, applicationLaunched, didWake, powerSourceChanged, displayTopologyChanged, deviceTopologyChanged
    }

    var kind: Kind {
        switch self {
        case .willSleep: .willSleep
        case .sessionResigned: .sessionResigned
        case .applicationLaunched: .applicationLaunched
        case .didWake: .didWake
        case .powerSourceChanged: .powerSourceChanged
        case .displayTopologyChanged: .displayTopologyChanged
        case .deviceTopologyChanged: .deviceTopologyChanged
        }
    }
}

@MainActor
final class EventHub {
    private struct Subscription {
        let token: UUID
        let kind: ModuleEvent.Kind
        let receive: @MainActor (ModuleEvent) -> Void
    }

    private struct Source {
        let token: UUID
        let stop: @MainActor () -> Void
    }

    private let factories: [ModuleEvent.Kind: ModuleHost.EventSource]
    private var sources: [ModuleEvent.Kind: Source] = [:]
    private var subscriptions: [Subscription] = []

    init(factories: [ModuleEvent.Kind: ModuleHost.EventSource]) {
        self.factories = factories
    }

    func subscribe(to kind: ModuleEvent.Kind, _ receive: @escaping @MainActor (ModuleEvent) -> Void) throws -> UUID {
        if sources[kind] == nil, let start = factories[kind] {
            let sourceToken = UUID()
            let stop = try start { [weak self] event in
                guard event.kind == kind, self?.sources[kind]?.token == sourceToken else { return }
                self?.publish(event)
            }
            sources[kind] = Source(token: sourceToken, stop: stop)
        }
        let token = UUID()
        subscriptions.append(Subscription(token: token, kind: kind, receive: receive))
        return token
    }

    func unsubscribe(_ token: UUID) {
        guard let index = subscriptions.firstIndex(where: { $0.token == token }) else { return }
        let kind = subscriptions.remove(at: index).kind
        if !subscriptions.contains(where: { $0.kind == kind }) {
            sources.removeValue(forKey: kind)?.stop()
        }
    }

    func publish(_ event: ModuleEvent) {
        let tokens = subscriptions.filter { $0.kind == event.kind }.map(\.token)
        for token in tokens {
            subscriptions.first { $0.token == token }?.receive(event)
        }
    }
}
