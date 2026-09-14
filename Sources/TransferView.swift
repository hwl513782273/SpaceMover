//  TransferView.swift — 「会话转移」页：Mac ↔ Windows 双向互传（.wbsession）
//  导出：整账号（默认）或勾选会话；导入：预检 → cwd 映射（自动猜+手动改）→ 冲突裁决 → 执行。
//  方案 2026-09-14 拍板：user_id 改写为目标机当前账号；冲突不静默，由用户逐条决定。
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit
import SwiftUI

// MARK: - ViewModel

@MainActor
final class TransferViewModel: ObservableObject {
    struct SelectableSession: Identifiable {
        let id: String
        let title: String
        let updatedAt: Date
        var selected: Bool
    }

    // 导出侧
    @Published var accounts: [AccountInfo] = []
    @Published var selectedAccountID = ""
    /// 默认勾选会话模式（2026-09-14 用户拍板：两端一致）
    @Published var scopeIsWholeAccount = false
    @Published var sessions: [SelectableSession] = []
    @Published var exportBusy = false

    // 导入侧
    @Published var preview: TransferPreview?
    @Published var mapping: TransferMapping = [:]
    @Published var choices: TransferChoices = [:]
    @Published var importBusy = false
    @Published var importResult: SessionArchive.TransferExecuteResult?

    @Published var note: String?
    @Published var problem: String?

    private let store = SessionStore()

    // MARK: 账号与会话

    func reload() {
        accounts = (try? store.allAccounts()) ?? []
        if selectedAccountID.isEmpty || !accounts.contains(where: { $0.id == selectedAccountID }) {
            selectedAccountID = WorkBuddyAccount.currentUserID() ?? accounts.first?.id ?? ""
        }
        loadSessions()
    }

    func loadSessions() {
        guard !selectedAccountID.isEmpty else { sessions = []; return }
        let rows = (try? store.loadSessions(accountID: selectedAccountID)) ?? []
        sessions = rows.map { SelectableSession(id: $0.id, title: $0.title, updatedAt: $0.updatedAt, selected: true) }
    }

    var exportSessionIDs: [String] {
        scopeIsWholeAccount ? sessions.map(\.id) : sessions.filter(\.selected).map(\.id)
    }

