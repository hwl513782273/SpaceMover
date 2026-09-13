//  SessionStore.swift — 会话仓库：只读读取 + 安全迁移（备份/事务/回滚）
//  机制参考开源项目 koi128bit/WorkBuddy-Switch（MIT），按 SpaceMover 结构重写。
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

struct SessionResumeMutation: Sendable {
    let reassignedToCurrentAccount: Bool
    let restoredFromTrash: Bool
    let backupURL: URL?

    var changedLocalState: Bool { reassignedToCurrentAccount || restoredFromTrash }
}

struct SessionUsage: Sendable {
    var input: Int
    var output: Int
    var cacheRead: Int
    var reasoning: Int
}

/// 批量迁移结果
struct BatchReassignResult: Sendable {
    let moved: Int
    let backupURL: URL?
}

struct SessionStore: Sendable {
    private let databaseURL: URL
    private let backupDirectoryURL: URL

    init(
        databaseURL: URL = SessionPaths.database,
        backupDirectoryURL: URL = SessionPaths.migrationBackups
    ) {
        self.databaseURL = databaseURL
        self.backupDirectoryURL = backupDirectoryURL
    }

    var databaseExists: Bool {
        FileManager.default.fileExists(atPath: databaseURL.path)
    }

    // MARK: 供跨机导入等写操作使用

    /// 创建一致性备份（供导入等多行写操作复用）
    func backupNow() throws -> URL { try createBackup() }

    /// 用指定备份恢复整个会话数据库（批量迁移 / 切换账号失败时回滚用）
    func restoreFromBackup(_ backupURL: URL) throws {
        try restoreDatabase(from: backupURL)
    }

    /// 读取一条会话的完整原始行（全部列）
    func rawRow(sessionID: String) throws -> [String: SQLiteValue]? {
        guard databaseExists else { throw SessionStoreError.databaseUnavailable }
        let db = try SessionDatabase(url: databaseURL, readOnly: true)
        return try db.query("SELECT * FROM sessions WHERE id = ?", bindings: [.text(sessionID)]).first
    }

    /// sessions 表的列名列表
    func columnList() throws -> [String] {
        let db = try SessionDatabase(url: databaseURL, readOnly: true)
        return try db.query("PRAGMA table_info(sessions)").compactMap { $0["name"]?.string }
    }

    /// 在事务中插入会话行；若主键已存在则跳过（不覆盖）。返回实际插入数。
    func insertRows(_ rows: [[String: SQLiteValue]], columns: [String]) throws -> Int {
        guard !rows.isEmpty else { return 0 }
        let db = try SessionDatabase(url: databaseURL, readOnly: false)
        let existing = Set(try db.query("SELECT id FROM sessions").compactMap { $0["id"]?.string })
        let placeholders = columns.map { _ in "?" }.joined(separator: ", ")
        let columnSQL = columns.map { "\"\($0)\"" }.joined(separator: ", ")
        var inserted = 0
        try db.transaction {
            for row in rows {
                guard let id = row["id"]?.string else { continue }
                if existing.contains(id) { continue }
                let bindings = columns.map { row[$0] ?? .null }
                inserted += try db.execute(
                    "INSERT INTO sessions (\(columnSQL)) VALUES (\(placeholders))",
                    bindings: bindings
                )
            }
        }
        try? db.checkpointWAL()
        return inserted
    }

    /// 事务内 INSERT OR REPLACE（会话转移冲突裁决「用包内版本覆盖本机」时使用）。返回实际写入数。
    func upsertRows(_ rows: [[String: SQLiteValue]], columns: [String]) throws -> Int {
        guard !rows.isEmpty else { return 0 }
        let db = try SessionDatabase(url: databaseURL, readOnly: false)
        let placeholders = columns.map { _ in "?" }.joined(separator: ", ")
        let columnSQL = columns.map { "\"\($0)\"" }.joined(separator: ", ")
        var count = 0
        try db.transaction {
            for row in rows {
                let bindings = columns.map { row[$0] ?? .null }
                count += try db.execute(
                    "INSERT OR REPLACE INTO sessions (\(columnSQL)) VALUES (\(placeholders))",
                    bindings: bindings
                )
            }
        }
        try? db.checkpointWAL()
        return count
    }

    // MARK: 读取会话

