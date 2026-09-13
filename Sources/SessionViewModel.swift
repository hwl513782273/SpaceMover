//  SessionViewModel.swift — 会话续聊状态与动作
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit
import Foundation
import Combine

@MainActor
final class SessionViewModel: ObservableObject {
    @Published var allSessions: [SessionRecord] = []
    @Published var accounts: [AccountInfo] = []
    @Published var currentUserID: String?
    @Published var search = ""
    @Published var selectedAccount = ""
    @Published var includeTrash = false
    @Published var selection: String?
    @Published var busy = false
    @Published var busyText: String?
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published var loadError: String?

    /// 非阻塞提示条：只用于「轻量、可自愈、没动过数据」的提示，几秒后自己消失。
    /// 涉及数据安全的失败一律走 errorMessage 弹窗，避免被默默略过。
    struct Banner: Equatable {
        enum Kind: Equatable { case info, warning }
        let kind: Kind
        let text: String
    }

    @Published var banner: Banner?
    private var bannerDismissTask: Task<Void, Never>?

    /// 顶部提示条，自动消失
    func flash(_ text: String, kind: Banner.Kind = .info, seconds: Double = 6) {
        let banner = Banner(kind: kind, text: text)
        self.banner = banner
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.banner == banner { self.banner = nil }
        }
    }

    func dismissBanner() {
        bannerDismissTask?.cancel()
        banner = nil
    }

    private let store = SessionStore()
    let controller = WorkBuddyController()

    // MARK: 派生

    var filteredSessions: [SessionRecord] {
        allSessions.filter { session in
            let matchesTrash = includeTrash || !session.isDeleted
            let matchesAccount = selectedAccount.isEmpty || session.userID == selectedAccount
            let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesSearch = needle.isEmpty
                || session.title.localizedCaseInsensitiveContains(needle)
                || session.workingDirectory.localizedCaseInsensitiveContains(needle)
            return matchesTrash && matchesAccount && matchesSearch
        }
    }

    var selectedSession: SessionRecord? {
        guard let selection else { return nil }
        return allSessions.first { $0.id == selection }
    }

    var resumableCount: Int {
        allSessions.filter { $0.userID == currentUserID && !$0.isDeleted }.count
    }

    func nickname(for userID: String) -> String {
        accounts.first { $0.id == userID }?.nickname ?? String(userID.prefix(12))
    }

    // MARK: 账号备注名

    /// 给认不出的账号起一个可读名字；传空串则清除备注名、回到自动识别
    func renameAccount(_ userID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AccountAliases.set(trimmed.isEmpty ? nil : trimmed, for: userID) else {
            flash("无法保存备注名，请检查 ~/.workbuddy/SpaceMover 目录是否可写。", kind: .warning)
            return
        }
        reload()
        flash(trimmed.isEmpty
            ? "已清除备注名，恢复自动识别。"
            : "已把该账号命名为「\(trimmed)」。"
        )
    }

    func clearAlias(_ userID: String) {
        renameAccount(userID, to: "")
    }

    // MARK: 切换账号

    /// 当前账号下、可随切换一起带走的对话（默认不含回收站）
    var sessionsOfCurrentAccount: [SessionRecord] {
        guard let currentUserID else { return [] }
        return allSessions
            .filter { $0.userID == currentUserID && !$0.isDeleted }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 本机是否有该账号的登录身份（能否切换过去）
    func canSwitch(to userID: String) -> Bool {
        accounts.first { $0.id == userID }?.canSwitch ?? false
    }

    /// 切换登录账号；migrating 里的对话会一并从当前账号改判给目标账号。
    /// 任一环节失败会双向回滚（登录身份 + 会话数据库）。
    func switchAccount(to target: AccountInfo, migrating ids: [String]) async {
        guard let source = currentUserID else {
            errorMessage = "读不到当前登录账号，无法切换。"
            return
        }
        guard target.id != source else { return }
        guard controller.isInstalled else {
            errorMessage = "未检测到 WorkBuddy 应用。"
            return
        }
        busy = true
        busyText = nil
        statusMessage = nil
        errorMessage = nil
        defer { busy = false; busyText = nil }

        var dbBackup: URL?
        var dbMigrated = false
        var authBackup: URL?
        var authSwitched = false

        do {
            busyText = "正在停止 WorkBuddy…"
            try await controller.stop()

            if !ids.isEmpty {
                busyText = "正在迁移 \(ids.count) 个对话…"
                let result = try store.reassignSessions(
                    sessionIDs: ids, from: source, to: target.id
                )
                dbBackup = result.backupURL
                dbMigrated = result.moved > 0
            }

            busyText = "正在切换登录身份…"
            guard let identity = AccountSwitcher.availableIdentities()[target.id] else {
                throw SessionStoreError.commandFailed(
                    "本机没有「\(target.nickname)」的登录身份，无法切换。"
                )
            }
            authBackup = try AccountSwitcher.switchIdentity(to: identity)
            authSwitched = true

            busyText = "正在重新打开 WorkBuddy…"
            try await controller.launch()

            reload()
            var parts = ["已切换到「\(target.nickname)」"]
            if dbMigrated { parts.append("并带走了 \(ids.count) 个对话") }
            statusMessage = parts.joined()
        } catch {
            var notes = [error.localizedDescription]

            if authSwitched, let authBackup {
                do {
                    try AccountSwitcher.restoreIdentity(from: authBackup)
                    notes.append("登录身份已恢复为原账号。")
                } catch {
                    notes.append("登录身份恢复失败，备份在：\(authBackup.path)")
                }
            }
            if dbMigrated, let dbBackup {
                do {
                    try store.restoreFromBackup(dbBackup)
                    notes.append("对话归属已回滚。")
                } catch {
                    notes.append("对话归属回滚失败，安全备份在：\(dbBackup.path)")
                }
            }
            errorMessage = notes.joined(separator: "\n")
            reload()
        }
    }

    func needsMigration(_ session: SessionRecord) -> Bool {
        guard let currentUserID else { return false }
        return session.userID != currentUserID
    }

    func canResume(_ session: SessionRecord) -> Bool {
        !busy && controller.isInstalled && currentUserID != nil
    }

    func resumeActionTitle(_ session: SessionRecord) -> String {
        if session.isDeleted { return "恢复并继续对话" }
        return needsMigration(session) ? "迁移并继续对话" : "继续对话"
    }

    func terminalActionTitle(_ session: SessionRecord) -> String {
        if session.isDeleted { return "恢复并在终端继续" }
        return needsMigration(session) ? "迁移并在终端继续" : "在终端继续"
    }

    // MARK: 载入

    func reload() {
        guard store.databaseExists else {
            loadError = "找不到 WorkBuddy 会话数据库（~/.workbuddy/workbuddy.db）。"
            allSessions = []
            return
        }
        do {
            allSessions = try store.loadSessions(includeDeleted: true)
            accounts = try store.allAccounts()
            currentUserID = WorkBuddyAccount.currentUserID()
            loadError = nil
            if selection == nil || !allSessions.contains(where: { $0.id == selection }) {
                selection = filteredSessions.first?.id
            }
        } catch {
            loadError = error.localizedDescription
            allSessions = []
        }
    }

    // MARK: 续聊（含安全迁移）

    /// 返回是否需要二次确认（跨账号迁移）
    func resumeRequiresConfirmation(_ session: SessionRecord) -> Bool {
        needsMigration(session) || session.isDeleted
    }

    func resumeConfirmationMessage(_ session: SessionRecord) -> String {
        let target = currentUserID.map { nickname(for: $0) } ?? "当前账号"
        if session.isDeleted {
            return "将把该对话从回收站恢复，并迁移到当前账号「\(target)」后继续。\n\n迁移前会自动备份会话数据库，失败会自动回滚。"
        }
        return "该对话属于账号「\(nickname(for: session.userID))」，继续后会把**该对话**迁移到当前账号「\(target)」，不会切换 WorkBuddy 登录账号。\n\n迁移前会自动备份会话数据库，失败会自动回滚。"
    }

    func resume(_ session: SessionRecord) async {
        guard let target = currentUserID else {
            errorMessage = "请先在 WorkBuddy 登录要继续使用的账号。"
            return
        }
        guard controller.isInstalled else {
            errorMessage = "未检测到 WorkBuddy 应用。"
            return
        }
        busy = true
        statusMessage = nil
        errorMessage = nil
        defer { busy = false; busyText = nil }

        let migrating = needsMigration(session) || session.isDeleted
        do {
            if migrating {
                busyText = "正在停止 WorkBuddy…"
                try await controller.stop()

                busyText = needsMigration(session) ? "正在迁移会话（含自动备份）…" : "正在恢复会话…"
                let mutation = try store.prepareSessionForResume(
                    sessionID: session.id,
                    expectedSourceUserID: session.userID,
                    targetUserID: target,
                    restoreFromTrash: session.isDeleted
                )
                if let backup = mutation.backupURL {
                    statusMessage = "已备份会话数据库：\(backup.lastPathComponent)"
                }
            }
            busyText = "正在打开对话…"
            try await controller.launch()
            try controller.openSession(session.id)
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openInTerminal(_ session: SessionRecord) {
        do {
            try controller.openSessionInTerminal(session)
        } catch {
            // 轻量失败：没有动过任何数据，用提示条即可
            flash(error.localizedDescription, kind: .warning)
        }
    }

    // MARK: 跨电脑导出 / 导入

    func exportSession(_ session: SessionRecord) {
        let panel = NSSavePanel()
        panel.title = "导出会话存档"
        panel.message = "导出的 .wbsession 可在另一台电脑用「导入存档」还原。"
        panel.nameFieldStringValue = "\(SessionArchive.safeFileName(session.title)).wbsession"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SessionArchive.export(sessionIDs: [session.id], to: url, store: store)
            statusMessage = "已导出存档：\(url.lastPathComponent)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 导出当前筛选结果（上限 200 条，避免一次过大）
    var canExportFiltered: Bool { !filteredSessions.isEmpty && !busy }

    func exportFiltered() {
        let ids = Array(filteredSessions.prefix(200).map { $0.id })
        guard !ids.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "批量导出会话存档"
        panel.message = "将导出当前筛选的 \(ids.count) 个对话。"
        panel.nameFieldStringValue = "SpaceMover-会话存档-\(ids.count)条.wbsession"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SessionArchive.export(sessionIDs: ids, to: url, store: store)
            statusMessage = "已导出 \(ids.count) 个对话：\(url.lastPathComponent)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func chooseAndImportArchive() {
        guard currentUserID != nil else {
            errorMessage = "请先在 WorkBuddy 登录要继续使用的账号。"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "选择会话存档"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { await importArchives(urls) }
    }

    private func importArchives(_ urls: [URL]) async {
        guard let target = currentUserID else { return }
        busy = true
        errorMessage = nil
        defer { busy = false; busyText = nil }
        var totalInserted = 0
        var totalMessages = 0
        var allWarnings: [String] = []
        var lastBackup: URL?
        do {
            busyText = "正在停止 WorkBuddy…"
            try await controller.stop()
            for url in urls {
                busyText = "正在导入 \(url.lastPathComponent)…"
                let result = try SessionArchive.importArchive(url, targetUserID: target, store: store)
                totalInserted += result.inserted
                totalMessages += result.messagesRestored
                allWarnings.append(contentsOf: result.warnings)
                lastBackup = result.backupURL ?? lastBackup
            }
            var message = "导入完成：新增 \(totalInserted) 条会话，还原 \(totalMessages) 个正文"
            if let backup = lastBackup { message += "；已备份 \(backup.lastPathComponent)" }
            if !allWarnings.isEmpty {
                message += "；提示 \(allWarnings.count) 条：\(allWarnings.prefix(2).joined(separator: " "))"
            }
            statusMessage = message
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
