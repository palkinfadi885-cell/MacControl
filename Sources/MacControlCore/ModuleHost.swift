import Foundation

@MainActor
public protocol MacControlModule: AnyObject {
    func start(in context: ModuleContext) throws
    func stop()
}

public extension MacControlModule {
    func stop() {}
}

@MainActor
public protocol RestoringMacControlModule: MacControlModule {
    var requiresPreparation: Bool { get }
    func prepareToStop() async throws
}

@MainActor
public final class ModuleContext {
    private let id: ModuleID
    private let configuration: Configuration
    private let events: EventHub
    private let hardware: HardwareArbiter
    private var cleanup: [(token: UUID, run: @MainActor () throws -> Void)] = []
    public private(set) var isActive = true

    fileprivate init(id: ModuleID, configuration: Configuration, events: EventHub, hardware: HardwareArbiter) {
        self.id = id
        self.configuration = configuration
        self.events = events
        self.hardware = hardware
    }

    /// Register cancellation immediately after creating a listener, timer or task.
    public func onStop(_ cancel: @escaping @MainActor () -> Void) {
        if isActive { addCleanup(run: cancel) } else { cancel() }
    }

    public func subscribe(to kind: ModuleEvent.Kind, _ receive: @escaping @MainActor (ModuleEvent) -> Void) throws {
        _ = try observe(kind, receive)
    }

    public func observe(_ kind: ModuleEvent.Kind, _ receive: @escaping @MainActor (ModuleEvent) -> Void) throws
        -> @MainActor () -> Void {
        try requireActive()
        let token = try events.subscribe(to: kind) { [weak self] event in
            guard self?.isActive == true else { return }
            receive(event)
        }
        let cleanupToken = UUID()
        let events = self.events
        let cancel: @MainActor () -> Void = { [weak self] in
            self?.cleanup.removeAll { $0.token == cleanupToken }
            events.unsubscribe(token)
        }
        addCleanup(token: cleanupToken, run: cancel)
        return cancel
    }

    public func settings<Value: Decodable>(_ type: Value.Type, default defaultValue: Value) throws -> Value {
        try requireActive()
        return try configuration.settings(type, for: id, default: defaultValue)
    }

    public func saveSettings<Value: Encodable>(_ value: Value) throws {
        try requireActive()
        try configuration.saveSettings(value, for: id)
    }

    public func acquireControl(of resources: Set<HardwareResource>) throws -> HardwareLease {
        try requireActive()
        let lease = try hardware.acquire(resources, owner: id)
        let token = UUID()
        lease.sessionIsActive = { [weak self] in self?.isActive == true }
        lease.onRelease = { [weak self] in self?.cleanup.removeAll { $0.token == token } }
        addCleanup(token: token) { try lease.release() }
        return lease
    }

    private func addCleanup(token: UUID = UUID(), run: @escaping @MainActor () throws -> Void) {
        cleanup.append((token, run))
    }

    private func requireActive() throws {
        guard isActive else { throw ConfigurationError("模块会话已停止。") }
    }

    fileprivate func invalidate() {
        isActive = false
    }

