//  SessionDatabase.swift — 轻量 SQLite3 封装（纯系统库，无第三方依赖）
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation
import SQLite3

enum SQLiteValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    var string: String? {
        if case .text(let s) = self { return s }
        return nil
    }

    var int64: Int64? {
        switch self {
        case .integer(let i): return i
        case .real(let d): return Int64(d)
        default: return nil
        }
    }
}

final class SessionDatabase {
    private var handle: OpaquePointer?
    let url: URL

    init(url: URL, readOnly: Bool) throws {
        self.url = url
        var h: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let rc = sqlite3_open_v2(url.path, &h, flags, nil)
        guard rc == SQLITE_OK, let opened = h else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "错误码 \(rc)"
            if let h { sqlite3_close(h) }
            throw SessionStoreError.commandFailed("无法打开数据库：\(msg)")
        }
        handle = opened
        sqlite3_busy_timeout(opened, 5_000)
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    private var lastErrorMessage: String {
        guard let handle else { return "数据库未打开" }
        return String(cString: sqlite3_errmsg(handle))
    }

    // MARK: 查询

    func query(_ sql: String, bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SessionStoreError.commandFailed("SQL 准备失败：\(lastErrorMessage)")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt)

        var rows: [[String: SQLiteValue]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var row: [String: SQLiteValue] = [:]
                for i in 0..<sqlite3_column_count(stmt) {
                    let name = String(cString: sqlite3_column_name(stmt, i))
                    row[name] = value(stmt, index: i)
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SessionStoreError.commandFailed("SQL 执行失败：\(lastErrorMessage)")
            }
        }
        return rows
    }

    /// 执行写语句，返回受影响行数
    @discardableResult
    func execute(_ sql: String, bindings: [SQLiteValue] = []) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SessionStoreError.commandFailed("SQL 准备失败：\(lastErrorMessage)")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SessionStoreError.commandFailed("SQL 执行失败：\(lastErrorMessage)")
        }
        return Int(sqlite3_changes(handle))
    }

    // MARK: 事务

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    // MARK: WAL / 备份

    func checkpointWAL() throws {
        _ = try query("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// 使用 SQLite 在线备份 API 复制当前库到目标文件（一致性快照）
    func backup(to destination: URL) throws {
        var dest: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(destination.path, &dest, flags, nil) == SQLITE_OK, let dest else {
            throw SessionStoreError.commandFailed("无法创建备份文件。")
        }
        defer { sqlite3_close(dest) }
        guard let backupHandle = sqlite3_backup_init(dest, "main", handle, "main") else {
            throw SessionStoreError.commandFailed("无法启动数据库备份。")
        }
        defer { sqlite3_backup_finish(backupHandle) }
        let rc = sqlite3_backup_step(backupHandle, -1)
        guard rc == SQLITE_DONE || rc == SQLITE_OK else {
            throw SessionStoreError.commandFailed("数据库备份失败（错误码 \(rc)）。")
        }
    }

    // MARK: 内部

    private func bind(_ bindings: [SQLiteValue], to stmt: OpaquePointer) throws {
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null:
                sqlite3_bind_null(stmt, index)
            case .integer(let i):
                sqlite3_bind_int64(stmt, index, i)
            case .real(let d):
                sqlite3_bind_double(stmt, index, d)
            case .text(let s):
                sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                if data.isEmpty {
                    sqlite3_bind_zeroblob(stmt, index, 0)
                } else {
                    _ = data.withUnsafeBytes { raw in
                        sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
                    }
                }
            }
        }
    }

    private func value(_ stmt: OpaquePointer, index: Int32) -> SQLiteValue {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(stmt, index))
        case SQLITE_TEXT:
            if let c = sqlite3_column_text(stmt, index) {
                return .text(String(cString: c))
            }
            return .null
        case SQLITE_BLOB:
            if let base = sqlite3_column_blob(stmt, index) {
                let count = Int(sqlite3_column_bytes(stmt, index))
                return .blob(Data(bytes: base, count: count))
            }
            return .null
        default:
            return .null
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
