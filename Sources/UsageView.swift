//  UsageView.swift — 「Token 用量」/「积分用量」页：总览 + 天·周·月趋势图 + 明细
//  两页共用同一份扫描结果与布局，只是取的序列与单位不同（见 UsageViewModel.Metric）
//  数据源与口径见 UsageScan.swift
//  Copyright © 2026 banqiu. Released under the MIT License.

import SwiftUI

struct UsageView: View {
    @ObservedObject var model: UsageViewModel
    let metric: UsageViewModel.Metric

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            summaryBar
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    if model.scanning { scanningCard }
                    if let problem = model.problem { messageCard(problem) }
                    if model.dayBuckets(for: metric).isEmpty {
                        emptyCard
                    } else {
                        chartCard
                        detailCard
                        footnote
                    }
                }
                .padding(24)
            }
        }
        .onAppear {
            if !model.hasCache || DebugSelfie.forceRescan { Task { await model.rescan() } }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(metric.title).font(.system(size: 26, weight: .bold))
                Text(subtitle).font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            Button {
                Task { await model.rescan() }
            } label: {
                Label("重新统计", systemImage: "arrow.clockwise")
            }
            .controlSize(.large)
            .disabled(model.scanning)
        }
        .padding(.horizontal, 28)
        .frame(height: 82)
    }

    private var subtitle: String {
        guard let snapshot = model.snapshot else {
            return "统计本机所有对话 · 数据源是对话转录"
        }
        var parts = [
            "扫了 \(snapshot.fileCount) 个转录文件",
            "命中 \(snapshot.hitCount) 条用量记录",
            "统计于 \(DisplayFormat.relativeDate(snapshot.generatedAt))",
        ]
        if snapshot.reusedFiles > 0 {
            parts.insert("复用 \(snapshot.reusedFiles) 个未变动文件", at: 1)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 数值格式化

    private func value(_ bucket: UsageBucket) -> String {
        metric == .token ? UsageFormat.human(bucket.total) : UsageFormat.credit(bucket.credit)
    }

    private func compactValue(_ bucket: UsageBucket) -> String {
        metric == .token ? UsageFormat.compact(bucket.total) : UsageFormat.creditCompact(bucket.credit)
    }

    // MARK: 汇总带

    private var summaryBar: some View {
        HStack(spacing: 0) {
            summaryBlock("总计", model.totalAllTime(for: metric))
            Divider().frame(height: 34)
            summaryBlock("今天", model.todayBucket(for: metric))
            Divider().frame(height: 34)
            summaryBlock("本周", model.thisWeekBucket(for: metric))
            Divider().frame(height: 34)
            summaryBlock("本月", model.thisMonthBucket(for: metric))
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(OpenUsageColors.faintFill)
    }

    private func summaryBlock(_ title: String, _ bucket: UsageBucket) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundColor(.secondary)
            Text(value(bucket))
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
            Text("\(bucket.requests) 次请求").font(.system(size: 10)).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, title == "总计" ? 0 : 14)
    }

    // MARK: 图表

    private var chartCard: some View {
        let series = model.visibleBuckets(for: metric)
        let maxValue = max(1, series.map(\.total).max() ?? 1)
        let highlight = model.currentBucketKey
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("近 \(series.count) \(model.span.rawValue)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $model.span) {
                    ForEach(UsageViewModel.Span.allCases) { span in
                        Text(span.rawValue).tag(span)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)
            }

            GeometryReader { geo in
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(series) { bucket in
                        VStack(spacing: 3) {
                            Text(compactValue(bucket))
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(bucket.key == highlight ? Color.orange : OpenUsageColors.blue)
                                .frame(height: max(2, (geo.size.height - 46) * CGFloat(bucket.total) / CGFloat(maxValue)))
                            Text(UsageFormat.shortKey(bucket.key))
                                .font(.system(size: 9))
                                .foregroundColor(bucket.key == highlight ? .orange : .secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 172)
        }
        .usageCard()
    }

    // MARK: 明细

    private var detailCard: some View {
        let rows = model.detailBuckets(for: metric)
        let highlight = model.currentBucketKey
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("明细").font(.system(size: 13, weight: .semibold))
                Text("\(rows.count) 项").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text(metric == .token ? "合计含缓存读" : "积分为逐条请求的实际消耗")
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
            columnHeader
            ForEach(rows) { bucket in
                row(bucket, highlight: highlight)
                Divider().opacity(0.35)
            }
        }
        .usageCard()
    }

    private var columnHeader: some View {
        HStack(spacing: 10) {
            Text("时间").frame(maxWidth: .infinity, alignment: .leading)
            Text("请求").frame(width: 54, alignment: .trailing)
            if metric == .token {
                Text("输入").frame(width: 84, alignment: .trailing)
                Text("输出").frame(width: 84, alignment: .trailing)
                Text("缓存读").frame(width: 84, alignment: .trailing)
                Text("合计").frame(width: 82, alignment: .trailing)
            } else {
                Text("积分消耗").frame(width: 100, alignment: .trailing)
            }
        }
        .font(.system(size: 10))
        .foregroundColor(.secondary)
    }

    private func row(_ bucket: UsageBucket, highlight: String) -> some View {
        let isCurrent = bucket.key == highlight
        return HStack(spacing: 10) {
            Text(UsageFormat.longKey(bucket.key))
                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                .foregroundColor(isCurrent ? .orange : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            number(Double(bucket.requests), width: 54, digits: 0)
            if metric == .token {
                number(bucket.input, width: 84)
                number(bucket.output, width: 84)
                number(bucket.cacheRead, width: 84)
                Text(UsageFormat.human(bucket.total))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(width: 82, alignment: .trailing)
            } else {
                Text(UsageFormat.credit(bucket.credit))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(width: 100, alignment: .trailing)
            }
        }
    }

    private func number(_ value: Double, width: CGFloat, digits: Int = 2) -> some View {
        Text(digits == 0 ? "\(Int(value))" : UsageFormat.human(value, decimals: digits))
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundColor(.secondary)
            .frame(width: width, alignment: .trailing)
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            if metric == .token {
                Text("数据源：`~/.workbuddy/projects` 下的对话转录文件，按每条消息的 timestamp 归入本地日期。")
                Text("合计含缓存读；输入远大于输出是正常的 —— 每轮都要重发上下文，其中大部分命中缓存。")
                Text("推理 token 只有部分响应会上报，可能明显偏小。")
            } else {
                Text("数据源：转录里每条请求的 `providerData.rawUsage.credit`（单条请求的积分消耗）。")
                Text("部分请求会上报为 0（与模型 / 套餐有关），所以按天合计可能低于实际感知的消耗。")
                Text("与账号页的总积分、最先到期相互独立 —— 这里只统计「用了多少」，不统计「还剩多少」。")
            }
        }
        .font(.system(size: 10))
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 状态卡

    private var scanningCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text(model.progressText.isEmpty ? "正在统计…" : model.progressText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("取消") { model.cancelScan() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
            ProgressView(value: min(max(model.progressFraction, 0), 1))
                .progressViewStyle(.linear)
            Text("首次要读完全部转录（本机约 1.4 GB），之后的统计会复用未变动的文件、只解析改动过的那几个。")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
        .usageCard()
    }

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.hasCache ? "没有用量记录" : "尚未统计")
                .font(.system(size: 13, weight: .semibold))
            Text("点右上角「重新统计」扫描本机所有对话。首次要十几秒，之后直接读缓存。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageCard()
    }

    private func messageCard(_ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundColor(.orange)
            Text(text).font(.system(size: 11)).foregroundColor(.orange)
            Spacer()
        }
        .usageCard()
    }
}

// MARK: - 卡片样式（与账号页一致）

private struct UsageCard: ViewModifier {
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
    fileprivate func usageCard() -> some View { modifier(UsageCard()) }
}
