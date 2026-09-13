//  SessionArchive.swift — 跨电脑会话存档：导出 / 导入（.wbsession）
//  存档 = manifest.json + session.json（会话行）+ messages/<id>.jsonl（对话正文）
//  Copyright © 2026 banqiu. Released under the MIT License.

import CryptoKit
import Foundation

/// 存档里的单个会话条目
struct SessionArchiveManifest: Codable {
    var sessionID: String
    var title: String
    var workingDirectory: String
    var sourceUserID: String
    /// 对话正文相对 ~/.workbuddy 的路径（如 projects/Users-.../xxx.jsonl）
    var messagesRelativePath: String?
    var messagesSHA256: String?
    var messagesBytes: Int?
}

/// 存档总清单
struct SessionArchiveIndex: Codable {
    var format: String
    var version: Int
    var exportedAt: Date
    var appVersion: String
    /// 导出端平台（v1 可选字段："macOS" / "Windows"），旧包没有也能解码
    var platform: String?
    /// 包级 cwd 前缀映射（导入端生成并随结果回显，导出端一般为 nil）
    var cwdPrefixMap: [String: String]?
    var entries: [SessionArchiveManifest]
}

// MARK: - 会话转移：预检 + 裁决 + 执行（2026-09-14 拍板的双阶段流程）

/// 预检出的单条会话
struct TransferPreviewItem: Identifiable {
    enum Kind { case new, conflict }
    let id: String                 // sessionID
    let entry: SessionArchiveManifest
    let kind: Kind
    /// 包内会话行的 updated_at
    let incomingUpdatedAt: Date?
    /// 本机会话的 updated_at（conflict 时有值）
    let localUpdatedAt: Date?
    let localTitle: String?
    /// cwd 在当前映射表下是否命中（由 VM 按最新映射实时计算，不存进预检）
    var suggestUseIncoming: Bool {
        guard let inc = incomingUpdatedAt else { return false }
        guard let loc = localUpdatedAt else { return true }
        return inc > loc
    }
}

/// 预检结果。stagingURL 由调用方在执行完（或放弃）后负责清理。
struct TransferPreview {
    let index: SessionArchiveIndex
    let items: [TransferPreviewItem]
    /// 包内出现过的全部源 cwd（去重、按首次出现排序），供映射表预填
    let sourceCwds: [String]
    let stagingURL: URL
    let rowsByID: [String: [String: RowValue]]
}

/// 用户对冲突会话的裁决：true = 用包内版本覆盖本机；false = 保留本机
typealias TransferChoices = [String: Bool]
/// cwd 映射：源 cwd（或前缀）→ 目标 cwd
typealias TransferMapping = [String: String]

struct SessionImportResult {
    var inserted: Int
    var skipped: Int
    var messagesRestored: Int
    var backupURL: URL?
    var warnings: [String]
}

/// 行值（可 JSON 序列化）
enum RowValue: Codable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(String)

    init(_ value: SQLiteValue) {
        switch value {
        case .null: self = .null
        case .integer(let i): self = .integer(i)
        case .real(let d): self = .real(d)
        case .text(let s): self = .text(s)
        case .blob(let data): self = .blob(data.base64EncodedString())
        }
    }

    var sqlite: SQLiteValue {
        switch self {
        case .null: return .null
        case .integer(let i): return .integer(i)
        case .real(let d): return .real(d)
        case .text(let s): return .text(s)
        case .blob(let b): return .blob(Data(base64Encoded: b) ?? Data())
        }
    }
}

enum SessionArchive {
    static let formatTag = "SpaceMoverSession"

    // MARK: 导出

