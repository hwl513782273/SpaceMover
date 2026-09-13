//  UsageViewModel.swift — 用量页（Token / 积分）的状态与聚合（今天 / 近 7 天 / 近 30 天）
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation
import Combine

@MainActor
final class UsageViewModel: ObservableObject {
    /// 时间范围：图表与明细都按天分桶，只显示该范围内的日子（缺数据的日子补零）
    enum Span: String, CaseIterable, Identifiable {
        case last30 = "近 30 天"
        case last7 = "近 7 天"
        case today = "今天"
        var id: String { rawValue }

        var rangeDays: Int {
            switch self {
            case .last30: return 30
            case .last7: return 7
            case .today: return 1
            }
        }
    }

    /// 两个页面共用同一份扫描结果，只是取的序列不同
    enum Metric {
        case token
        case credit

        var title: String {
            switch self {
            case .token: return "Token 用量"
            case .credit: return "积分用量"
            }
        }

        var subtitle: String {
            switch self {
            case .token: return "Token 用量统计"
            case .credit: return "积分用量统计"
            }
        }
    }

    /// 按模型聚合的一行（用量分布卡）
    struct ModelUsageRow: Identifiable {
        var name: String
        var requests: Int
        var tokens: Double
        var credit: Double
        /// 占比 0…1（按当前指标的口径）
        var fraction: Double
        var id: String { name }
    }

    /// 单日 Token 构成（堆叠柱数据源；缓存读已含在输入内，新增输入 = 输入 - 缓存读）
    struct DayContribution: Identifiable {
        var key: String
        var cacheRead: Double
        var freshInput: Double
        var output: Double
        var requests: Int
        var total: Double
        var id: String { key }
    }

    /// 单日积分构成（按模型堆叠：范围内积分前 5 的模型 + 其他）
    struct CreditSegment: Identifiable {
        var name: String
        var value: Double
        var id: String { name }
    }

    struct CreditDay: Identifiable {
        var key: String
        var requests: Int
        var total: Double
        var segments: [CreditSegment]
        var id: String { key }
    }

    @Published var snapshot: UsageSnapshot?
    @Published var span: Span = .last7
    /// 图表的模型筛选（nil = 所有模型；仅 Token 页图表使用）
    @Published var modelFilter: String?
    /// Token 数值口径：M/B（默认）或中文 亿/万；Token 页图表头可手动切换（2026-09-14 用户要求）
    @Published var tokenUnit: TokenUnitStyle = .mb
    @Published var scanning = false
    @Published var progressText = ""
    @Published var progressFraction: Double = 0
    @Published var problem: String?

    private var progressBox: ScanProgress?
    private var ticker: Timer?

    init() {
        snapshot = UsageScanStore.loadSnapshot()
    }

    deinit {
        ticker?.invalidate()
    }

    var hasCache: Bool { snapshot != nil }

    // MARK: 统计

    func rescan() async {
        guard !scanning else { return }
        scanning = true
        problem = nil
        progressFraction = 0
        progressText = "正在清点转录文件…"

        let box = ScanProgress()
        progressBox = box
        startTicking(box)

        // 重活放后台：内存映射 + 逐文件增量复用；回到主线程再赋值
        let cached = UsageScanStore.loadFileCache()
        let result = await Task.detached(priority: .userInitiated) {
            UsageScan.scan(cached: cached, progress: box)
        }.value

        stopTicking()
        progressBox = nil
        scanning = false

        if result.days.isEmpty {
            if !box.isCancelled {
                problem = "没有扫到任何用量记录 —— 转录里还没有带用量的消息。"
            }
            return
        }

        let snapshot = UsageSnapshot(
            generatedAt: result.generatedAt,
            fileCount: result.fileCount,
            hitCount: result.hitCount,
            parsedFiles: result.parsedFiles,
            reusedFiles: result.reusedFiles,
            days: result.days,
            creditDays: result.creditDays,
            modelDays: result.modelDays
        )
        self.snapshot = snapshot
        UsageScanStore.save(snapshot, files: result.files)
    }

