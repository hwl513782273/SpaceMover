//  WorkBuddyAccount.swift — 读取 WorkBuddy 账号身份（只读）
//  除当前登录账号外，还会扫描 auth 目录里历次登录留下的历史身份快照，
//  为「其他账号」补齐真实昵称（这些快照里同样记录了 uid + nickname）。
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

enum WorkBuddyAccount {
    private static func accountDictionary(at url: URL) -> [String: Any]? {
        guard
            let data = try? Data(contentsOf: url),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = obj["account"] as? [String: Any]
        else { return nil }
        return account
    }

    private static func authDictionary() -> [String: Any]? {
        accountDictionary(at: SessionPaths.authFile)
    }

    /// 当前登录账号的 user_id（= sessions.user_id）
    static func currentUserID() -> String? {
        guard let uid = authDictionary()?["uid"] as? String, !uid.isEmpty else { return nil }
        return uid
    }

    /// 当前登录账号的昵称（通常是手机号）
    static func currentNickname() -> String? {
        guard let nickname = authDictionary()?["nickname"] as? String, !nickname.isEmpty else { return nil }
        return nickname
    }

    // MARK: 历史身份快照

    /// 扫描 auth 目录下全部身份文件，汇总 uid → 昵称映射。
    /// 按文件修改时间升序读取（越新的快照越权威），最后再用当前登录账号的昵称兜底覆盖。
    static func nicknameMap() -> [String: String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: SessionPaths.authDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        let ordered = items.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return l < r
        }

        var map: [String: String] = [:]
        for url in ordered where url.pathExtension == "info" {
            guard
                let account = accountDictionary(at: url),
                let uid = account["uid"] as? String, !uid.isEmpty
            else { continue }
            let name = (account["nickname"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { map[uid] = name }
        }

        if let uid = currentUserID(), let nickname = currentNickname() {
            map[uid] = nickname
        }
        return map
    }

    /// 展示用昵称：备注名 > 身份快照昵称 > uid 前缀（无法识别时）
    static func displayName(
        for userID: String,
        snapshot: [String: String],
        alias: [String: String]
    ) -> String {
        if let alias = alias[userID], !alias.isEmpty { return alias }
        if let known = snapshot[userID], !known.isEmpty { return known }
        return String(userID.prefix(12))
    }

    /// 该 uid 是否已有真实昵称（备注名或快照）
    static func hasKnownName(for userID: String, snapshot: [String: String]) -> Bool {
        if let known = snapshot[userID], !known.isEmpty { return true }
        return false
    }
}