    func loadSessions(
        query: String = "",
        accountID: String? = nil,
        includeDeleted: Bool = false
    ) throws -> [SessionRecord] {
        guard databaseExists else { throw SessionStoreError.databaseUnavailable }
        let db = try SessionDatabase(url: databaseURL, readOnly: true)
        let columns = try sessionColumns(db)

        var clauses: [String] = []
        var bindings: [SQLiteValue] = []
        if let accountID, !accountID.isEmpty {
            clauses.append("user_id = ?")
            bindings.append(.text(accountID))
        }
        if !includeDeleted, columns.contains("deleted_at") {
            clauses.append("deleted_at IS NULL")
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let titleExpr = columns.contains("custom_title")
                ? "COALESCE(custom_title, title, '')"
                : "COALESCE(title, '')"
            clauses.append("(\(titleExpr) LIKE ? OR cwd LIKE ?)")
            let pattern = "%\(trimmed)%"
            bindings.append(.text(pattern))
            bindings.append(.text(pattern))
        }
        let predicate = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let titleExpr = columns.contains("custom_title")
            ? "COALESCE(custom_title, title, '未命名对话')"
            : "COALESCE(title, '未命名对话')"
        let updatedExpr = columns.contains("updated_at") ? "updated_at" : "created_at"
        let deletedExpr = columns.contains("deleted_at") ? "deleted_at" : "NULL"
        let modelExpr = columns.contains("model") ? "model" : "NULL"
        let projectExpr = columns.contains("project_id") ? "project_id" : "NULL"
        let orderExpr = columns.contains("last_activity_at")
            ? "COALESCE(last_activity_at, \(updatedExpr), created_at)"
            : "COALESCE(\(updatedExpr), created_at)"

        let rows = try db.query(
            """
            SELECT id, \(titleExpr) AS display_title, user_id, cwd, status, created_at,
                   \(updatedExpr) AS updated_at,
                   \(deletedExpr) AS deleted_at,
                   \(modelExpr) AS model,
                   \(projectExpr) AS project_id
            FROM sessions
            \(predicate)
            ORDER BY \(orderExpr) DESC
            """,
            bindings: bindings
        )
        return rows.compactMap(Self.session(from:))
    }

    /// 按 user_id 聚合出账号列表（含会话数与最近活动）
    func allAccounts() throws -> [AccountInfo] {
        let sessions = try loadSessions(includeDeleted: true)
        var map: [String: (count: Int, last: Date)] = [:]
        for s in sessions {
            let entry = map[s.userID] ?? (0, .distantPast)
            map[s.userID] = (entry.count + 1, max(entry.last, s.updatedAt))
        }
        let snapshot = WorkBuddyAccount.nicknameMap()
        let aliases = AccountAliases.load()
        let identities = AccountSwitcher.availableIdentities()
        let currentUID = WorkBuddyAccount.currentUserID()
        return map.map { key, value in
            let identity = identities[key]
            return AccountInfo(
                id: key,
                nickname: WorkBuddyAccount.displayName(for: key, snapshot: snapshot, alias: aliases),
                sessionCount: value.count,
                lastActivity: value.last,
                hasAlias: aliases[key] != nil,
                nameKnown: WorkBuddyAccount.hasKnownName(for: key, snapshot: snapshot)
                    || aliases[key] != nil,
                canSwitch: identity != nil && key != currentUID,
                switchSource: identity?.sourceLabel,
                tokenExpiry: identity?.tokenExpiry
            )
        }
        .sorted { $0.lastActivity > $1.lastActivity }
    }

    /// 单条会话的 Token 用量（若 session_usage 表存在）
    func usage(sessionID: String) throws -> SessionUsage? {
        guard databaseExists else { return nil }
        let db = try SessionDatabase(url: databaseURL, readOnly: true)
        let tables = Set(try db.query("SELECT name FROM sqlite_master WHERE type='table'")
            .compactMap { $0["name"]?.string })
        guard tables.contains("session_usage") else { return nil }
        let columns = Set(try db.query("PRAGMA table_info(session_usage)")
            .compactMap { $0["name"]?.string })
        func column(_ candidates: [String]) -> String? {
            candidates.first { columns.contains($0) }
        }
        guard let sessionCol = column(["session_id", "sessionId", "id"]) else { return nil }
        let inputCol = column(["input_tokens", "input", "prompt_tokens"])
        let outputCol = column(["output_tokens", "output", "completion_tokens"])
        let cacheCol = column(["cache_read_tokens", "cache_read", "cached_tokens"])
        let reasonCol = column(["reasoning_tokens", "reasoning", "thinking_tokens"])

        let select = [inputCol, outputCol, cacheCol, reasonCol]
            .map { $0.map { "SUM(\($0))" } ?? "0" }
            .joined(separator: ", ")
        let rows = try db.query(
            "SELECT \(select) FROM session_usage WHERE \(sessionCol) = ?",
            bindings: [.text(sessionID)]
        )
        guard let row = rows.first else { return nil }
        let values = row.sorted { $0.key < $1.key }.map { $0.value.int64 ?? 0 }
        guard values.count == 4 else { return nil }
        guard values.contains(where: { $0 != 0 }) else { return nil }
        return SessionUsage(
            input: Int(values[0]), output: Int(values[1]),
            cacheRead: Int(values[2]), reasoning: Int(values[3])
        )
    }