    /// 自检钩子 SM_TRANSFER_ROUNDTRIP=<dir>：导出当前账号全部会话 → 立即预检回环（只读，不写库）
    func debugRoundtrip(to dir: URL) {
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("roundtrip-test.wbsession")
            do {
                let ids = self.exportSessionIDs
                _ = try SessionArchive.export(sessionIDs: ids, to: url)
                let p = try SessionArchive.preview(archiveURL: url)
                let newCount = p.items.filter { $0.kind == .new }.count
                let guessed = TransferViewModel.autoGuessMapping(p.sourceCwds).count
                print("[TRANSFER-ROUNDTRIP] exported=\(ids.count) previewed=\(p.items.count) new=\(newCount) conflict=\(p.items.count - newCount) cwds=\(p.sourceCwds.count) autoGuessed=\(guessed)")
                SessionArchive.cleanupStaging(p)
            } catch {
                print("[TRANSFER-ROUNDTRIP] FAILED: \(error)")
            }
        }
    }

    // MARK: 导出

    func export() {
        let ids = exportSessionIDs
        guard !ids.isEmpty else { problem = "没有选中任何会话。"; return }
        let panel = NSSavePanel()
        let stamp = Self.fileStamp(Date())
        let name = accounts.first { $0.id == selectedAccountID }?.nickname ?? "账号"
        panel.nameFieldStringValue = "\(SessionArchive.safeFileName(name))-\(stamp).wbsession"
        panel.allowedContentTypes = [.data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportBusy = true
        problem = nil
        note = nil
        DispatchQueue.global().async { [weak self] in
            do {
                let final = try SessionArchive.export(sessionIDs: ids, to: url)
                DispatchQueue.main.async {
                    self?.exportBusy = false
                    self?.note = "已导出 \(ids.count) 条会话 → \(final.path)"
                }
            } catch {
                DispatchQueue.main.async {
                    self?.exportBusy = false
                    self?.problem = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: 导入：预检

    func loadPreview(from url: URL) {
        problem = nil
        note = nil
        importResult = nil
        do {
            let p = try SessionArchive.preview(archiveURL: url, store: store)
            preview = p
            mapping = Self.autoGuessMapping(p.sourceCwds)
            var c: TransferChoices = [:]
            for item in p.items {
                c[item.id] = item.kind == .new ? true : item.suggestUseIncoming
            }
            choices = c
            let newCount = p.items.filter { $0.kind == .new }.count
            note = "已解析包：\(p.items.count) 条会话（新增 \(newCount) · 冲突 \(p.items.count - newCount)）"
        } catch {
            preview = nil
            problem = "解析失败：\(error.localizedDescription)"
        }
    }

    func cancelPreview() {
        if let p = preview { SessionArchive.cleanupStaging(p) }
        preview = nil
        mapping = [:]
        choices = [:]
    }

    /// 自动猜映射：取源 cwd 最后一段项目名（空格换 -），在目标机 projects 目录里找同后缀的 slug
    static func autoGuessMapping(_ sourceCwds: [String]) -> TransferMapping {
        let fm = FileManager.default
        let localSlugs = (try? fm.contentsOfDirectory(atPath: SessionPaths.projects.path)) ?? []
        var map: TransferMapping = [:]
        for cwd in sourceCwds {
            let segment = cwd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
            let key = segment.replacingOccurrences(of: " ", with: "-").lowercased()
            guard !key.isEmpty else { continue }
            if let hit = localSlugs.first(where: { $0.lowercased().hasSuffix(key) }) {
                map[cwd] = hit
            }
        }
        return map
    }

    /// 某 cwd 在当前映射下算出的 slug（UI 展示用）
    func mappedSlug(for cwd: String) -> String {
        SessionArchive.slugName(from: SessionArchive.mappedCwd(cwd, mapping: mapping))
    }

    func slugExists(_ slug: String) -> Bool {
        FileManager.default.fileExists(atPath: SessionPaths.projects.appendingPathComponent(slug).path)
    }

    var unmappedCwdCount: Int {
        guard let preview else { return 0 }
        return preview.sourceCwds.filter { (mapping[$0] ?? "").isEmpty }.count
    }

    // MARK: 导入：执行

    static func workBuddyRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.localizedName == "WorkBuddy"
                || (app.bundleIdentifier?.lowercased().contains("workbuddy") ?? false)
        }
    }

    func runImport() {
        guard let preview, let target = WorkBuddyAccount.currentUserID(), !target.isEmpty else {
            problem = "读不到当前登录的 WorkBuddy 账号，无法确定 user_id。"
            return
        }
        if Self.workBuddyRunning() {
            problem = "检测到 WorkBuddy 正在运行 —— 请先退出 WorkBuddy 再执行导入（避免数据库写入冲突）。"
            return
        }
        importBusy = true
        problem = nil
        let mapping = self.mapping
        let choices = self.choices
        DispatchQueue.global().async { [weak self] in
            do {
                let result = try SessionArchive.executeImport(
                    preview: preview, mapping: mapping,
                    choices: choices, targetUserID: target
                )
                DispatchQueue.main.async {
                    self?.importBusy = false
                    self?.importResult = result
                    self?.note = "导入完成：新增 \(result.insertedRows) · 覆盖 \(result.replacedRows) · 保留本机 \(result.keptLocalRows)"
                }
            } catch {
                DispatchQueue.main.async {
                    self?.importBusy = false
                    self?.problem = "导入失败：\(error.localizedDescription)（数据库备份见迁移备份目录，可回滚）"
                }
            }
        }
    }

    private static func fileStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: date)
    }
}

// MARK: - View