    /// 把指定会话导出为单个 .wbsession 存档，返回最终文件 URL
    @discardableResult
    static func export(
        sessionIDs: [String],
        to outputURL: URL,
        store: SessionStore = SessionStore()
    ) throws -> URL {
        guard !sessionIDs.isEmpty else {
            throw SessionStoreError.invalidArchive("没有选中任何会话。")
        }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("spacemover-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let messagesDir = staging.appendingPathComponent("messages", isDirectory: true)
        try fm.createDirectory(at: messagesDir, withIntermediateDirectories: true)
        let rowsDir = staging.appendingPathComponent("rows", isDirectory: true)
        try fm.createDirectory(at: rowsDir, withIntermediateDirectories: true)

        var entries: [SessionArchiveManifest] = []
        var exportedRows: [String: [String: RowValue]] = [:]

        for id in sessionIDs {
            guard let raw = try store.rawRow(sessionID: id) else {
                throw SessionStoreError.commandFailed("找不到会话 \(id)。")
            }
            let record = try store.loadSessions(includeDeleted: true).first { $0.id == id }
            exportedRows[id] = raw.mapValues(RowValue.init)

            var manifest = SessionArchiveManifest(
                sessionID: id,
                title: record?.title ?? (raw["title"]?.string ?? "未命名对话"),
                workingDirectory: record?.workingDirectory ?? "",
                sourceUserID: raw["user_id"]?.string ?? "",
                messagesRelativePath: nil,
                messagesSHA256: nil,
                messagesBytes: nil
            )

            if let source = locateMessages(sessionID: id) {
                let dest = messagesDir.appendingPathComponent("\(id).jsonl")
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: source, to: dest)
                if let data = try? Data(contentsOf: dest) {
                    manifest.messagesSHA256 = sha256Hex(data)
                    manifest.messagesBytes = data.count
                }
                manifest.messagesRelativePath = relativeToWorkBuddy(source)
            }
            entries.append(manifest)
        }

        // 会话行（含全部列）单独存，导入端按列名自适应
        let rowsWrapper = ExportedRows(capturedAt: Date(), sessions: exportedRows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(rowsWrapper)
            .write(to: rowsDir.appendingPathComponent("sessions.json"))

        let index = SessionArchiveIndex(
            format: formatTag,
            version: 1,
            exportedAt: Date(),
            appVersion: AppInfo.version,
            platform: "macOS",
            cwdPrefixMap: nil,
            entries: entries
        )
        try encoder.encode(index).write(to: staging.appendingPathComponent("manifest.json"))

        try? fm.removeItem(at: outputURL)
        try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", staging.path, outputURL.path])
        return outputURL
    }

    // MARK: 导入

    static func importArchive(
        _ archiveURL: URL,
        targetUserID: String,
        store: SessionStore = SessionStore()
    ) throws -> SessionImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("spacemover-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        try run("/usr/bin/ditto", ["-x", "-k", archiveURL.path, staging.path])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifestURL = staging.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let index = try? decoder.decode(SessionArchiveIndex.self, from: manifestData) else {
            throw SessionStoreError.invalidArchive("缺少或无法解析 manifest.json。")
        }
        guard index.format == formatTag else {
            throw SessionStoreError.invalidArchive("存档格式不匹配（\(index.format)）。")
        }

        let rowsURL = staging.appendingPathComponent("rows/sessions.json")
        var rowsByID: [String: [String: RowValue]] = [:]
        if let data = try? Data(contentsOf: rowsURL),
           let wrapper = try? decoder.decode(ExportedRows.self, from: data) {
            rowsByID = wrapper.sessions
        }

        var warnings: [String] = []
        // 1) 先备份数据库
        let backupURL = try store.backupNow()

        // 2) 恢复正文（写回 projects 相对路径）
        var messagesRestored = 0
        for entry in index.entries {
            guard let rel = entry.messagesRelativePath else {
                warnings.append("「\(entry.title)」存档中没有对话正文。")
                continue
            }
            let src = staging.appendingPathComponent("messages/\(entry.sessionID).jsonl")
            guard fm.fileExists(atPath: src.path) else {
                warnings.append("「\(entry.title)」正文文件缺失，已跳过。")
                continue
            }
            if let expected = entry.messagesSHA256, let data = try? Data(contentsOf: src),
               sha256Hex(data) != expected {
                warnings.append("「\(entry.title)」正文校验和不一致（可能被修改）。")
            }
            let dest = SessionPaths.workBuddyRoot.appendingPathComponent(rel)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                warnings.append("「\(entry.title)」正文已存在，保留本机版本，未覆盖。")
            } else {
                try fm.copyItem(at: src, to: dest)
                messagesRestored += 1
            }
        }

        // 3) 合并会话行（user_id 改写为当前账号；已存在则跳过）
        let columns = try store.columnList()
        var rowsToInsert: [[String: SQLiteValue]] = []
        var skipped = 0
        for entry in index.entries {
            guard var row = rowsByID[entry.sessionID] else {
                warnings.append("「\(entry.title)」缺少会话行，已跳过。")
                skipped += 1
                continue
            }
            if columns.contains("user_id") { row["user_id"] = .text(targetUserID) }
            rowsToInsert.append(row.mapValues { $0.sqlite })
        }
        let inserted = try store.insertRows(rowsToInsert, columns: columns)
        if rowsToInsert.count > inserted {
            warnings.append("有 \(rowsToInsert.count - inserted) 条会话已存在，未重复导入。")
        }