    // MARK: 安全迁移（照搬参考机制）

    func prepareSessionForResume(
        sessionID: String,
        expectedSourceUserID: String,
        targetUserID: String,
        restoreFromTrash: Bool
    ) throws -> SessionResumeMutation {
        guard
            !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !expectedSourceUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !targetUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SessionStoreError.sessionRestoreConflict }
        guard databaseExists else { throw SessionStoreError.databaseUnavailable }

        let initialState = try resumeState(sessionID: sessionID)
        guard initialState.userID == expectedSourceUserID else {
            throw SessionStoreError.sessionRestoreConflict
        }
        if restoreFromTrash {
            guard initialState.supportsTrash else {
                throw SessionStoreError.commandFailed("当前 WorkBuddy 版本不支持会话回收站。")
            }
            guard initialState.isDeleted else { throw SessionStoreError.sessionRestoreConflict }
        } else if initialState.isDeleted {
            throw SessionStoreError.sessionRestoreConflict
        }

        let shouldReassign = expectedSourceUserID != targetUserID
        guard shouldReassign || restoreFromTrash else {
            return SessionResumeMutation(
                reassignedToCurrentAccount: false, restoredFromTrash: false, backupURL: nil
            )
        }

        let backupURL = try createBackup()
        do {
            try performResumeMutation(
                sessionID: sessionID,
                expectedSourceUserID: expectedSourceUserID,
                targetUserID: targetUserID,
                shouldReassign: shouldReassign,
                restoreFromTrash: restoreFromTrash
            )
        } catch let postCommit as PostCommitError {
            do {
                try restoreDatabase(from: backupURL)
            } catch {
                throw SessionStoreError.commandFailed(
                    """
                    对话迁移失败：\(postCommit.underlying.localizedDescription)
                    数据库自动恢复也失败：\(error.localizedDescription)
                    安全备份保留在 \(backupURL.path)
                    """
                )
            }
            throw postCommit.underlying
        }
        pruneBackups(keepingNewest: 5)

