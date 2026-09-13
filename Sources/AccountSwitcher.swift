//  AccountSwitcher.swift — 账号登录身份切换（高风险操作，全程备份 + 可回滚）
//
//  背景：WorkBuddy 本地不维护多账号列表 —— 身份文件里的 accounts 数组恒为 1 项（当前账号），
//  每次登录都会把 workbuddy-desktop.info 整份覆盖，旧文件被改名成带时间戳的快照留在 auth 目录。
//  因此「切换账号」在本地唯一的实现路径，就是用目标账号的一份完整身份文件替换当前身份文件。
//
//  安全约定：
//  1. 替换前先把当前身份备份到 ~/.workbuddy/SpaceMover/auth_backups（0600），可随时换回。
//  2. 替换前强校验目标身份文件里的 account.uid 必须等于目标账号，防止张冠李戴。
//  3. 只用复制、不移动原快照，保证每次切换都可逆。
//  4. 调用方必须先让 WorkBuddy 完全退出，否则会被它覆盖回去。
//
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

/// 一份可用于切换的登录身份
struct SwitchIdentity: Sendable, Equatable {
    let userID: String
    let nickname: String
    let fileURL: URL
    /// 来源说明：「历史快照」/「SpaceMover 备份」
    let sourceLabel: String
    let modifiedAt: Date
    let tokenExpiry: Date?
}

enum AccountSwitcher {
    /// auth 目录里 WorkBuddy 自己留下的身份快照（排除 AI 版，产品线不同）
    private static func snapshotFiles() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: SessionPaths.authDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.filter { url in
            let name = url.lastPathComponent
            return url.pathExtension == "info"
                && name.hasPrefix("workbuddy-desktop")
                && !name.contains("-ai")
        }
    }

    /// SpaceMover 自己留下的身份备份
    private static func backupFiles() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: SessionPaths.identityBackupDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.filter { $0.pathExtension == "info" }
    }

    private static func read(_ url: URL) -> (userID: String, nickname: String, expiry: Date?)? {
        guard
            let data = try? Data(contentsOf: url),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = obj["account"] as? [String: Any],
            let uid = account["uid"] as? String, !uid.isEmpty
        else { return nil }
        let nickname = (account["nickname"] as? String) ?? ""
        var expiry: Date?
        if let auth = obj["auth"] as? [String: Any], let ms = auth["expiresAt"] as? Double, ms > 0 {
            expiry = Date(timeIntervalSince1970: ms / 1_000)
        }
        return (uid, nickname, expiry)
    }

    private static func modifyDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }

    /// 本机所有可用身份：uid → 最新的一份（auth 快照优先于我们自己的备份取新）
    static func availableIdentities() -> [String: SwitchIdentity] {
        var result: [String: SwitchIdentity] = [:]

        func consider(_ url: URL, label: String) {
            guard let info = read(url) else { return }
            let candidate = SwitchIdentity(
                userID: info.userID,
                nickname: info.nickname,
                fileURL: url,
                sourceLabel: label,
                modifiedAt: modifyDate(url),
                tokenExpiry: info.expiry
            )
            if let existing = result[info.userID], existing.modifiedAt >= candidate.modifiedAt { return }
            result[info.userID] = candidate
        }

        for url in snapshotFiles() { consider(url, label: "历史快照") }
        for url in backupFiles() { consider(url, label: "SpaceMover 备份") }
        return result
    }

    // MARK: 切换

    /// 把当前登录身份替换为目标身份。返回本次的备份路径（用于换回 / 回滚）。
    /// 调用前必须确保 WorkBuddy 已完全退出。
    @discardableResult
    static func switchIdentity(to identity: SwitchIdentity) throws -> URL {
        let fm = FileManager.default

        // 1. 读出并校验目标身份
        guard
            let targetData = try? Data(contentsOf: identity.fileURL),
            let targetObj = try? JSONSerialization.jsonObject(with: targetData) as? [String: Any],
            let targetAccount = targetObj["account"] as? [String: Any],
            let targetUID = targetAccount["uid"] as? String,
            targetUID == identity.userID
        else {
            throw SessionStoreError.commandFailed("目标账号的身份文件无效或与所选账号不匹配，已中止切换。")
        }
        guard
            let targetAuth = targetObj["auth"] as? [String: Any],
            let token = targetAuth["accessToken"] as? String, !token.isEmpty
        else {
            throw SessionStoreError.commandFailed("目标账号的身份文件里没有登录凭据，已中止切换。")
        }

        // 2. 备份当前身份（若当前身份存在）
        var backupURL: URL?
        if fm.fileExists(atPath: SessionPaths.authFile.path) {
            backupURL = try backupCurrentIdentity()
        }

        // 3. 原子替换
        let directory = SessionPaths.authDirectory
        let tempURL = directory.appendingPathComponent(".spacemover-identity-\(UUID().uuidString).info")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try targetData.write(to: tempURL, options: [.atomic])
            if fm.fileExists(atPath: SessionPaths.authFile.path) {
                _ = try fm.replaceItemAt(SessionPaths.authFile, withItemAt: tempURL, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: tempURL, to: SessionPaths.authFile)
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: SessionPaths.authFile.path)
        } catch {
            try? fm.removeItem(at: tempURL)
            // 替换失败：若已备份则立刻恢复，保持原始登录态
            if let backupURL { try? performRestore(from: backupURL) }
            throw SessionStoreError.commandFailed("替换登录身份失败：\(error.localizedDescription)")
        }

        // 4. 复核
        guard let check = read(SessionPaths.authFile), check.userID == identity.userID else {
            if let backupURL { try? performRestore(from: backupURL) }
            throw SessionStoreError.commandFailed("切换后复核失败：登录身份不是目标账号，已自动恢复原身份。")
        }

        pruneIdentityBackups(keepingNewest: 10)
        return backupURL ?? SessionPaths.authFile
    }

    /// 用指定的备份文件恢复登录身份（回滚用）
    static func restoreIdentity(from backupURL: URL) throws {
        try performRestore(from: backupURL)
    }

    // MARK: 内部

    private static func backupCurrentIdentity() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: SessionPaths.identityBackupDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: SessionPaths.identityBackupDirectory.path)

        let uid = read(SessionPaths.authFile)?.userID ?? "unknown"
        let stamp = Int64(Date().timeIntervalSince1970 * 1_000)
        let url = SessionPaths.identityBackupDirectory
            .appendingPathComponent("identity-\(uid)-\(stamp).info")
        do {
            try fm.copyItem(at: SessionPaths.authFile, to: url)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            throw SessionStoreError.commandFailed("无法备份当前登录身份：\(error.localizedDescription)")
        }
    }

    private static func performRestore(from backupURL: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupURL.path) else {
            throw SessionStoreError.commandFailed("找不到身份备份：\(backupURL.path)")
        }
        let tempURL = SessionPaths.authDirectory
            .appendingPathComponent(".spacemover-restore-\(UUID().uuidString).info")
        try fm.copyItem(at: backupURL, to: tempURL)
        defer { try? fm.removeItem(at: tempURL) }
        if fm.fileExists(atPath: SessionPaths.authFile.path) {
            _ = try fm.replaceItemAt(SessionPaths.authFile, withItemAt: tempURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: tempURL, to: SessionPaths.authFile)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: SessionPaths.authFile.path)
    }

    private static func pruneIdentityBackups(keepingNewest limit: Int) {
        let fm = FileManager.default
        let files = backupFiles().sorted { modifyDate($0) > modifyDate($1) }
        guard files.count > limit else { return }
        for url in files.dropFirst(limit) { try? fm.removeItem(at: url) }
    }
}
