//  UsageView.swift — 「Token 用量」/「积分用量」页：总览 + 今天·近7天·近30天趋势 + 按模型分布 + 明细
//  两页共用同一份扫描结果与布局，只是取的序列与单位不同（见 UsageViewModel.Metric）
//  数据源与口径见 UsageScan.swift
//  Copyright © 2026 banqiu. Released under the MIT License.

import SwiftUI

struct UsageView: View {
    @ObservedObject var model: UsageViewModel
    let metric: UsageViewModel.Metric
    /// 悬停的柱子下标（Token 页堆叠图气泡）
    @State private var hoveredColumn: Int?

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
                        distributionCard
                        detailCard
                        footnote
                    }
                }
                .padding(24)
            }
        }
        .onAppear {
            if !model.hasCache || DebugSelfie.forceRescan { Task { await model.rescan() } }
            // 自检钩子：SM_HOVER=<柱下标> 模拟悬停，验证明细气泡
            if let raw = ProcessInfo.processInfo.environment["SM_HOVER"], let index = Int(raw) {
                hoveredColumn = index
            }
            // 自检钩子：SM_TOKEN_UNIT=cn 切到中文 亿/万 口径，验证单位切换器
            if ProcessInfo.processInfo.environment["SM_TOKEN_UNIT"] == "cn" {
                model.tokenUnit = .cn
            }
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

    /// token 数值口径（M/B 或 亿/万），跟随图表头切换器
    private var tokenStyle: TokenUnitStyle { model.tokenUnit }

    private func value(_ bucket: UsageBucket) -> String {
        metric == .token ? UsageFormat.human(bucket.total, style: tokenStyle) : UsageFormat.credit(bucket.credit)
    }

    private func compactValue(_ bucket: UsageBucket) -> String {
        metric == .token ? UsageFormat.compact(bucket.total, style: tokenStyle) : UsageFormat.creditCompact(bucket.credit)
    }

    // MARK: 汇总带

    private var summaryBar: some View {
        HStack(spacing: 0) {
            summaryBlock("总计", model.totalAllTime(for: metric))
            Divider().frame(height: 34)
            summaryBlock("今天", model.bucket(in: .today, for: metric))
            Divider().frame(height: 34)
            summaryBlock("近 7 天", model.bucket(in: .last7, for: metric))
            Divider().frame(height: 34)
            summaryBlock("近 30 天", model.bucket(in: .last30, for: metric))
            if metric == .token {
                Divider().frame(height: 34)
                cacheHitBlock
            }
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

    private var cacheHitBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("缓存命中率").font(.system(size: 10)).foregroundColor(.secondary)
            Text(String(format: "%.1f%%", model.cacheHitRate * 100))
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
            Text("缓存读 ÷ 输入").font(.system(size: 10)).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 14)
    }

    // MARK: 图表

    @ViewBuilder
    private var chartCard: some View {
        if metric == .token {
            tokenChartCard
        } else {
            creditChartCard
        }
    }

    // 堆叠柱配色（蓝系主色调，2026-09-13 用户拍板：绿系改蓝系，两页统一）
    private var cacheColor: Color { Color(red: 0.09, green: 0.37, blue: 0.65) }
    private var freshColor: Color { Color(red: 0.25, green: 0.55, blue: 0.85) }
    private var outputColor: Color { Color(red: 0.58, green: 0.76, blue: 0.94) }
    private var callsColor: Color { Color(red: 0.45, green: 0.53, blue: 0.65) }
    /// 积分页按模型堆叠的配色（前 5 个模型用蓝系深浅阶 + 「其他」灰，与 Token 页同一风格）
    private let stackPalette: [Color] = [
        Color(red: 0.04, green: 0.27, blue: 0.52),
        Color(red: 0.09, green: 0.37, blue: 0.65),
        Color(red: 0.16, green: 0.46, blue: 0.76),
        Color(red: 0.28, green: 0.57, blue: 0.87),
        Color(red: 0.52, green: 0.72, blue: 0.93),
        Color(red: 0.66, green: 0.66, blue: 0.64),
    ]

    /// Token 页：绿系堆叠柱（每日 Token 构成）+ 虚线调用次数（右轴）+ 悬停明细气泡
    private var tokenChartCard: some View {
        let series = model.contributions(in: model.span, model: model.modelFilter)
        let maxToken = max(1, series.map(\.total).max() ?? 1)
        // 纵轴刻度：固定每格 100M（2026-09-14 用户拍板，从 500M 降为 100M；轴顶取 100M 整数倍）
        let tokenStep: Double = 100_000_000
        let tokenAxisMax = max(tokenStep, (maxToken / tokenStep).rounded(.up) * tokenStep)
        let maxCalls = max(1, series.map(\.requests).max() ?? 1)
        let sumToken = series.reduce(0) { $0 + $1.total }
        let sumCalls = series.reduce(0) { $0 + $1.requests }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("每日 Token 构成 · 调用次数")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $model.tokenUnit) {
                    Text("M/B").tag(TokenUnitStyle.mb)
                    Text("亿/万").tag(TokenUnitStyle.cn)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 110)
                Picker("", selection: $model.modelFilter) {
                    Text("所有模型").tag(String?.none)
                    ForEach(model.availableModels, id: \.self) { name in
                        Text(name).tag(String?.some(name))
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 190)
                Picker("", selection: $model.span) {
                    ForEach(UsageViewModel.Span.allCases) { span in
                        Text(span.rawValue).tag(span)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }

            HStack(spacing: 14) {
                legendDot(cacheColor, "缓存读取")
                legendDot(freshColor, "新增输入")
                legendDot(outputColor, "输出")
                legendLine(callsColor, "调用次数")
                Spacer()
                Text("左轴: Token · 右轴: 调用次数")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            GeometryReader { geo in
                let width = geo.size.width
                let totalHeight = geo.size.height
                let axisW: CGFloat = 46
                let labelH: CGFloat = 16
                let plotH = totalHeight - labelH
                let plotW = width - axisW * 2
                let n = max(1, series.count)
                let cw = plotW / CGFloat(n)

                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        ZStack(alignment: .bottomLeading) {
                            // 柱子从 axisW 起排（给左轴刻度让位），与虚线/标签共用同一坐标系
                            // ⚠️ 内层 ZStack 必须显式 .bottomLeading：默认 .center 会把窄 46pt 的柱子 HStack
                            //    居中右推 23pt，导致折线顶点比柱心偏左 23pt（2026-09-14 修）
                            HStack(alignment: .bottom, spacing: 0) {
                                ForEach(series.indices, id: \.self) { i in
                                    let c = series[i]
                                    let barW = min(30, cw * 0.55)
                                    VStack(spacing: 0) {
                                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                            .fill(outputColor)
                                            .frame(height: plotH * CGFloat(c.output) / CGFloat(tokenAxisMax))
                                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                            .fill(freshColor)
                                            .frame(height: plotH * CGFloat(c.freshInput) / CGFloat(tokenAxisMax))
                                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                            .fill(cacheColor)
                                            .frame(height: plotH * CGFloat(c.cacheRead) / CGFloat(tokenAxisMax))
                                    }
                                    .frame(width: barW)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                                    .frame(width: cw, height: plotH, alignment: .bottom)
                                    .contentShape(Rectangle())
                                    .onHover { inside in
                                        if inside {
                                            hoveredColumn = i
                                        } else if hoveredColumn == i {
                                            hoveredColumn = nil
                                        }
                                    }
                                }
                            }
                            .padding(.leading, axisW)
                            Canvas { context, size in
                                guard series.count > 1 else { return }
                                // x 直接复用柱子的 cw，与柱心严格同坐标系（不再用 Canvas 实测宽度反推）
                                var path = Path()
                                for (i, c) in series.enumerated() {
                                    let x = axisW + cw * (CGFloat(i) + 0.5)
                                    let y = size.height * (1 - CGFloat(c.requests) / CGFloat(maxCalls))
                                    if i == 0 {
                                        path.move(to: CGPoint(x: x, y: y))
                                    } else {
                                        path.addLine(to: CGPoint(x: x, y: y))
                                    }
                                }
                                context.stroke(
                                    path,
                                    with: .color(callsColor),
                                    style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                                )
                            }
                            .allowsHitTesting(false)
                        }
                        .frame(height: plotH)

                        HStack(spacing: 0) {
                            ForEach(series) { c in
                                Text(UsageFormat.shortKey(c.key))
                                    .font(.system(size: 9))
                                    .foregroundColor(c.key == model.currentBucketKey ? .orange : .secondary)
                                    .lineLimit(1)
                                    .frame(width: cw)
                            }
                        }
                        .padding(.leading, axisW)
                        .frame(height: labelH)
                    }

                    // 左右轴刻度（左轴按 500M 步进，右轴均分 3 档）
                    HStack(spacing: 0) {
                        axisTicks(axisMax: tokenAxisMax, step: tokenStep, format: { UsageFormat.compact($0, style: tokenStyle) })
                            .frame(width: axisW, height: plotH)
                        Spacer(minLength: 0)
                        axisTicks(maxValue: Double(maxCalls), count: 3, format: { "\(Int(($0).rounded()))" })
                            .frame(width: axisW, height: plotH)
                    }
                    .allowsHitTesting(false)

                    // 悬停明细气泡
                    if let i = hoveredColumn, i < series.count {
                        let cx = axisW + cw * (CGFloat(i) + 0.5)
                        contributionTooltip(series[i])
                            .offset(x: min(max(2, cx - 108), max(2, width - 224)), y: 2)
                            .zIndex(10)
                    }
                }
            }
            .frame(height: 238)

            usageFooter("\(model.span.rawValue)合计 \(UsageFormat.human(sumToken, style: tokenStyle)) Token · \(sumCalls) 次调用")
        }
        .usageCard()
    }

    /// 积分页：与 Token 页同款布局 —— 按模型堆叠柱（前 5 + 其他）+ 虚线调用次数（右轴）+ 悬停气泡
    private var creditChartCard: some View {
        let series = model.creditContributions(in: model.span, model: model.modelFilter)
        let maxCredit = max(1, series.map(\.total).max() ?? 1)
        let maxCalls = max(1, series.map(\.requests).max() ?? 1)
        let sumCredit = series.reduce(0) { $0 + $1.total }
        let sumCalls = series.reduce(0) { $0 + $1.requests }
        // 图例：按首次出现顺序（= 排名序），「其他」固定在最后
        var legendNames: [String] = []
        for day in series {
            for segment in day.segments where !legendNames.contains(segment.name) {
                legendNames.append(segment.name)
            }
        }
        func segmentColor(_ name: String) -> Color {
            name == "其他" ? stackPalette[stackPalette.count - 1] : stackPalette[min(legendNames.firstIndex(of: name) ?? 0, stackPalette.count - 2)]
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("每日积分构成 · 调用次数")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $model.modelFilter) {
                    Text("所有模型").tag(String?.none)
                    ForEach(model.availableModels, id: \.self) { name in
                        Text(name).tag(String?.some(name))
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 190)
                Picker("", selection: $model.span) {
                    ForEach(UsageViewModel.Span.allCases) { span in
                        Text(span.rawValue).tag(span)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }

            HStack(spacing: 14) {
                ForEach(legendNames, id: \.self) { name in
                    legendDot(segmentColor(name), name)
                }
                legendLine(callsColor, "调用次数")
                Spacer()
                Text("左轴: 积分 · 右轴: 调用次数")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            GeometryReader { geo in
                let width = geo.size.width
                let totalHeight = geo.size.height
                let axisW: CGFloat = 46
                let labelH: CGFloat = 16
                let plotH = totalHeight - labelH
                let plotW = width - axisW * 2
                let n = max(1, series.count)
                let cw = plotW / CGFloat(n)

                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        ZStack(alignment: .bottomLeading) {
                            // 柱子从 axisW 起排（给左轴刻度让位），与虚线/标签共用同一坐标系
                            // ⚠️ 同 Token 页：内层 ZStack 必须显式 .bottomLeading，否则柱子被居中右推 23pt
                            HStack(alignment: .bottom, spacing: 0) {
                                ForEach(series.indices, id: \.self) { i in
                                    let day = series[i]
                                    let barW = min(30, cw * 0.55)
                                    VStack(spacing: 0) {
                                        ForEach(day.segments) { segment in
                                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                                .fill(segmentColor(segment.name))
                                                .frame(height: plotH * CGFloat(segment.value) / CGFloat(maxCredit))
                                        }
                                    }
                                    .frame(width: barW)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                                    .frame(width: cw, height: plotH, alignment: .bottom)
                                    .contentShape(Rectangle())
                                    .onHover { inside in
                                        if inside {
                                            hoveredColumn = i
                                        } else if hoveredColumn == i {
                                            hoveredColumn = nil
                                        }
                                    }
                                }
                            }
                            .padding(.leading, axisW)
                            Canvas { context, size in
                                guard series.count > 1 else { return }
                                // x 直接复用柱子的 cw，与柱心严格同坐标系（不再用 Canvas 实测宽度反推）
                                var path = Path()
                                for (i, day) in series.enumerated() {
                                    let x = axisW + cw * (CGFloat(i) + 0.5)
                                    let y = size.height * (1 - CGFloat(day.requests) / CGFloat(maxCalls))
                                    if i == 0 {
                                        path.move(to: CGPoint(x: x, y: y))
                                    } else {
                                        path.addLine(to: CGPoint(x: x, y: y))
                                    }
                                }
                                context.stroke(
                                    path,
                                    with: .color(callsColor),
                                    style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                                )
                            }
                            .allowsHitTesting(false)
                        }
                        .frame(height: plotH)

                        HStack(spacing: 0) {
                            ForEach(series) { day in
                                Text(UsageFormat.shortKey(day.key))
                                    .font(.system(size: 9))
                                    .foregroundColor(day.key == model.currentBucketKey ? .orange : .secondary)
                                    .lineLimit(1)
                                    .frame(width: cw)
                            }
                        }
                        .padding(.leading, axisW)
                        .frame(height: labelH)
                    }

                    HStack(spacing: 0) {
                        axisTicks(maxValue: maxCredit, count: 3, format: { UsageFormat.creditCompact($0) })
                            .frame(width: axisW, height: plotH)
                        Spacer(minLength: 0)
                        axisTicks(maxValue: Double(maxCalls), count: 3, format: { "\(Int(($0).rounded()))" })
                            .frame(width: axisW, height: plotH)
                    }
                    .allowsHitTesting(false)

                    if let i = hoveredColumn, i < series.count {
                        let cx = axisW + cw * (CGFloat(i) + 0.5)
                        creditTooltip(series[i], segmentColor: segmentColor)
                            .offset(x: min(max(2, cx - 108), max(2, width - 224)), y: 2)
                            .zIndex(10)
                    }
                }
            }
            .frame(height: 238)

            usageFooter("\(model.span.rawValue)合计 \(UsageFormat.credit(sumCredit)) 积分 · \(sumCalls) 次调用")
        }
        .usageCard()
    }

    private func creditTooltip(_ day: UsageViewModel.CreditDay, segmentColor: @escaping (String) -> Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(UsageFormat.longKey(day.key))
                .font(.system(size: 12, weight: .medium))
            HStack {
                Text("积分总量").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text(UsageFormat.credit(day.total))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            Divider().opacity(0.35)
            ForEach(day.segments) { segment in
                HStack(spacing: 5) {
                    Circle().fill(segmentColor(segment.name)).frame(width: 7, height: 7)
                    Text(segment.name).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                    Spacer()
                    Text("\(UsageFormat.credit(segment.value)) (\(String(format: "%.1f%%", day.total > 0 ? segment.value / day.total * 100 : 0)))")
                        .font(.system(size: 10))
                        .monospacedDigit()
                }
            }
            Divider().opacity(0.35)
            HStack {
                Text("调用次数").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text("\(day.requests) 次").font(.system(size: 10)).monospacedDigit()
            }
        }
        .padding(10)
        .frame(width: 216, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    /// 固定步进刻度：从 0 到 axisMax，每 step 一格（Token 页左轴 500M 一格用）
    private func axisTicks(axisMax: Double, step: Double, format: @escaping (Double) -> String) -> some View {
        let count = max(2, Int(round(axisMax / step)) + 1)
        return VStack(alignment: .center, spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                let value = axisMax - Double(i) * step
                Text(format(value))
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .frame(maxHeight: .infinity, alignment: i == 0 ? .top : (i == count - 1 ? .bottom : .center))
            }
        }
    }

    private func axisTicks(maxValue: Double, count: Int, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .center, spacing: 0) {
            ForEach(0..<count, id: \.self) { step in
                let value = maxValue * Double(count - 1 - step) / Double(max(1, count - 1))
                Text(format(value))
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .frame(maxHeight: .infinity, alignment: step == 0 ? .top : (step == count - 1 ? .bottom : .center))
            }
        }
    }

    private func legendDot(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.system(size: 10)).foregroundColor(.secondary)
        }
    }

    private func legendLine(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height / 2))
                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
            }
            .frame(width: 16, height: 6)
            Text(name).font(.system(size: 10)).foregroundColor(.secondary)
        }
    }

    private func tooltipRow(_ color: Color, _ name: String, _ value: Double, _ total: Double) -> some View {
        let percent = total > 0 ? value / total : 0
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name).font(.system(size: 10)).foregroundColor(.secondary)
            Spacer()
            Text("\(UsageFormat.human(value, style: tokenStyle)) Token (\(String(format: "%.1f%%", percent * 100)))")
                .font(.system(size: 10))
                .monospacedDigit()
        }
    }

    private func contributionTooltip(_ c: UsageViewModel.DayContribution) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(UsageFormat.longKey(c.key))
                .font(.system(size: 12, weight: .medium))
            HStack {
                Text("Token 总量").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text("\(UsageFormat.human(c.total, style: tokenStyle)) Token")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            Divider().opacity(0.35)
            tooltipRow(cacheColor, "缓存读取", c.cacheRead, c.total)
            tooltipRow(freshColor, "新增输入", c.freshInput, c.total)
            tooltipRow(outputColor, "输出", c.output, c.total)
            Divider().opacity(0.35)
            HStack {
                Text("调用次数").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text("\(c.requests) 次").font(.system(size: 10)).monospacedDigit()
            }
        }
        .padding(10)
        .frame(width: 216, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    private func usageFooter(_ text: String) -> some View {
        HStack {
            Text(text).font(.system(size: 10)).foregroundColor(.secondary)
            Spacer()
            if let snap = model.snapshot {
                Text("数据覆盖至 \(UsageFormat.shortDateTime(snap.generatedAt))")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: 用量分布（按模型）

    private var distributionCard: some View {
        let rows = model.modelDistribution(for: metric)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("用量分布（按模型）").font(.system(size: 13, weight: .semibold))
                Text("\(rows.count) 个模型").font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text(model.span.rawValue).font(.system(size: 10)).foregroundColor(.secondary)
            }
            if rows.isEmpty {
                Text("当前范围内没有模型数据。").font(.system(size: 11)).foregroundColor(.secondary)
            } else {
                HStack(spacing: 10) {
                    Text("模型").frame(width: 150, alignment: .leading)
                    Spacer()
                    Text("请求").frame(width: 54, alignment: .trailing)
                    Text(metric == .token ? "Token" : "积分").frame(width: 90, alignment: .trailing)
                    Text("占比").frame(width: 56, alignment: .trailing)
                }
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                ForEach(rows) { row in
                    modelRow(row)
                    if row.id != rows.last?.id {
                        Divider().opacity(0.35)
                    }
                }
            }
        }
        .usageCard()
    }

    private func modelRow(_ row: UsageViewModel.ModelUsageRow) -> some View {
        let amount = metric == .token ? UsageFormat.human(row.tokens, style: tokenStyle) : UsageFormat.credit(row.credit)
        return HStack(spacing: 10) {
            Text(row.name)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
                .help(row.name)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.06))
                    Capsule()
                        .fill(OpenUsageColors.blue)
                        .frame(width: max(2, geo.size.width * row.fraction))
                }
            }
            .frame(height: 7)
            Text("\(row.requests)").font(.system(size: 11)).monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 54, alignment: .trailing)
            Text(amount).font(.system(size: 11, weight: .medium)).monospacedDigit()
                .frame(width: 90, alignment: .trailing)
            Text(String(format: "%.1f%%", row.fraction * 100)).font(.system(size: 11)).monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 56, alignment: .trailing)
        }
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
                number(bucket.input, width: 84, style: tokenStyle)
                number(bucket.output, width: 84, style: tokenStyle)
                number(bucket.cacheRead, width: 84, style: tokenStyle)
                Text(UsageFormat.human(bucket.total, style: tokenStyle))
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

    private func number(_ value: Double, width: CGFloat, digits: Int = 2, style: TokenUnitStyle? = nil) -> some View {
        let text: String
        if digits == 0 {
            text = "\(Int(value))"
        } else if let style = style {
            text = UsageFormat.human(value, decimals: digits, style: style)
        } else {
            text = UsageFormat.human(value, decimals: digits)
        }
        return Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundColor(.secondary)
            .frame(width: width, alignment: .trailing)
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            if metric == .token {
                Text("数据源：`~/.workbuddy/projects` 下的对话转录文件，按每条消息的 timestamp 归入本地日期。")
                Text("缓存命中率 = 缓存读 ÷ 输入（转录口径里缓存读已包含在输入内），按全时段合计。输入远大于输出是正常的 —— 每轮都要重发上下文，其中大部分命中缓存。")
                Text("推理 token 只有部分响应会上报，可能明显偏小。")
                Text("模型取自每条请求的 `providerData.model`（缺了依次回退 `requestModelName` / `message.model`）。")
            } else {
                Text("数据源：转录里每条请求的 `providerData.rawUsage.credit`（单条请求的积分消耗）。")
                Text("部分请求会上报为 0（与模型 / 套餐有关），所以按天合计可能低于实际感知的消耗。")
                Text("与账号页的总积分、最先到期相互独立 —— 这里只统计「用了多少」，不统计「还剩多少」。")
                Text("模型取自每条请求的 `providerData.model`（缺了依次回退 `requestModelName` / `message.model`）。")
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