        return SessionResumeMutation(
            reassignedToCurrentAccount: shouldReassign,
            restoredFromTrash: restoreFromTrash,
            backupURL: backupURL
        )
    }

    // MARK: 批量迁移（切换账号时携带对话）

    /// 把若干条对话的归属从 sourceUserID 批量改到 targetUserID。
    /// 全程：备份 → 事务内分批 UPDATE → 行数校验 → WAL 检查点后复核；提交后复核失败会回滚数据库。
    func reassignSessions(
        sessionIDs: [String],
        from sourceUserID: String,
        to targetUserID: String
    ) throws -> BatchReassignResult {
        let ids = Array(Set(sessionIDs.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
        guard !ids.isEmpty, sourceUserID != targetUserID else {
            return BatchReassignResult(moved: 0, backupURL: nil)
        }
        guard databaseExists else { throw SessionStoreError.databaseUnavailable }

        let backupURL = try createBackup()
        do {
            let moved = try performBatchReassign(ids: ids, source: sourceUserID, target: targetUserID)
            pruneBackups(keepingNewest: 5)
            return BatchReassignResult(moved: moved, backupURL: backupURL)
        } catch let postCommit as PostCommitError {
            do {
                try restoreDatabase(from: backupURL)
            } catch {
                throw SessionStoreError.commandFailed(
                    """
                    对话批量迁移失败：\(postCommit.underlying.localizedDescription)
                    数据库自动恢复也失败：\(error.localizedDescription)
                    安全备份保留在 \(backupURL.path)
                    """
                )
            }
            throw postCommit.underlying
        }
    }

    // MARK: 内部

    private static let batchChunkSize = 400

    private struct ResumeState {
        let userID: String
        let isDeleted: Bool
        let supportsTrash: Bool
    }

    private struct PostCommitError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    private func sessionColumns(_ db: SessionDatabase) throws -> Set<String> {
        Set(try db.query("PRAGMA table_info(sessions)").compactMap { $0["name"]?.string })
    }

    private func resumeState(sessionID: String) throws -> ResumeState {
        let db = try SessionDatabase(url: databaseURL, readOnly: false)
        return try resumeState(sessionID: sessionID, database: db)
    }

    private func resumeState(sessionID: String, database: SessionDatabase) throws -> ResumeState {
        let columns = try sessionColumns(database)
        let supportsTrash = columns.contains("deleted_at")
        let deletedExpr = supportsTrash ? "deleted_at" : "NULL"
        let rows = try database.query(
            "SELECT user_id, \(deletedExpr) AS deleted_at FROM sessions WHERE id = ?",
            bindings: [.text(sessionID)]
        )
        guard let row = rows.first, let userID = row["user_id"]?.string else {
            throw SessionStoreError.sessionNotFound
        }
        return ResumeState(userID: userID, isDeleted: row["deleted_at"] != .null, supportsTrash: supportsTrash)
    }

    private func createBackup() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: backupDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupDirectoryURL.path)

        let stamp = Int64(Date().timeIntervalSince1970 * 1_000)
        let backupURL = backupDirectoryURL
            .appendingPathComponent("workbuddy-\(stamp)-\(UUID().uuidString).db")
        do {
            let db = try SessionDatabase(url: databaseURL, readOnly: false)
            try db.checkpointWAL()
            try db.backup(to: backupURL)
            // 备份文件独立成单文件（DELETE 日志模式），去掉 -wal/-shm
            if let backupDB = try? SessionDatabase(url: backupURL, readOnly: false) {
                _ = try? backupDB.query("PRAGMA journal_mode = DELETE")
            }
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: backupURL.path + suffix)
                if fm.fileExists(atPath: sidecar.path) { try? fm.removeItem(at: sidecar) }
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            return backupURL
        } catch {
            try? fm.removeItem(at: backupURL)
            throw SessionStoreError.commandFailed("无法创建迁移前数据库备份：\(error.localizedDescription)")
        }
    }

    private func performResumeMutation(
        sessionID: String,
        expectedSourceUserID: String,
        targetUserID: String,
        shouldReassign: Bool,
        restoreFromTrash: Bool
    ) throws {
        let db: SessionDatabase
        do { db = try SessionDatabase(url: databaseURL, readOnly: false) }
        catch {
            throw SessionStoreError.commandFailed("无法打开会话数据库进行迁移：\(error.localizedDescription)")
        }
        let columns: Set<String>
        do { columns = try sessionColumns(db) }
        catch {
            throw SessionStoreError.commandFailed("无法读取会话数据库结构：\(error.localizedDescription)")
        }
        guard columns.contains("id"), columns.contains("user_id") else {
            throw SessionStoreError.commandFailed("会话数据库结构无法识别。")
        }
        if restoreFromTrash, !columns.contains("deleted_at") {
            throw SessionStoreError.commandFailed("当前 WorkBuddy 版本不支持会话回收站。")
        }

        var assignments: [String] = []
        var bindings: [SQLiteValue] = []
        if shouldReassign {
            assignments.append("user_id = ?")
            bindings.append(.text(targetUserID))
        }
        if restoreFromTrash {
            assignments.append("deleted_at = NULL")
            if columns.contains("updated_at") {
                assignments.append("updated_at = ?")
                bindings.append(.integer(Int64(Date().timeIntervalSince1970 * 1_000)))
            }
        }
        bindings.append(.text(sessionID))
        bindings.append(.text(expectedSourceUserID))

        var predicate = "id = ? AND user_id = ?"
        if columns.contains("deleted_at") {
            predicate += restoreFromTrash ? " AND deleted_at IS NOT NULL" : " AND deleted_at IS NULL"
        }

        do {
            try db.transaction {
                let changed = try db.execute(
                    "UPDATE sessions SET \(assignments.joined(separator: ", ")) WHERE \(predicate)",
                    bindings: bindings
                )
                guard changed == 1 else { throw SessionStoreError.sessionRestoreConflict }
                let state = try resumeState(sessionID: sessionID, database: db)
                guard state.userID == targetUserID, !state.isDeleted else {
                    throw SessionStoreError.sessionRestoreConflict
                }
            }
        } catch SessionStoreError.sessionRestoreConflict {
            throw SessionStoreError.sessionRestoreConflict
        } catch {
            throw SessionStoreError.commandFailed("会话迁移事务失败：\(error.localizedDescription)")
        }

        do {
            do { try db.checkpointWAL() }
            catch {
                throw SessionStoreError.commandFailed("迁移提交后的 WAL 检查点失败：\(error.localizedDescription)")
            }
            let finalState = try resumeState(sessionID: sessionID, database: db)
            guard finalState.userID == targetUserID, !finalState.isDeleted else {
                throw SessionStoreError.sessionRestoreConflict
            }
        } catch {
            throw PostCommitError(underlying: error)
        }
    }

    private func performBatchReassign(ids: [String], source: String, target: String) throws -> Int {
        let db: SessionDatabase
        do { db = try SessionDatabase(url: databaseURL, readOnly: false) }
        catch {
            throw SessionStoreError.commandFailed("无法打开会话数据库进行批量迁移：\(error.localizedDescription)")
        }

        let columns: Set<String>
        do { columns = try sessionColumns(db) }
        catch {
            throw SessionStoreError.commandFailed("无法读取会话数据库结构：\(error.localizedDescription)")
        }
        guard columns.contains("id"), columns.contains("user_id") else {
            throw SessionStoreError.commandFailed("会话数据库结构无法识别。")
        }

        var moved = 0
        do {
            try db.transaction {
                var remaining = ids
                while !remaining.isEmpty {
                    let chunk = Array(remaining.prefix(Self.batchChunkSize))
                    remaining.removeFirst(chunk.count)
                    let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
                    let bindings: [SQLiteValue] = [.text(target)]
                        + chunk.map { SQLiteValue.text($0) }
                        + [.text(source)]
                    moved += try db.execute(
                        "UPDATE sessions SET user_id = ? WHERE id IN (\(placeholders)) AND user_id = ?",
                        bindings: bindings
                    )
                }
                guard moved == ids.count else {
                    throw SessionStoreError.commandFailed(
                        "只有 \(moved) / \(ids.count) 条对话仍属于原账号，迁移已回滚，请刷新后重试。"
                    )
                }
            }
        } catch let known as SessionStoreError {
            throw known
        } catch {
            throw SessionStoreError.commandFailed("批量迁移事务失败：\(error.localizedDescription)")
        }

        do {
            do { try db.checkpointWAL() }
            catch {
                throw SessionStoreError.commandFailed("迁移提交后的 WAL 检查点失败：\(error.localizedDescription)")
            }
            var offset = 0
            while offset < ids.count {
                let chunk = Array(ids[offset..<min(offset + Self.batchChunkSize, ids.count)])
                offset += chunk.count
                let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
                let rows = try db.query(
                    "SELECT COUNT(*) AS n FROM sessions WHERE user_id = ? AND id IN (\(placeholders))",
                    bindings: [.text(target)] + chunk.map { SQLiteValue.text($0) }
                )
                let found = Int(rows.first?["n"]?.int64 ?? 0)
                guard found == chunk.count else {
                    throw SessionStoreError.commandFailed(
                        "复核失败：目标账号下只找到 \(found) / \(chunk.count) 条对话。"
                    )
                }
            }
        } catch {
            throw PostCommitError(underlying: error)
        }
        return moved
    }

    private func restoreDatabase(from backupURL: URL) throws {
        let fm = FileManager.default
        let directory = databaseURL.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".spacemover-rollback-\(UUID().uuidString).db")
        try fm.copyItem(at: backupURL, to: tempURL)
        defer { try? fm.removeItem(at: tempURL) }

        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) { try? fm.removeItem(at: sidecar) }
        }
        if fm.fileExists(atPath: databaseURL.path) {
            _ = try fm.replaceItemAt(databaseURL, withItemAt: tempURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: tempURL, to: databaseURL)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
    }

    private func pruneBackups(keepingNewest limit: Int) {
        guard limit > 0 else { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: backupDirectoryURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        let backups = files.filter {
            guard $0.lastPathComponent.hasPrefix("workbuddy-"),
                  $0.pathExtension == "db",
                  let values = try? $0.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isRegularFile == true
        }.sorted {
            let l = (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            return l > r
        }
        for url in backups.dropFirst(limit) { try? FileManager.default.removeItem(at: url) }
    }

    private static func session(from row: [String: SQLiteValue]) -> SessionRecord? {
        guard let id = row["id"]?.string, let userID = row["user_id"]?.string else { return nil }
        return SessionRecord(
            id: id,
            title: row["display_title"]?.string ?? "未命名对话",
            userID: userID,
            workingDirectory: row["cwd"]?.string ?? "",
            status: row["status"]?.string ?? "unknown",
            createdAt: Self.date(row["created_at"]?.int64),
            updatedAt: Self.date(row["updated_at"]?.int64),
            deletedAt: row["deleted_at"]?.int64.map { Self.date($0) },
            model: row["model"]?.string,
            projectID: row["project_id"]?.string
        )
    }

    private static func date(_ ms: Int64?) -> Date {
        guard let ms else { return .distantPast }
        return Date(timeIntervalSince1970: Double(ms) / 1_000)
    }
}
