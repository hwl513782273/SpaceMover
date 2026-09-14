//  RootView.swift — 应用根视图：左侧导航（空间迁移 / 对话 / 账号）
//  Copyright © 2026 banqiu. Released under the MIT License.

import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case space = "空间迁移"
    case sessions = "对话"
    case accounts = "账号"
    case transfer = "会话转移"
    case tokenUsage = "Token 用量"
    case creditUsage = "积分用量"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .space: return "arrow.triangle.swap"
        case .sessions: return "bubble.left.and.bubble.right"
        case .accounts: return "person.2"
        case .transfer: return "arrow.left.arrow.right"
        case .tokenUsage: return "chart.bar"
        case .creditUsage: return "creditcard"
        }
    }

    /// 品牌头下方那行说明文字
    var subtitle: String {
        switch self {
        case .space: return "空间迁移"
        case .sessions, .accounts: return "会话续聊"
        case .transfer: return "跨机互传"
        case .tokenUsage: return "Token 用量统计"
        case .creditUsage: return "积分用量统计"
        }
    }

    /// 两个用量页共用同一份扫描结果
    var metric: UsageViewModel.Metric {
        self == .tokenUsage ? .token : .credit
    }

    /// 开发期可用 SM_TAB 指定初始页（space / sessions / accounts / transfer / tokenUsage / creditUsage）
    static var initial: AppTab {
        switch DebugSelfie.initialTab {
        case "sessions": return .sessions
        case "accounts": return .accounts
        case "transfer": return .transfer
        case "tokenUsage", "usage": return .tokenUsage
        case "creditUsage", "credit": return .creditUsage
        default: return .space
        }
    }
}

struct RootView: View {
    @StateObject private var sessionModel = SessionViewModel()
    @StateObject private var benefitsModel = BenefitsViewModel()
    @StateObject private var usageModel = UsageViewModel()
    @State private var tab: AppTab = .initial

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 208)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 显式背景：内容区不再依赖窗口底色 —— 自绘截图（cacheDisplay 不含窗口背景）
                // 也就不会出现大片透明、文字「看起来消失」的问题
                .background(Color(nsColor: .windowBackgroundColor))
                .overlay(alignment: .top) {
                    if let banner = activeBanner {
                        bannerView(banner)
                            .padding(.top, 10)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.18), value: activeBanner)
        }
        .onAppear {
            DebugSelfie.boot()
            benefitsModel.reloadFromDisk()
            if let text = DebugSelfie.initialBanner {
                sessionModel.flash(text, kind: .warning, seconds: 600)
            }
        }
    }

    /// 会话模块与福利模块共用一条顶部提示条
    private var activeBanner: SessionViewModel.Banner? {
        if let banner = sessionModel.banner { return banner }
        if let problem = benefitsModel.problem {
            return SessionViewModel.Banner(kind: .warning, text: problem)
        }
        if let note = benefitsModel.note {
            return SessionViewModel.Banner(kind: .info, text: note)
        }
        return nil
    }

    /// 非阻塞提示条：几秒后自动消失，不需要手动关
    private func bannerView(_ banner: SessionViewModel.Banner) -> some View {
        HStack(spacing: 8) {
            Image(systemName: banner.kind == .warning
                ? "exclamationmark.triangle.fill"
                : "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(banner.kind == .warning ? .orange : OpenUsageColors.blue)
            Text(banner.text)
                .font(.system(size: 12))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                sessionModel.dismissBanner()
                benefitsModel.note = nil
                benefitsModel.problem = nil
            } label: {
                Image(systemName: "xmark").font(.system(size: 10))
            }
            .buttonStyle(.borderless)
            .help("立即关闭")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(OpenUsageColors.faintFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let icon = loadAppIcon() {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("SpaceMover").font(.system(size: 13, weight: .semibold))
                    Text(tab.subtitle)
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 14)

            ForEach(AppTab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.icon).font(.system(size: 12)).frame(width: 16)
                        Text(item.rawValue).font(.system(size: 12, weight: tab == item ? .semibold : .regular))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(tab == item ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }

            Spacer()

            HStack {
                Text("v\(AppInfo.versionWithBuild)").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Button {
                    sessionModel.reload()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("刷新数据")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .space:
            ContentView()
        case .sessions:
            SessionsView(model: sessionModel)
        case .accounts:
            AccountsView(model: sessionModel, benefits: benefitsModel, onViewSessions: { accountID in
                sessionModel.selectedAccount = accountID
                tab = .sessions
            })
        case .transfer:
            TransferView()
        case .tokenUsage:
            UsageView(model: usageModel, metric: .token)
        case .creditUsage:
            UsageView(model: usageModel, metric: .credit)
        }
    }

    private func loadAppIcon() -> NSImage? {
        let resDir = Bundle.main.resourcePath ?? ""
        return NSImage(contentsOfFile: resDir + "/AppIcon.icns")
    }
}
