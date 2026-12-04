import Foundation

@MainActor
public final class SleepLease {
    public typealias Result = (HelperReplyCode, String)

    public enum Journal: Equatable {
        case absent
        case unverified
        case owned(String)
    }

    private struct Owner {
        let id: UUID
        let uid: UInt32
        let revision: String
    }

    private let read: () -> PowerMode
    private let revision: (Bool) -> String?
    private let write: (Bool) -> Bool
    private let safe: () -> String?
    private let console: (UInt32) -> Bool
    private let journal: () -> Journal
    private let record: (Journal) throws -> Void
    private var owner: Owner?
    private var pendingRevision: String?
    private var retryIndex = 0

    public init(read: @escaping () -> PowerMode, revision: @escaping (Bool) -> String?,
                write: @escaping (Bool) -> Bool, safe: @escaping () -> String?,
                console: @escaping (UInt32) -> Bool, journal: @escaping () -> Journal,
                record: @escaping (Journal) throws -> Void) {
        self.read = read
        self.revision = revision
        self.write = write
        self.safe = safe
        self.console = console
        self.journal = journal
        self.record = record
    }

    public var active: Bool { owner != nil }

    public var recoveryInterval: TimeInterval? {
        pendingRevision == nil ? nil : [15, 60, 300][retryIndex]
    }

    public func status(_ id: UUID) -> Result {
        switch read() {
        case .native:
            if owner == nil, journal() != .absent { return finishRecovery() }
            return (.native, "")
        case .globallyDisabled:
            if owner?.id == id { return (.awake, "") }
            if pendingRevision != nil { return (.unconfirmed, "正在重试恢复原生休眠") }
            if journal() != .absent { return (.unconfirmed, "休眠设置归属待核对") }
            return (.busy, "检测到外部禁用休眠")
        case .uncertain:
            return (.unconfirmed, "系统休眠状态不一致")
        }
    }

    public func set(_ enabled: Bool, id: UUID, uid: UInt32) -> Result {
        guard console(uid) else { return (.failed, "当前用户会话已失效") }
        if !enabled { return release(id) }
        if let owner {
            return owner.id == id ? status(id) : (.busy, "另一会话正在控制休眠")
        }

        let initial = status(id)
        guard initial.0 == .native else { return initial }
        if let reason = safe() { return (.failed, reason) }
        guard let before = revision(false) else { return (.failed, "无法核对原生休眠设置") }
        do { try record(.unverified) }
        catch { return (.failed, "无法持久保存休眠恢复记录") }

        guard console(uid), safe() == nil, read() == .native, revision(false) == before else {
            do { try record(.absent) }
            catch { return (.unconfirmed, "写前环境变化，恢复记录清理失败") }
            return (.failed, "写前环境发生变化，请重新核对")
        }

        guard write(true), let applied = revision(true), applied != before else {
            if read() == .native, revision(false) == before {
                let result = finishRecovery()
                if result.0 != .native { return result }
                return (.failed, "系统未应用保持唤醒")
            }
            return (.unconfirmed, "写入结果或归属待核对")
        }

        do { try record(.owned(applied)) }
        catch {
            _ = beginRecovery(applied)
            return (.unconfirmed, "无法持久确认休眠控制权，正在恢复")
        }

        guard read() == .globallyDisabled, console(uid), safe() == nil else {
            return beginRecovery(applied)
        }
        owner = Owner(id: id, uid: uid, revision: applied)
        return (.awake, "")
    }

    public func checkSafety() {
        guard let owner else { return }
        if !console(owner.uid) || safe() != nil || read() != .globallyDisabled {
            _ = beginRecovery(owner.revision)
        }
    }

    @discardableResult
    public func release(_ id: UUID) -> Result {
        guard let owner else { return status(id) }
        guard owner.id == id else { return (.busy, "当前会话未持有休眠租约") }
        return beginRecovery(owner.revision)
    }

    /// Reclaim a previously confirmed write only while the exact persisted setting still matches.
    /// A legacy, partial, or unreadable journal never authorizes a write.
    public func recoverOnStartup() {
        switch journal() {
        case .absent:
            break
        case .unverified:
            if read() == .native { _ = finishRecovery() }
        case let .owned(revision):
            _ = beginRecovery(revision)
        }
    }

    public func retryRecovery() {
        guard let pendingRevision else { return }
        retryIndex = min(retryIndex + 1, 2)
        _ = restore(pendingRevision)
    }

    public func shutdown() -> Bool {
        if let owner { return beginRecovery(owner.revision).0 == .native }
        if let pendingRevision { return restore(pendingRevision).0 == .native }
        // A journal awaiting operator verification cannot be repaired by respawning the helper.
        if journal() != .absent, read() == .native { return finishRecovery().0 == .native }
        return true
    }

    private func beginRecovery(_ revision: String) -> Result {
        owner = nil
        pendingRevision = revision
        retryIndex = 0
        return restore(revision)
    }

    private func restore(_ expected: String) -> Result {
        switch read() {
        case .native:
            return finishRecovery()
        case .uncertain:
            return (.unconfirmed, "休眠读数不一致，正在重试")
        case .globallyDisabled:
            break
        }

        guard let current = revision(true) else { return (.unconfirmed, "暂时无法核对休眠归属，正在重试") }
        guard current == expected else {
            // Do not overwrite a newer setting. Keep a marker for operator reconciliation.
            pendingRevision = nil
            do { try record(.unverified) }
            catch { return (.unconfirmed, "设置已由外部修改，恢复记录更新失败") }
            return (.unconfirmed, "设置已由外部修改，等待核对")
        }

        _ = write(false)
        guard read() == .native else { return (.unconfirmed, "恢复原生休眠未确认，正在重试") }
        return finishRecovery()
    }

    private func finishRecovery() -> Result {
        if journal() != .absent {
            do { try record(.absent) }
            catch { return (.unconfirmed, "原生休眠已恢复，恢复记录无法清理") }
        }
        pendingRevision = nil
        return (.native, "")
    }
}