    /// 取消进行中的统计（保留上一次的结果）
    func cancelScan() {
        progressBox?.cancel()
        progressText = "正在取消…"
    }

    private func startTicking(_ box: ScanProgress) {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            let value = box.value
            Task { @MainActor in
                guard let self, value.total > 0 else { return }
                self.progressFraction = value.allBytes > 0
                    ? min(1, Double(value.bytes) / Double(value.allBytes))
                    : Double(value.done) / Double(value.total)
                self.progressText = "正在统计 \(value.done)/\(value.total) 个文件 · 已解析 \(value.parsed) · 复用 \(value.reused)"
            }
        }
    }

    private func stopTicking() {
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: 聚合

    func dayBuckets(for metric: Metric) -> [UsageBucket] {
        switch metric {
        case .token: return snapshot?.days ?? []
        case .credit: return snapshot?.creditDays ?? []
        }
    }

    /// 某个时间范围内的逐日桶（升序、补零，长度 = rangeDays）
    func buckets(in range: Span, for metric: Metric) -> [UsageBucket] {
        let map = Dictionary(dayBuckets(for: metric).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return Self.dayKeysBack(range.rangeDays).map { map[$0] ?? UsageBucket(key: $0) }
    }

    /// 当前范围（图表 / 明细用，升序）
    func allBuckets(for metric: Metric) -> [UsageBucket] {
        buckets(in: span, for: metric)
    }

    /// 明细用：最新在前
    func detailBuckets(for metric: Metric) -> [UsageBucket] {
        allBuckets(for: metric).reversed()
    }

    /// 今天所在的桶（图表高亮用）
    var currentBucketKey: String {
        UsageScan.todayKey()
    }

    func totalAllTime(for metric: Metric) -> UsageBucket {
        Self.sum(dayBuckets(for: metric), key: "all")
    }

    func bucket(in range: Span, for metric: Metric) -> UsageBucket {
        Self.sum(buckets(in: range, for: metric), key: range.rawValue)
    }

    /// 缓存命中率 = 缓存读 / 输入，全时段口径。
    /// ⚠️ 本机转录（OpenAI/GLM 系口径）里 cached_tokens 是 input_tokens 的子集
    /// （total = input + output，且 cached ≤ input），所以分母就是 input，
    /// 不能再加一次缓存读（那是 Anthropic 的并列口径，会偏低一半）。
    var cacheHitRate: Double {
        let all = totalAllTime(for: .token)
        guard all.input > 0 else { return 0 }
        return all.cacheRead / all.input
    }

    /// 用量分布（按模型）：只统计当前所选范围，按当前指标降序
    func modelDistribution(for metric: Metric) -> [ModelUsageRow] {
        guard let modelDays = snapshot?.modelDays, !modelDays.isEmpty else { return [] }
        let keys = Set(buckets(in: span, for: metric).map(\.key))
        var acc: [String: (requests: Int, tokens: Double, credit: Double)] = [:]
        for (model, days) in modelDays {
            for (key, row) in days where keys.contains(key) {
                var item = acc[model] ?? (0, 0, 0)
                item.requests += Int(row[0])
                item.tokens += row[1]
                item.credit += row[2]
                acc[model] = item
            }
        }
        let total = metric == .token
            ? acc.values.reduce(0) { $0 + $1.tokens }
            : acc.values.reduce(0) { $0 + $1.credit }
        guard total > 0 else { return [] }
        return acc
            .map { name, item in
                ModelUsageRow(
                    name: name,
                    requests: item.requests,
                    tokens: item.tokens,
                    credit: item.credit,
                    fraction: (metric == .token ? item.tokens : item.credit) / total
                )
            }
            .sorted {
                (metric == .token ? $0.tokens : $0.credit) > (metric == .token ? $1.tokens : $1.credit)
            }
    }

    /// 可选的模型筛选列表（按累计 token 降序）
    var availableModels: [String] {
        guard let modelDays = snapshot?.modelDays else { return [] }
        return modelDays
            .map { name, days in (name, days.values.reduce(0) { $0 + ($1.count > 1 ? $1[1] : 0) }) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    /// 每日 Token 构成（堆叠柱 + 调用次数线），按范围补零；可按单模型过滤
    func contributions(in range: Span, model name: String?) -> [DayContribution] {
        let keys = Self.dayKeysBack(range.rangeDays)
        if let name {
            let days = snapshot?.modelDays[name] ?? [:]
            return keys.map { key in
                let row = days[key] ?? [0, 0, 0, 0, 0]
                let tokens = row.count > 1 ? row[1] : 0
                let cache = row.count > 3 ? row[3] : 0
                let output = row.count > 4 ? row[4] : 0
                return DayContribution(
                    key: key,
                    cacheRead: cache,
                    freshInput: max(0, tokens - cache - output),
                    output: output,
                    requests: Int(row.count > 0 ? row[0] : 0),
                    total: tokens
                )
            }
        }
        let map = Dictionary(dayBuckets(for: .token).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return keys.map { key in
            let bucket = map[key]
            let cache = bucket?.cacheRead ?? 0
            let input = bucket?.input ?? 0
            return DayContribution(
                key: key,
                cacheRead: cache,
                freshInput: max(0, input - cache),
                output: bucket?.output ?? 0,
                requests: bucket?.requests ?? 0,
                total: bucket?.total ?? 0
            )
        }
    }

    /// 每日积分构成（按模型堆叠），按范围补零；可按单模型过滤
    func creditContributions(in range: Span, model name: String?) -> [CreditDay] {
        let keys = Self.dayKeysBack(range.rangeDays)
        let modelDays = snapshot?.modelDays ?? [:]

        func rowOf(_ model: String, _ key: String) -> (requests: Int, credit: Double) {
            let row = modelDays[model]?[key] ?? []
            return (Int(row.count > 0 ? row[0] : 0), row.count > 2 ? row[2] : 0)
        }

        if let name {
            return keys.map { key in
                let r = rowOf(name, key)
                return CreditDay(
                    key: key,
                    requests: r.requests,
                    total: r.credit,
                    segments: r.credit > 0 ? [CreditSegment(name: name, value: r.credit)] : []
                )
            }
        }

        // 排名：范围内积分前 5 的模型，其余归「其他」
        let totals = modelDays
            .map { model, days -> (String, Double) in
                let sum = keys.reduce(0.0) { acc, key in
                    let row = days[key] ?? []
                    return acc + (row.count > 2 ? row[2] : 0)
                }
                return (model, sum)
            }
            .sorted { $0.1 > $1.1 }
        let top = totals.prefix(5).map(\.0)
        let topSet = Set(top)
        let rest = Set(modelDays.keys).subtracting(topSet)

        return keys.map { key in
            var segments: [CreditSegment] = []
            var total = 0.0
            var requests = 0
            for model in top {
                let r = rowOf(model, key)
                if r.credit > 0 { segments.append(CreditSegment(name: model, value: r.credit)) }
                total += r.credit
                requests += r.requests
            }
            var otherCredit = 0.0
            var otherRequests = 0
            for model in rest {
                let r = rowOf(model, key)
                otherCredit += r.credit
                otherRequests += r.requests
            }
            if otherCredit > 0 { segments.append(CreditSegment(name: "其他", value: otherCredit)) }
            total += otherCredit
            requests += otherRequests
            return CreditDay(key: key, requests: requests, total: total, segments: segments)
        }
    }

    // MARK: 辅助

    /// 最近 N 天的 dayKey（含今天，升序）
    private static func dayKeysBack(_ count: Int) -> [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        let today = Date()
        return (0..<count).reversed().compactMap { offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return formatter.string(from: date)
        }
    }

    private static func sum(_ buckets: [UsageBucket], key: String) -> UsageBucket {
        var out = UsageBucket(key: key)
        for bucket in buckets {
            out.requests += bucket.requests
            out.input += bucket.input
            out.output += bucket.output
            out.total += bucket.total
            out.cacheRead += bucket.cacheRead
            out.reasoning += bucket.reasoning
            out.credit += bucket.credit
        }
        return out
    }
}
