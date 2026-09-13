//  SessionModels.swift — 会话续聊：数据模型与公共工具
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

/// 一条 WorkBuddy 会话（来自 workbuddy.db 的 sessions 表）
struct SessionRecord: Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var userID: String
    var workingDirectory: String
    var status: String
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var model: String?
    var projectID: String?

    var isDeleted: Bool { deletedAt != nil }

    /// 工作目录的末段名（用于列表副标题，如 "workbuddy 项目"）
    var directoryName: String {
        var p = workingDirectory
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        let name = (p as NSString).lastPathComponent
        return name.isEmpty ? p : name
    }
}

/// 一个账号（按 sessions.user_id 聚合）
struct AccountInfo: Identifiable, Hashable, Sendable {
    let id: String          // user_id
    var nickname: String    // 优先级：备注名 > 身份快照昵称 > uid 前缀
    var sessionCount: Int
    var lastActivity: Date
    /// 昵称是用户手动命名的备注名
    var hasAlias: Bool = false
    /// 昵称来自真实来源（备注名 / 身份快照），而非 uid 前缀兜底
    var nameKnown: Bool = true
    /// 本机是否有该账号的登录身份，能否切换过去
    var canSwitch: Bool = false
    /// 身份来源说明（如「历史快照」「SpaceMover 备份」）
    var switchSource: String?
    /// 该身份的 accessToken 到期日（用于提示）
    var tokenExpiry: Date?
}

enum SessionStoreError: LocalizedError {
    case databaseUnavailable
    case sessionNotFound
    case sessionRestoreConflict
    case workBuddyNotInstalled
    case invalidArchive(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .databaseUnavailable:
            return "找不到 WorkBuddy 会话数据库（~/.workbuddy/workbuddy.db）。"
        case .sessionNotFound:
            return "找不到该会话。"
        case .sessionRestoreConflict:
            return "会话状态已变化，请刷新后重试。"
        case .workBuddyNotInstalled:
            return "未检测到 WorkBuddy 应用。"
        case .invalidArchive(let why):
            return "存档无效：\(why)"
        case .commandFailed(let why):
            return why
        }
    }
}

/// 展示格式化工具
enum DisplayFormat {
    /// 相对时间：5 秒前 / 23 分钟前 / 8 小时前 / 1 周前
    static func relativeDate(_ date: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(date)
        if s < 5 { return "刚刚" }
        if s < 60 { return "\(Int(s)) 秒前" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        let days = Int(s / 86400)
        if days < 7 { return "\(days) 天前" }
        if days < 30 { return "\(days / 7) 周前" }
        if days < 365 { return "\(days / 30) 个月前" }
        return "\(days / 365) 年前"
    }

    /// Token 数字：1.49M / 2.4K / 968
    static func tokens(_ n: Int) -> String {
        let d = Double(n)
        if abs(d) >= 1_000_000 { return String(format: "%.2fM", d / 1_000_000) }
        if abs(d) >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(n)"
    }

    static func absoluteDateTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f.string(from: date)
    }
}

/// 关键路径（与参考项目一致）
enum SessionPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let workBuddyRoot = home.appendingPathComponent(".workbuddy", isDirectory: true)
    static let database = workBuddyRoot.appendingPathComponent("workbuddy.db")
    static let projects = workBuddyRoot.appendingPathComponent("projects", isDirectory: true)
    static let migrationBackups = workBuddyRoot.appendingPathComponent("migrate_backups", isDirectory: true)

    /// 登录身份文件所在目录（除当前身份外，还留有历次登录的历史快照）
    static let authDirectory = home
        .appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/Public/auth", isDirectory: true)

    /// 当前登录账号身份文件
    static let authFile = authDirectory.appendingPathComponent("workbuddy-desktop.info")

    /// SpaceMover 自己的存档目录（跨电脑导出/导入中转）
    static let archiveRoot = workBuddyRoot.appendingPathComponent("SpaceMover/archives", isDirectory: true)

    /// 账号备注名（用户手动命名，只存 SpaceMover 自己的目录，不写入 WorkBuddy 数据）
    static let aliasFile = workBuddyRoot.appendingPathComponent("SpaceMover/aliases.json")

    /// 切换账号前的登录身份备份（用于换回 / 失败回滚）
    static let identityBackupDirectory = workBuddyRoot
        .appendingPathComponent("SpaceMover/auth_backups", isDirectory: true)
}
