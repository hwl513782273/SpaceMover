//  SessionsView.swift — 对话（会话续聊）界面
//  布局参照开源项目 koi128bit/WorkBuddy-Switch 的「对话」屏（MIT），按 SpaceMover 重写。
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit
import SwiftUI

struct SessionsView: View {
    @ObservedObject var model: SessionViewModel
    @State private var pendingResume: SessionRecord?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sessionList
                    .frame(minWidth: 270, idealWidth: 300, maxWidth: 340)
                detail
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { model.reload() }
        .alert("确认迁移并继续", isPresented: Binding(
            get: { pendingResume != nil },
            set: { if !$0 { pendingResume = nil } }
        )) {
            Button("取消", role: .cancel) { pendingResume = nil }
            Button("迁移并继续") {
                if let s = pendingResume { Task { await model.resume(s) } }
                pendingResume = nil
            }
        } message: {
            if let s = pendingResume { Text(model.resumeConfirmationMessage(s)) }
        }
        .alert("出错了", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: 顶部

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("对话").font(.system(size: 26, weight: .bold))
                Text(model.loadError ?? "\(model.filteredSessions.count) 个结果")
                    .foregroundColor(model.loadError == nil ? .secondary : .orange)
            }
            Spacer()
            if model.busy, let text = model.busyText {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(text).font(.callout).foregroundColor(.secondary)
                }
                .padding(.trailing, 12)
            }
            Button {
                model.chooseAndImportArchive()
            } label: {
                Label("导入存档…", systemImage: "square.and.arrow.down")
            }
            .controlSize(.large)
            .disabled(model.busy)
            .help("把另一台电脑导出的 .wbsession 导入到本机当前账号（导入前会自动备份）")
            .padding(.trailing, 14)

            Toggle("回收站", isOn: $model.includeTrash)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 28)
        .frame(height: 82)
    }

    // MARK: 左栏

    private var sessionList: some View {
        VStack(spacing: 0) {
            VStack(spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("搜索标题或目录", text: $model.search).textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.primary.opacity(0.045))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                Picker("账号", selection: $model.selectedAccount) {
                    Text("全部账号").tag("")
                    ForEach(model.accounts) { account in
                        Text(account.nickname).tag(account.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
            .padding(12)

            Divider()

            if model.filteredSessions.isEmpty {
                emptyState(
                    icon: "bubble.left.and.exclamationmark.bubble.right",
                    title: model.loadError == nil ? "没有匹配的对话" : "无法读取对话",
                    message: model.loadError ?? "调整搜索或账号筛选。"
                )
            } else {
                List(model.filteredSessions, selection: $model.selection) { session in
                    sessionRow(session)
                        .tag(session.id)
                        .contextMenu {
                            Button(model.resumeActionTitle(session)) {
                                beginResume(session)
                            }
                            .disabled(!model.canResume(session))
                            Button(model.terminalActionTitle(session)) {
                                model.openInTerminal(session)
                            }
                            .disabled(!model.canResume(session))
                        }
                }
                .listStyle(.sidebar)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private func sessionRow(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(session.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                if session.isDeleted {
                    Image(systemName: "trash").font(.system(size: 9)).foregroundColor(.red)
                }
            }
            Text(session.directoryName)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
            HStack {
                Text(DisplayFormat.relativeDate(session.updatedAt))
                Spacer()
                Text(session.status)
            }
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(.secondary.opacity(0.8))
        }
        .padding(.vertical, 5)
    }

    // MARK: 右栏详情

    @ViewBuilder
    private var detail: some View {
        if let session = model.selectedSession {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack(alignment: .top, spacing: 18) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(session.title)
                                .font(.system(size: 24, weight: .semibold))
                                .textSelection(.enabled)
                            Text(session.id)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button {
                            model.openInTerminal(session)
                        } label: {
                            Image(systemName: "terminal")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .help(model.terminalActionTitle(session))
                        .disabled(!model.canResume(session))

                        Button {
                            model.exportSession(session)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .help("导出该对话为 .wbsession 存档（供另一台电脑导入）")
                        .disabled(model.busy)

                        Button {
                            beginResume(session)
                        } label: {
                            if model.busy, model.busyText != nil {
                                Label("正在准备", systemImage: "clock")
                            } else {
                                Label(model.resumeActionTitle(session), systemImage: "arrow.up.forward.app")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!model.canResume(session))
                    }

                    if model.currentUserID == nil {
                        Label("请先在 WorkBuddy 登录要继续使用的账号", systemImage: "person.crop.circle.badge.exclamationmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.orange)
                    } else if model.needsMigration(session) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(
                                "继续后会将此对话迁移到当前账号，不会切换 WorkBuddy 登录账号。",
                                systemImage: "arrow.left.arrow.right"
                            )
                            Text("迁移前会自动备份会话数据库；该对话的历史本地上下文也会归入当前账号。")
                                .foregroundColor(.secondary)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(OpenUsageColors.blue)
                    }

                    Divider()

                    detailGrid(session)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("工作目录").font(.system(size: 16, weight: .semibold))
                        HStack {
                            Image(systemName: "folder").foregroundColor(.secondary)
                            Text(session.workingDirectory)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                NSWorkspace.shared.selectFile(
                                    nil, inFileViewerRootedAtPath: session.workingDirectory
                                )
                            } label: {
                                Image(systemName: "arrow.right.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("在访达中显示")
                        }
                        .padding(12)
                        .background(OpenUsageColors.faintFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if let status = model.statusMessage {
                        Label(status, systemImage: "checkmark.circle")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                    }
                }
                .padding(28)
            }
        } else {
            emptyState(icon: "bubble.left.and.bubble.right", title: "选择一个对话", message: "查看详情并继续之前的工作。")
        }
    }

    private func detailGrid(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 40) {
                gridPair(model.needsMigration(session) ? "原账号" : "账号", model.nickname(for: session.userID))
                gridPair("状态", session.isDeleted ? "回收站" : session.status)
            }
            HStack(alignment: .top, spacing: 40) {
                gridPair("模型", session.model ?? "auto")
                gridPair("最近活动", DisplayFormat.absoluteDateTime(session.updatedAt))
            }
            HStack(alignment: .top, spacing: 40) {
                gridPair("创建时间", DisplayFormat.absoluteDateTime(session.createdAt))
                gridPair("项目", session.projectID ?? session.directoryName)
            }
        }
    }

    private func gridPair(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
            Text(value).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .frame(minWidth: 140, alignment: .leading)
    }

    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 34)).foregroundColor(.secondary)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private func beginResume(_ session: SessionRecord) {
        if model.resumeRequiresConfirmation(session) {
            pendingResume = session
        } else {
            Task { await model.resume(session) }
        }
    }
}

/// 参考项目里用到的少量品牌色（此处仅取蓝色强调）
enum OpenUsageColors {
    static let blue = Color(red: 0.20, green: 0.47, blue: 0.94)
    static let faintFill = Color.primary.opacity(0.045)
}