        return SessionImportResult(
            inserted: inserted,
            skipped: skipped,
            messagesRestored: messagesRestored,
            backupURL: backupURL,
            warnings: warnings
        )
    }

    // MARK: 会话转移：统一 slug / cwd 映射 / 预检 / 执行

    /// 统一 slug 规则（两端必须同一实现）：\ 和 / 都当分隔符，去掉开头的分隔符后把其余 / 换成 -。
    /// 例：/Users/x/项目 → Users-x-项目；C:\Users\x\项目 → C:-Users-x-项目
    static func slugName(from cwd: String) -> String {
        var s = cwd.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        return s.replacingOccurrences(of: "/", with: "-")
    }

    /// 应用 cwd 映射：先整 cwd 精确命中，再最长前缀命中（值 + 剩余后缀）；都没有返回原值。
    static func mappedCwd(_ cwd: String, mapping: TransferMapping) -> String {
        if let exact = mapping[cwd], !exact.isEmpty { return exact }
        let hits = mapping.filter { !$0.key.isEmpty && cwd != $0.key && cwd.hasPrefix($0.key) }
        if let best = hits.max(by: { $0.key.count < $1.key.count }) {
            let suffix = cwd.dropFirst(best.key.count)
            return best.value + suffix
        }
        return cwd
    }

    /// 解包 + 与本机比对，产出预检报告。staging 由调用方在执行/放弃后 cleanupStaging()。
    static func preview(archiveURL: URL, store: SessionStore = SessionStore()) throws -> TransferPreview {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("spacemover-transfer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try run("/usr/bin/ditto", ["-x", "-k", archiveURL.path, staging.path])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifestData = try? Data(contentsOf: staging.appendingPathComponent("manifest.json")),
              let index = try? decoder.decode(SessionArchiveIndex.self, from: manifestData) else {
            try? fm.removeItem(at: staging)
            throw SessionStoreError.invalidArchive("缺少或无法解析 manifest.json。")
        }
        guard index.format == formatTag else {
            try? fm.removeItem(at: staging)
            throw SessionStoreError.invalidArchive("存档格式不匹配（\(index.format)）。")
        }
        var rowsByID: [String: [String: RowValue]] = [:]
        if let data = try? Data(contentsOf: staging.appendingPathComponent("rows/sessions.json")),
           let wrapper = try? decoder.decode(ExportedRows.self, from: data) {
            rowsByID = wrapper.sessions
        }

        let local = (try? store.loadSessions(includeDeleted: true)) ?? []
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        var sourceCwds: [String] = []
        for entry in index.entries where !entry.workingDirectory.isEmpty {
            if !sourceCwds.contains(entry.workingDirectory) { sourceCwds.append(entry.workingDirectory) }
        }

        var items: [TransferPreviewItem] = []
        for entry in index.entries {
            let incomingDate = Self.dateFromRow(rowsByID[entry.sessionID]?["updated_at"])
            if let localRow = localByID[entry.sessionID] {
                items.append(TransferPreviewItem(
                    id: entry.sessionID, entry: entry, kind: .conflict,
                    incomingUpdatedAt: incomingDate,
                    localUpdatedAt: localRow.updatedAt, localTitle: localRow.title
                ))
            } else {
                items.append(TransferPreviewItem(
                    id: entry.sessionID, entry: entry, kind: .new,
                    incomingUpdatedAt: incomingDate,
                    localUpdatedAt: nil, localTitle: nil
                ))
            }
        }
        return TransferPreview(
            index: index, items: items, sourceCwds: sourceCwds,
            stagingURL: staging, rowsByID: rowsByID
        )
    }

    static func cleanupStaging(_ preview: TransferPreview) {
        try? FileManager.default.removeItem(at: preview.stagingURL)
    }

    /// 执行导入：正文按「映射后 cwd 重算 slug」落点；新增插入、冲突按裁决 upsert 或跳过。
    /// 全程：备份 → 事务写入，失败向上抛（调用方提示备份位置）。
    struct TransferExecuteResult {
        var insertedRows: Int
        var replacedRows: Int
        var keptLocalRows: Int
        var messagesCopied: Int
        var messagesKeptLocal: Int
        var messagesBackedUp: Int
        var unmappedCount: Int
        var skippedByUser: Int
        var backupURL: URL?
        var warnings: [String]
    }

    static func executeImport(
        preview: TransferPreview,
        mapping: TransferMapping,
        choices: TransferChoices,
        targetUserID: String,
        store: SessionStore = SessionStore()
    ) throws -> TransferExecuteResult {
        let fm = FileManager.default
        var warnings: [String] = []
        let backupURL = try store.backupNow()

        // 1) 正文：映射后 cwd → slug → projects/<slug>/<id>.jsonl
        var messagesCopied = 0
        var messagesKeptLocal = 0
        var messagesBackedUp = 0
        var unmappedCount = 0
        var skippedByUser = 0
        for entry in preview.index.entries {
            if choices[entry.sessionID] == false { skippedByUser += 1; continue }  // 用户明确跳过
            let mapped = mappedCwd(entry.workingDirectory, mapping: mapping)
            if mapped == entry.workingDirectory, mapping[entry.workingDirectory] == nil {
                unmappedCount += 1
            }
            let slug = slugName(from: mapped)
            let src = preview.stagingURL.appendingPathComponent("messages/\(entry.sessionID).jsonl")
            guard fm.fileExists(atPath: src.path) else {
                warnings.append("「\(entry.title)」包内没有对话正文，只导入会话条目。")
                continue
            }
            let destDir = SessionPaths.projects.appendingPathComponent(slug, isDirectory: true)
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let dest = destDir.appendingPathComponent("\(entry.sessionID).jsonl")
            if fm.fileExists(atPath: dest.path) {
                if choices[entry.sessionID] == true {
                    // 覆盖前把本机旧正文改名保留，绝不直接删
                    let stamp = Int64(Date().timeIntervalSince1970)
                    let bak = destDir.appendingPathComponent("\(entry.sessionID).jsonl.bak-\(stamp)")
                    try? fm.moveItem(at: dest, to: bak)
                    messagesBackedUp += 1
                    try fm.copyItem(at: src, to: dest)
                    messagesCopied += 1
                } else {
                    messagesKeptLocal += 1
                }
            } else {
                try fm.copyItem(at: src, to: dest)
                messagesCopied += 1
            }
        }

        // 2) 会话行：新增插入；冲突按裁决 upsert / 保留本机。user_id 一律改写为目标账号。
        let columns = try store.columnList()
        var toInsert: [[String: SQLiteValue]] = []
        var toReplace: [[String: SQLiteValue]] = []
        var keptLocalRows = 0
        for entry in preview.index.entries {
            guard var row = preview.rowsByID[entry.sessionID] else {
                warnings.append("「\(entry.title)」缺少会话行，已跳过。")
                continue
            }
            if columns.contains("user_id") { row["user_id"] = .text(targetUserID) }
            let isConflict = preview.items.first { $0.id == entry.sessionID }?.kind == .conflict
            if isConflict {
                if choices[entry.sessionID] == true {
                    toReplace.append(row.mapValues { $0.sqlite })
                } else {
                    keptLocalRows += 1
                }
            } else {
                toInsert.append(row.mapValues { $0.sqlite })
            }
        }
        let inserted = try store.insertRows(toInsert, columns: columns)
        let replaced = try store.upsertRows(toReplace, columns: columns)
        if inserted < toInsert.count {
            warnings.append("有 \(toInsert.count - inserted) 条在执行途中新出现，未重复插入。")
        }
        return TransferExecuteResult(
            insertedRows: inserted, replacedRows: replaced, keptLocalRows: keptLocalRows,
            messagesCopied: messagesCopied, messagesKeptLocal: messagesKeptLocal,
            messagesBackedUp: messagesBackedUp, unmappedCount: unmappedCount,
            skippedByUser: skippedByUser,
            backupURL: backupURL, warnings: warnings
        )
    }

    private static func dateFromRow(_ value: RowValue?) -> Date? {
        guard case .integer(let ms) = value else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1_000)
    }

    // MARK: 辅助

    /// 把会话标题清理成安全的文件名
    static func safeFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "session" : String(cleaned.prefix(60))
    }

    private struct ExportedRows: Codable {
        var capturedAt: Date
        var sessions: [String: [String: RowValue]]
    }

    /// 在 ~/.workbuddy/projects 下找到 <sessionID>.jsonl
    static func locateMessages(sessionID: String) -> URL? {
        let fm = FileManager.default
        let root = SessionPaths.projects
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let target = "\(sessionID).jsonl"
        for case let url as URL in enumerator where url.lastPathComponent == target {
            return url
        }
        return nil
    }

    private static func relativeToWorkBuddy(_ url: URL) -> String? {
        let root = SessionPaths.workBuddyRoot.path
        let path = url.path
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count + 1))
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private static func run(_ launchPath: String, _ args: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        process.standardOutput = Pipe()
        let errPipe = Pipe()
        process.standardError = errPipe
        do { try process.run() } catch {
            throw SessionStoreError.commandFailed("无法执行 \(launchPath)：\(error.localizedDescription)")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw SessionStoreError.commandFailed("\(launchPath) 失败：\(err.prefix(200))")
        }
        return process.terminationStatus
    }
}
