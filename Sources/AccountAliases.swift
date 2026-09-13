//  AccountAliases.swift — 账号备注名（用户手动命名）
//  只为「认不出是谁的账号」提供一个可读的名字。
//  数据保存在 SpaceMover 自己的目录 ~/.workbuddy/SpaceMover/aliases.json，
//  绝不写入 WorkBuddy 的数据库，也不改动系统任何其他文件。
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

enum AccountAliases {
    /// uid → 备注名
    static func load() -> [String: String] {
        guard
            let data = try? Data(contentsOf: SessionPaths.aliasFile),
            let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 设置备注名；传 nil 或空串则清除。返回是否保存成功。
    @discardableResult
    static func set(_ name: String?, for userID: String) -> Bool {
        var map = load()
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            map.removeValue(forKey: userID)
        } else {
            map[userID] = trimmed
        }
        return save(map)
    }

    /// 清除备注名，回到自动识别
    @discardableResult
    static func clear(for userID: String) -> Bool {
        set(nil, for: userID)
    }

    private static func save(_ map: [String: String]) -> Bool {
        do {
            let directory = SessionPaths.aliasFile.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(map)
            try data.write(to: SessionPaths.aliasFile, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: SessionPaths.aliasFile.path
            )
            return true
        } catch {
            return false
        }
    }
}
