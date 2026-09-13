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
    var entries: [SessionArchiveManifest]
}

struct SessionImportResult {
    var inserted: Int
    var skipped: Int
    var messagesRestored: Int
    var backupURL: URL?
    var warnings: [String]
}

/// 行值（可 JSON 序列化）
private enum RowValue: Codable {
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
