//  AccountsView.swift — 账号（总览 + 备注名 + 切换账号）
//  布局参照开源项目 koi128bit/WorkBuddy-Switch 的「账号」屏（MIT）。
//  说明：SpaceMover 不保存账号凭据，登录状态仍由 WorkBuddy 管理；
//       备注名只写入 ~/.workbuddy/SpaceMover/aliases.json；
//       切换账号会用目标账号的身份文件替换当前身份文件，切换前自动备份、可回滚。
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit
import SwiftUI

struct AccountsView: View {
    @ObservedObject var model: SessionViewModel
    @ObservedObject var benefits: BenefitsViewModel
    var onViewSessions: (String) -> Void = { _ in }

    @State private var renaming: AccountInfo?
    @State private var switching: AccountInfo?
    @State private var creditDetail: AccountInfo?
    @State private var logsExpanded = false

    static func amount(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd"
        return formatter.string(from: date)
    }

    var body: some View {
        Group {
            if DebugSelfie.initialSheet == "switch-inline",
               let target = model.accounts.first(where: { $0.canSwitch }) {
                SwitchAccountSheet(
                    target: target,
                    currentName: model.nickname(for: model.currentUserID ?? ""),
                    sessions: model.sessionsOfCurrentAccount,
                    onConfirm: { _ in },
                    onCancel: {}
                )
            } else {
                listBody
            }
        }
        .onAppear {
            model.reload()
            benefits.syncAccounts(model.accounts)
            benefits.reloadFromDisk()
            if DebugSelfie.initialSheet == "switch",
               let first = model.accounts.first(where: { $0.canSwitch }) {
                switching = first
            }
            if DebugSelfie.autoRefreshCredits {
                Task { await benefits.refreshCredits() }
            }
        }
        .onChange(of: model.accounts) { list in
            benefits.syncAccounts(list)
        }
        .sheet(item: $creditDetail) { account in
            CreditDetailSheet(
                account: account,
                credit: benefits.credits[account.id]
            )
        }
        .sheet(item: $renaming) { account in
            RenameAccountSheet(
                account: account,
                onSave: { name in
                    model.renameAccount(account.id, to: name)
                    renaming = nil
                },
                onClear: {
                    model.clearAlias(account.id)
                    renaming = nil
                }
            )
        }
        .sheet(item: $switching) { target in
            SwitchAccountSheet(
                target: target,
                currentName: model.nickname(for: model.currentUserID ?? ""),
                sessions: model.sessionsOfCurrentAccount,
                onConfirm: { ids in
                    switching = nil
                    Task { await model.switchAccount(to: target, migrating: ids) }
                },
                onCancel: { switching = nil }
            )
        }
        .alert("出错了", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            if let message = model.errorMessage { Text(message) }
        }
    }