struct TransferView: View {
    @StateObject private var model = TransferViewModel()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    if let problem = model.problem { problemCard(problem) }
                    if let note = model.note { noteCard(note) }
                    exportCard
                    importCard
                    if let result = model.importResult { resultCard(result) }
                    footnote
                }
                .padding(24)
            }
        }
        .onAppear {
            model.reload()
            if let dir = ProcessInfo.processInfo.environment["SM_TRANSFER_ROUNDTRIP"] {
                model.debugRoundtrip(to: URL(fileURLWithPath: dir))
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("会话转移").font(.system(size: 26, weight: .bold))
                Text("Mac ↔ Windows 互传对话 · .wbsession 包 · 冲突由你裁决")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 28)
        .frame(height: 82)
    }

    // MARK: 导出卡

    private var exportCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("导出到另一台电脑").font(.system(size: 13, weight: .semibold))
                Spacer()
                if model.exportBusy { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 10) {
                Text("账号").font(.system(size: 11)).foregroundColor(.secondary)
                Picker("", selection: $model.selectedAccountID) {
                    ForEach(model.accounts) { account in
                        Text(account.nickname).tag(account.id)
                    }
                }
                .pickerStyle(.menu).frame(width: 200)
                .onChange(of: model.selectedAccountID) { _ in model.loadSessions() }

                Picker("", selection: $model.scopeIsWholeAccount) {
                    Text("整个账号").tag(true)
                    Text("勾选会话").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 180)
                .onChange(of: model.scopeIsWholeAccount) { _ in model.loadSessions() }

                Spacer()
                Button(model.exportBusy ? "导出中…" : "导出 .wbsession…") { model.export() }
                    .disabled(model.exportBusy || model.exportSessionIDs.isEmpty)
            }
            if !model.scopeIsWholeAccount {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.sessions) { session in
                            Toggle(isOn: binding(for: session)) {
                                HStack {
                                    Text(session.title).font(.system(size: 11)).lineLimit(1)
                                    Spacer()
                                    Text(UsageFormat.shortDateTime(session.updatedAt))
                                        .font(.system(size: 10)).foregroundColor(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(height: 220)
            }
            Text("将导出 \(model.exportSessionIDs.count) 条会话（不含回收站里的对话）。")
                .font(.system(size: 10)).foregroundColor(.secondary)
        }
        .card()
    }

    private func binding(for session: TransferViewModel.SelectableSession) -> Binding<Bool> {
        guard let index = model.sessions.firstIndex(where: { $0.id == session.id }) else {
            return .constant(true)
        }
        return Binding(
            get: { model.sessions[index].selected },
            set: { model.sessions[index].selected = $0 }
        )
    }

    // MARK: 导入卡

    @ViewBuilder
    private var importCard: some View {
        if let preview = model.preview {
            importedDetail(preview)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("从另一台电脑导入").font(.system(size: 13, weight: .semibold))
                Text("选择对方导出的 .wbsession 包。导入前会先出预检报告：新增多少、冲突多少，全部由你决定后再写库。")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                Button("选择 .wbsession 包…") { pickAndPreview() }
            }
            .card()
        }
    }

    private func importedDetail(_ preview: TransferPreview) -> some View {
        let newCount = preview.items.filter { $0.kind == .new }.count
        let conflictCount = preview.items.count - newCount
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("导入预检").font(.system(size: 13, weight: .semibold))
                chip("来源：\(preview.index.platform ?? "未知平台")", color: .blue)
                Text("导出于 \(UsageFormat.shortDateTime(preview.index.exportedAt))")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Button("放弃") { model.cancelPreview() }
                    .buttonStyle(.borderless).font(.system(size: 11))
            }
            HStack(spacing: 14) {
                chip("新增 \(newCount)", color: .green)
                chip("冲突 \(conflictCount)", color: conflictCount > 0 ? .orange : .gray)
                if model.unmappedCwdCount > 0 {
                    chip("未映射项目 \(model.unmappedCwdCount)", color: .orange)
                }
                Spacer()
                if TransferViewModel.workBuddyRunning() {
                    chip("WorkBuddy 运行中 · 退出后才能执行", color: .orange)
                }
            }

            if !preview.sourceCwds.isEmpty {
                Text("项目路径映射（源 cwd → 本机位置；命中后对话正文才会落到正确的目录）")
                    .font(.system(size: 11, weight: .medium))
                VStack(spacing: 6) {
                    ForEach(preview.sourceCwds, id: \.self) { cwd in
                        mappingRow(cwd)
                    }
                }
            }

            Text("会话清单（冲突默认建议 = 谁新用谁，可逐条改）")
                .font(.system(size: 11, weight: .medium))
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(preview.items) { item in
                        itemRow(item)
                        if item.id != preview.items.last?.id { Divider().opacity(0.35) }
                    }
                }
            }
            .frame(height: 260)

            HStack {
                Spacer()
                Button(model.importBusy ? "导入中…" : "执行导入") { model.runImport() }
                    .disabled(model.importBusy || TransferViewModel.workBuddyRunning())
            }
        }
        .card()
    }

    private func mappingRow(_ cwd: String) -> some View {
        HStack(spacing: 8) {
            Text(cwd)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary).lineLimit(1)
                .frame(minWidth: 180, maxWidth: 260, alignment: .leading)
                .help(cwd)
            Image(systemName: "arrow.right").font(.system(size: 9)).foregroundColor(.secondary)
            TextField("目标 slug / cwd（留空 = 原样落点并标黄）", text: mappingBinding(for: cwd))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
            if (model.mapping[cwd] ?? "").isEmpty {
                chip("未映射", color: .orange)
            } else if model.slugExists(model.mappedSlug(for: cwd)) {
                chip("本机已有此目录", color: .green)
            } else {
                chip("将新建目录", color: .gray)
            }
        }
    }

    private func mappingBinding(for cwd: String) -> Binding<String> {
        Binding(
            get: { model.mapping[cwd] ?? "" },
            set: { model.mapping[cwd] = $0 }
        )
    }

    private func itemRow(_ item: TransferPreviewItem) -> some View {
        let useIncoming = Binding<Bool>(
            get: { model.choices[item.id] ?? true },
            set: { model.choices[item.id] = $0 }
        )
        return HStack(spacing: 10) {
            Toggle(isOn: useIncoming) {
                HStack(spacing: 8) {
                    Text(item.entry.title).font(.system(size: 11)).lineLimit(1)
                    if item.kind == .conflict {
                        chip("冲突", color: .orange)
                    } else {
                        chip("新增", color: .green)
                    }
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            if item.kind == .conflict {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("本机：\(UsageFormat.shortDateTime(item.localUpdatedAt ?? .distantPast))")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                    Text("包内：\(UsageFormat.shortDateTime(item.incomingUpdatedAt ?? .distantPast))")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
                Text(useIncoming.wrappedValue ? "将覆盖本机" : "保留本机")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(useIncoming.wrappedValue ? .orange : .secondary)
                    .frame(width: 76, alignment: .trailing)
            } else {
                Text(UsageFormat.shortDateTime(item.incomingUpdatedAt ?? .distantPast))
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: 结果卡

    private func resultCard(_ result: SessionArchive.TransferExecuteResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("导入结果").font(.system(size: 13, weight: .semibold))
            Text("新增 \(result.insertedRows) · 覆盖 \(result.replacedRows) · 保留本机 \(result.keptLocalRows) · 你跳过 \(result.skippedByUser)")
                .font(.system(size: 11)).monospacedDigit()
            Text("正文：复制 \(result.messagesCopied) · 保留本机 \(result.messagesKeptLocal) · 覆盖前自动备份 \(result.messagesBackedUp)（.bak 后缀）")
                .font(.system(size: 11)).monospacedDigit()
            if result.unmappedCount > 0 {
                Text("⚠️ 有 \(result.unmappedCount) 条会话未命中映射，正文按原 cwd 落点 —— 如需归位，补好映射重新导一次即可。")
                    .font(.system(size: 11)).foregroundColor(.orange)
            }
            if let backup = result.backupURL {
                Text("数据库备份：\(backup.path)").font(.system(size: 10)).foregroundColor(.secondary)
            }
            ForEach(result.warnings, id: \.self) { warning in
                Text("· \(warning)").font(.system(size: 10)).foregroundColor(.orange)
            }
        }
        .card()
    }

    // MARK: 选择包

    private func pickAndPreview() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.data]
        panel.message = "选择对方导出的 .wbsession 包"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.loadPreview(from: url)
    }

    // MARK: 通用小组件

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
    }

    private func problemCard(_ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10)).foregroundColor(.orange)
            Text(text).font(.system(size: 11)).foregroundColor(.orange)
            Spacer()
        }
        .card()
    }

    private func noteCard(_ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10)).foregroundColor(.green)
            Text(text).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
            Spacer()
        }
        .card()
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("包格式与对话页的「导出 / 导入」完全一致（.wbsession），两端可互相导。")
            Text("user_id 一律改写为本机当前登录账号 —— 否则 WorkBuddy 列表里看不到转移过来的对话。")
            Text("冲突会话按你逐条裁决执行：覆盖前本机正文自动改名 .bak 保留，数据库另有备份，可回滚。")
            Text("项目路径映射决定正文落到 ~/.workbuddy/projects/ 的哪个目录；未命中的按原样落点，之后可手动挪。")
        }
        .font(.system(size: 10)).foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 卡片样式

private struct TransferCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(OpenUsageColors.faintFill)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
    }
}

extension View {
    fileprivate func card() -> some View { modifier(TransferCard()) }
}