    fileprivate func releaseResources() -> [String] {
        let actions = cleanup.reversed()
        cleanup.removeAll()
        return actions.compactMap { action in
            do {
                try action.run()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }
}

@MainActor
public final class ModuleHost {
    public typealias Factory = @MainActor () throws -> any MacControlModule
    public typealias EventSource = @MainActor (@escaping @MainActor (ModuleEvent) -> Void) throws -> (@MainActor () -> Void)

    public struct Status {
        public let installed: Bool
        public let enabled: Bool
        public let running: Bool
        public let error: String?
    }

    private struct Session {
        let module: any MacControlModule
        let context: ModuleContext

        @MainActor
        func end() -> [String] {
            context.invalidate()
            module.stop()
            return context.releaseResources()
        }
    }

    private let factories: [ModuleID: Factory]
    private let configuration: Configuration
    private let events: EventHub
    private let hardware = HardwareArbiter()
    private var sessions: [ModuleID: Session] = [:]
    private var startOrder: [ModuleID] = []
    private var failures: [ModuleID: String] = [:]
    private var transitioning = false

    public init(
        configurationDirectory: URL,
        factories: [ModuleID: Factory] = [:],
        eventSources: [ModuleEvent.Kind: EventSource] = [:]
    ) {
        configuration = Configuration(directory: configurationDirectory)
        self.factories = factories
        events = EventHub(factories: eventSources)
    }

    public var configurationError: String? { configuration.loadError }
    public var pendingRecovery: [HardwareResource] { hardware.pendingRecovery }

    public func runningModule(for id: ModuleID) -> (any MacControlModule)? {
        sessions[id]?.module
    }

    public func status(for id: ModuleID) -> Status {
        Status(installed: factories[id] != nil, enabled: configuration.isEnabled(id),
               running: sessions[id] != nil, error: failures[id])
    }

    public func startEnabledModules() {
        guard !transitioning, configurationError == nil else { return }
        transitioning = true
        defer { transitioning = false }
        for id in ModuleID.allCases where configuration.isEnabled(id) && sessions[id] == nil {
            guard let factory = factories[id] else { continue }
            do {
                try start(id, using: factory, persist: false)
                failures[id] = nil
            } catch {
                failures[id] = error.localizedDescription
            }
        }
    }

    public func setEnabled(_ enabled: Bool, for id: ModuleID) throws {
        guard let factory = factories[id] else { throw ConfigurationError("模块尚未接入。") }
        guard !transitioning else { throw ConfigurationError("模块生命周期正在切换。") }
        transitioning = true
        defer { transitioning = false }
        try configuration.validate()
        do {
            if enabled {
                if sessions[id] == nil { try start(id, using: factory, persist: true) }
            } else {
                try requirePreparedStop(id)
                // Commit the user's intent before shutting down, including if restoration later fails.
                if configuration.isEnabled(id) { try configuration.setEnabled(false, for: id) }
                try stop(id)
            }
            failures[id] = nil
        } catch {
            failures[id] = error.localizedDescription
            throw error
        }
    }

    public func publish(_ event: ModuleEvent) {
        events.publish(event)
    }

    public func retryRecovery() -> [String] {
        guard !transitioning else { return [] }
        transitioning = true
        defer { transitioning = false }
        return hardware.retryRecovery()
    }

    /// Shut down running sessions while retaining their persisted enablement.
    public func shutdown() -> [String] {
        guard !transitioning else { return ["模块生命周期正在切换。"] }
        transitioning = true
        defer { transitioning = false }
        let order = startOrder.reversed()
        return order.compactMap { id in
            do {
                try stop(id)
                return nil
            } catch {
                failures[id] = error.localizedDescription
                return error.localizedDescription
            }
        }
    }

    private func start(_ id: ModuleID, using factory: Factory, persist: Bool) throws {
        let module = try factory()
        let context = ModuleContext(id: id, configuration: configuration, events: events, hardware: hardware)
        let session = Session(module: module, context: context)
        do {
            try module.start(in: context)
            if persist && !configuration.isEnabled(id) { try configuration.setEnabled(true, for: id) }
            sessions[id] = session
            startOrder.append(id)
        } catch let failure {
            let cleanupFailures = session.end()
            guard cleanupFailures.isEmpty else {
                throw ConfigurationError(([failure.localizedDescription] + cleanupFailures).joined(separator: "；"))
            }
            throw failure
        }
    }

    private func requirePreparedStop(_ id: ModuleID) throws {
        if let module = sessions[id]?.module as? any RestoringMacControlModule, module.requiresPreparation {
            throw ConfigurationError("模块仍在控制硬件或等待恢复确认。")
        }
    }

    private func stop(_ id: ModuleID) throws {
        try requirePreparedStop(id)
        guard let session = sessions.removeValue(forKey: id) else { return }
        startOrder.removeAll { $0 == id }
        let errors = session.end()
        if !errors.isEmpty { throw ConfigurationError(errors.joined(separator: "；")) }
    }
}