    private var listBody: some View {
        VStack(spacing: 0) {
            header
            Divider()
            summaryBar
            Divider()
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(model.accounts) { account in
                        accountCard(account)
                    }
                    benefitLogSection
                }
                .padding(24)
            }
        }
    }

    /// 顶部汇总带：本机所有账号的总积分 + 最先到期的账号与日期
    private var summaryBar: some View {
        let missing = benefits.accountsWithoutCredentials.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text("本机账号总积分").font(.system(size: 10)).foregroundColor(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.amount(benefits.summary.totalRemaining))
                        .font(.system(size: 21, weight: .semibold))
                    Text("分").font(.system(size: 11)).foregroundColor(.secondary)
                }
            }

            Divider().frame(height: 34)

            VStack(alignment: .leading, spacing: 3) {
                Text("最先到期的积分").font(.system(size: 10)).foregroundColor(.secondary)
                if let name = benefits.summary.soonestAccountName,
                   let at = benefits.summary.soonestExpireAt {
                    HStack(spacing: 8) {
                        Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text(Self.dayText(at))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.15))
                            .foregroundColor(.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        if let pack = benefits.summary.soonestPackName {
                            Text(pack).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                        }
                        Text("剩 \(Self.amount(benefits.summary.soonestRemaining)) 分")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.primary)
                    }
                } else {
                    Text("—").font(.system(size: 12)).foregroundColor(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(benefits.lastRefresh.map { "更新于 \(DisplayFormat.relativeDate($0))" } ?? "尚未查询")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                Text("已统计 \(benefits.summary.accountCount) / \(model.accounts.count) 个账号")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                if missing > 0 {
                    Text("另有 \(missing) 个账号本机无凭据，未计入")
                        .font(.system(size: 10)).foregroundColor(.orange)
                }
                if benefits.summary.failedCount > 0 {
                    Text("\(benefits.summary.failedCount) 个账号查询失败")
                        .font(.system(size: 10)).foregroundColor(.orange)
                }
            }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await benefits.refreshCredits() }
                } label: {
                    Label("刷新积分", systemImage: "arrow.clockwise")
                }
                .disabled(benefits.busy)

                Button {
                    Task { await benefits.checkInAll() }
                } label: {
                    Label("一键全部签到", systemImage: "checkmark.seal")
                }
                .buttonStyle(.borderedProminent)
                .disabled(benefits.busy)

                Button {
                    Task { await benefits.runTravelAll() }
                } label: {
                    Label("派发 / 领奖", systemImage: "pawprint")
                }
                .disabled(benefits.busy)

                Spacer()

                if benefits.busy, let text = benefits.busyText {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text(text).font(.system(size: 10)).foregroundColor(.secondary)
                    }
                }

                Divider().frame(height: 16)

                Toggle("自动刷新积分", isOn: Binding(
                    get: { benefits.autoConfig.autoRefreshCredits },
                    set: { benefits.setAutoRefreshCredits($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help("每 \(benefits.autoConfig.refreshIntervalMinutes) 分钟自动查询一次全部账号积分")

                Toggle("自动签到", isOn: Binding(
                    get: { benefits.autoConfig.autoCheckin },
                    set: { benefits.setAutoCheckin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

                Toggle("自动旅行", isOn: Binding(
                    get: { benefits.autoConfig.autoTravel },
                    set: { benefits.setAutoTravel($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

                HStack(spacing: 4) {
                    Text("每天").font(.system(size: 11)).foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { benefits.autoConfig.dailyHour },
                        set: { benefits.setDailyHour($0) }
                    )) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(width: 84)
                    Text("自动执行").font(.system(size: 11)).foregroundColor(.secondary)
                }
                .help("签到 / 旅行每天在这个时间自动执行一次；错过时间（没开机）会在启动后补跑")
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(OpenUsageColors.faintFill)
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("账号").font(.system(size: 26, weight: .bold))
                Text("\(model.accounts.count) 个账号 · 名字取自本机身份快照，认不出的可右键重命名")
                    .foregroundColor(.secondary)
            }
            Spacer()
            if model.busy, let text = model.busyText {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(text).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            Button {
                openWorkBuddy()
            } label: {
                Label("打开 WorkBuddy", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy)
        }
        .padding(.horizontal, 28)
        .frame(height: 82)
    }

    private func accountCard(_ account: AccountInfo) -> some View {
        let isCurrent = account.id == model.currentUserID
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(OpenUsageColors.blue.opacity(isCurrent ? 0.9 : 0.5))
                    .frame(width: 38, height: 38)
                Text(avatarLetter(account.nickname))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(account.nameKnown ? account.nickname : "未命名账号")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(account.nameKnown ? .primary : .secondary)
                    if isCurrent {
                        chip("当前", color: OpenUsageColors.blue)
                    }
                    if account.hasAlias {
                        chip("备注", color: .secondary)
                    }
                    if !account.nameKnown {
                        chip("待命名", color: .orange)
                    }
                    if !isCurrent && !account.canSwitch {
                        chip("本机无凭据", color: .orange)
                    }
                }
                Text("\(account.sessionCount) 个对话 · 上次使用 \(DisplayFormat.relativeDate(account.lastActivity))")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text(maskedID(account.id))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
                    .lineLimit(1)
            }

            Spacer()

            Menu {
                Button("重命名…") { renaming = account }
                if account.hasAlias {
                    Button("恢复自动识别") { model.clearAlias(account.id) }
                }
                Divider()
                Button("查看该账号的对话") { onViewSessions(account.id) }
                Button("复制 UID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(account.id, forType: .string)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 30)

            if isCurrent {
                Button {
                    onViewSessions(account.id)
                } label: {
                    Text("查看对话").frame(minWidth: 66)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                Button {
                    switching = account
                } label: {
                    Text("切换").frame(minWidth: 58)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!account.canSwitch || model.busy)
                .help(account.canSwitch
                    ? "切换到这个账号（切换前会让你选择要带走哪些对话）"
                    : "本机没有该账号的登录身份，无法切换")

                Button {
                    onViewSessions(account.id)
                } label: {
                    Text("查看对话").frame(minWidth: 66)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            }
            creditBlock(account)
        }
        .padding(14)
        .background(OpenUsageColors.faintFill)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isCurrent ? OpenUsageColors.blue.opacity(0.5) : Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .contextMenu {
            Button("重命名…") { renaming = account }
            if account.hasAlias {
                Button("恢复自动识别") { model.clearAlias(account.id) }
            }
        }
    }

    @ViewBuilder
    private func creditBlock(_ account: AccountInfo) -> some View {
        let credit = benefits.credits[account.id]
        Divider().opacity(0.5)

        if let credit, credit.isOK {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11)).foregroundColor(OpenUsageColors.blue)
                Text(Self.amount(credit.totalRemaining))
                    .font(.system(size: 17, weight: .semibold))
                Text("剩余 · \(credit.visibleResources.count) 个积分包")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                if let outcome = benefits.checkinOutcome(for: account.id) {
                    chip(outcomeText(outcome), color: outcome.result == .error ? .orange : .green)
                }
                if let travel = benefits.travelOutcome(for: account.id) {
                    chip(travelText(travel), color: travel.action == .skip ? .orange : .secondary)
                }
                if let at = credit.updatedAt {
                    Text("\(DisplayFormat.relativeDate(at))更新")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }

            let soon = credit.visibleResources.filter { $0.isExpiringSoon }
            if !soon.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("近期到期（\(BenefitThresholds.expiringSoonDays) 天内）")
                        .font(.system(size: 10)).foregroundColor(.orange)
                    ForEach(soon.prefix(3)) { resource in
                        HStack(spacing: 8) {
                            Text(Self.amount(resource.remaining))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.orange)
                                .frame(width: 74, alignment: .leading)
                            Text(resource.packageName)
                                .font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                            Spacer()
                            if let at = resource.expireAt {
                                Text(Self.dayText(at))
                                    .font(.system(size: 10)).foregroundColor(.orange)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Text("最早到期 \(credit.soonestExpireAt.map { Self.dayText($0) } ?? "—")")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Button("查看全部积分包") { creditDetail = account }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
        } else if let credit, let error = credit.error {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundColor(.orange)
                Text("积分查询失败：\(error)")
                    .font(.system(size: 11)).foregroundColor(.orange).lineLimit(2)
                Spacer()
                Button("重试") { Task { await benefits.refreshCredits() } }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
        } else if benefits.hasCredentials(for: account.id) {
            Text("积分尚未查询 —— 点右上角「刷新积分」即可获取")
                .font(.system(size: 11)).foregroundColor(.secondary)
        } else {
            Text("本机没有该账号的登录凭据，无法查询积分")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
    }

    private func outcomeText(_ outcome: CheckinOutcome) -> String {
        switch outcome.result {
        case .success: return "签到成功"
        case .already: return "已签到"
        case .error: return "签到失败"
        case .skipped: return "未签到"
        }
    }

    private func travelText(_ result: TravelCycleResult) -> String {
        if result.claimed, let reward = result.rewardCredit, reward > 0 {
            return "旅行领到 \(Self.amount(reward))"
        }
        switch result.action {
        case .depart: return "旅行已派发"
        case .claim: return "旅行已领奖"
        case .wait: return "旅行中"
        case .skip:
            if result.skip == "daily-limit" { return "旅行已派" }
            if result.skip == "no-buddy" { return "暂无猫猫" }
            return "旅行待重试"
        }
    }

    // MARK: 日志（账号页最下方）

    private struct LogRowDisplay {
        let time: String
        let name: String
        let chip: String
        let color: Color
        let detail: String
    }

    private static func stampText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    private func outcomeColor(_ result: CheckinOutcome.Result) -> Color {
        switch result {
        case .success: return .green
        case .error: return .orange
        case .already, .skipped: return .secondary
        }
    }

    private func travelColor(_ entry: TravelLogEntry) -> Color {
        if entry.isProblem { return .orange }
        switch entry.action {
        case .claim: return .green
        case .depart: return OpenUsageColors.blue
        case .wait, .skip: return .secondary
        }
    }

    private func travelDetail(_ entry: TravelLogEntry) -> String {
        if entry.action == .claim, let reward = entry.rewardCredit, reward > 0 {
            return "+\(Self.amount(reward)) 积分"
        }
        return entry.message ?? ""
    }

    private var benefitLogSection: some View {
        let checkinRows = benefits.checkinLogs
        let travelRows = benefits.travelLogs
        let limit = logsExpanded ? 200 : 6
        let total = checkinRows.count + travelRows.count
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("签到 / 旅行日志")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("保留最近 \(BenefitStore.checkinLogKeepDays) 天")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                if total > 6 {
                    Button(logsExpanded ? "收起" : "查看全部") { logsExpanded.toggle() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }

            logGroup(
                title: "签到",
                count: checkinRows.count,
                emptyText: "暂无签到记录 · 真正提交签到后才会写入",
                rows: Array(checkinRows.prefix(limit)).map { row in
                    LogRowDisplay(
                        time: Self.stampText(row.at),
                        name: row.accountName,
                        chip: outcomeText(row),
                        color: outcomeColor(row.result),
                        detail: row.message ?? ""
                    )
                }
            )

            Divider().opacity(0.5)

            logGroup(
                title: "旅行",
                count: travelRows.count,
                emptyText: "暂无旅行记录 · 真正派出 / 领奖后才会写入",
                rows: Array(travelRows.prefix(limit)).map { row in
                    LogRowDisplay(
                        time: Self.stampText(row.at),
                        name: row.accountName,
                        chip: row.title,
                        color: travelColor(row),
                        detail: travelDetail(row)
                    )
                }
            )
        }
        .padding(14)
        .background(OpenUsageColors.faintFill)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func logGroup(
        title: String,
        count: Int,
        emptyText: String,
        rows: [LogRowDisplay]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text("\(count) 条").font(.system(size: 10)).foregroundColor(.secondary)
            }
            if rows.isEmpty {
                Text(emptyText)
                    .font(.system(size: 10)).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        Text(row.time)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 76, alignment: .leading)
                        Text(row.name)
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .frame(width: 96, alignment: .leading)
                        chip(row.chip, color: row.color)
                        Spacer(minLength: 6)
                        if !row.detail.isEmpty {
                            Text(row.detail)
                                .font(.system(size: 10)).foregroundColor(.secondary)
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
            }
        }
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .foregroundColor(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func avatarLetter(_ name: String) -> String {
        guard let first = name.first else { return "?" }
        return String(first)
    }

    private func openWorkBuddy() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.workbuddy.workbuddy") else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

// MARK: - 重命名

private struct RenameAccountSheet: View {
    let account: AccountInfo
    let onSave: (String) -> Void
    let onClear: () -> Void

    @State private var text: String
    @Environment(\.presentationMode) private var presentationMode

    init(
        account: AccountInfo,
        onSave: @escaping (String) -> Void,
        onClear: @escaping () -> Void
    ) {
        self.account = account
        self.onSave = onSave
        self.onClear = onClear
        _text = State(initialValue: account.hasAlias ? account.nickname : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名账号").font(.system(size: 15, weight: .semibold))

            Text("本机记录的昵称是「\(account.nickname)」。给它起一个好认的名字，方便你在对话列表里分辨。备注名只保存在 SpaceMover，不会改动 WorkBuddy 的任何数据。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("例如：工作号 / 个人号", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }

            Text(maskedID(account.id))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)

            HStack {
                if account.hasAlias {
                    Button("清除备注名") {
                        onClear()
                        close()
                    }
                }
                Spacer()
                Button("取消") { close() }
                Button("保存") { commit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSave(trimmed)
        close()
    }

    private func close() {
        presentationMode.wrappedValue.dismiss()
    }
}

// MARK: - 积分包明细

private struct CreditDetailSheet: View {
    let account: AccountInfo
    let credit: AccountCredit?

    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("「\(account.nickname)」的积分包")
                        .font(.system(size: 15, weight: .semibold))
                    if let credit, credit.isOK {
                        Text("可用 \(credit.visibleResources.count) 个包 · 剩余 \(AccountsView.amount(credit.totalRemaining)) · 最早到期 \(credit.soonestExpireAt.map { AccountsView.dayText($0) } ?? "—")")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    } else {
                        Text(credit?.error ?? "该账号没有可展示的积分数据")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button("关闭") { presentationMode.wrappedValue.dismiss() }
            }
            .padding(20)

            Divider()

            if let credit, credit.isOK, !credit.visibleResources.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(credit.visibleResources) { resource in
                            row(resource)
                            Divider().opacity(0.4)
                        }
                    }
                }
            } else {
                VStack {
                    Spacer()
                    Text("没有可用的积分包")
                        .font(.system(size: 12)).foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(width: 640, height: 560)
    }

    private func row(_ resource: CreditResource) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(resource.packageName)
                    .font(.system(size: 12)).lineLimit(1)
                Text(resource.packageCode.isEmpty ? "—" : resource.packageCode)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
                    .lineLimit(1).truncationMode(.middle)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                Text(AccountsView.amount(resource.remaining))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(resource.isExpiringSoon ? .orange : .primary)
                Text("总量 \(AccountsView.amount(resource.total))")
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
            .frame(width: 110, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 3) {
                if let at = resource.expireAt {
                    Text(AccountsView.dayText(at))
                        .font(.system(size: 11))
                        .foregroundColor(resource.isExpiringSoon ? .orange : .secondary)
                    Text(resource.isExpired ? "已过期" : (resource.daysUntilExpire.map { "剩 \($0) 天" } ?? ""))
                        .font(.system(size: 10)).foregroundColor(.secondary)
                } else {
                    Text("无到期时间")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            .frame(width: 80, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}

// MARK: - 切换账号

private struct SwitchAccountSheet: View {
    let target: AccountInfo
    let currentName: String
    let sessions: [SessionRecord]
    let onConfirm: ([String]) -> Void
    let onCancel: () -> Void

    @State private var selected: Set<String> = []
    @State private var search = ""
    @Environment(\.presentationMode) private var presentationMode

    private var filtered: [SessionRecord] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return sessions }
        return sessions.filter {
            $0.title.localizedCaseInsensitiveContains(needle)
                || $0.workingDirectory.localizedCaseInsensitiveContains(needle)
        }
    }

    private static let expiryFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("切换到「\(target.nickname)」")
                    .font(.system(size: 15, weight: .semibold))
                Text("WorkBuddy 会先完全退出，再改用「\(target.nickname)」的登录身份重新打开。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let expiry = target.tokenExpiry {
                    Text("该身份的登录凭据可用至 \(Self.expiryFormatter.string(from: expiry))。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                if let source = target.switchSource {
                    Text("身份来源：\(source)。切换前会自动备份当前登录身份，随时可以切回来。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("要一起带过去的对话").font(.system(size: 12, weight: .semibold))
                    Text("下面都是「\(currentName)」的对话。不勾选的会留在原账号，切回来后仍然看得到。")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("全选") { selected = Set(filtered.map { $0.id }) }
                    .buttonStyle(.borderless)
                    .disabled(filtered.isEmpty)
                Button("全不选") { selected.removeAll() }
                    .buttonStyle(.borderless)
                    .disabled(selected.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                TextField("搜索标题或目录", text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                Text("已选 \(selected.count) / 共 \(sessions.count)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)

            Divider()

            if sessions.isEmpty {
                VStack {
                    Spacer()
                    Text("当前账号没有可带走的对话").font(.system(size: 12)).foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { session in
                            sessionRow(session)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button("取消") {
                    onCancel()
                    close()
                }
                Spacer()
                Button(selected.isEmpty
                    ? "只切换账号"
                    : "切换并带走 \(selected.count) 个对话"
                ) {
                    onConfirm(Array(selected))
                    close()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 580)
    }

    private func sessionRow(_ session: SessionRecord) -> some View {
        let isOn = selected.contains(session.id)
        return Button {
            if isOn { selected.remove(session.id) } else { selected.insert(session.id) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundColor(isOn ? OpenUsageColors.blue : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.system(size: 12))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text("\(session.directoryName) · \(DisplayFormat.relativeDate(session.updatedAt))")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func close() {
        presentationMode.wrappedValue.dismiss()
    }
}

// MARK: - 识别码脱敏（2026-09-14 用户要求：前 5 + ***** + 后 5，完整 UID 走「⋯ → 复制 UID」）

fileprivate func maskedID(_ id: String) -> String {
    guard id.count > 10 else { return id }
    return id.prefix(5) + "*****" + id.suffix(5)
}
