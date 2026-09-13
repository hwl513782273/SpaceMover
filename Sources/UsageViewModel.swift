//  UsageViewModel.swift — 用量页（Token / 积分）的状态与聚合（天 / 周 / 月）
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation
import Combine

@MainActor
final class UsageViewModel: ObservableObject {
    enum Span: String, CaseIterable, Identifiable {
        case day = "天"
        case week = "周"
        case month = "月"
        var id: String { rawValue }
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

    @Published var snapshot: UsageSnapshot?
    @Published var span: Span = .day
    @Published var scanning = false
    @Published var progressText = ""
    @Published var progressFraction: Double = 0
    @Published var problem: String?

    /// 图表与明细默认展示的桶数
    static let dayCount = 14
    static let periodCount = 12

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
            creditDays: result.creditDays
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

    /// 按当前跨度聚合后的全部桶（升序）
    func allBuckets(for metric: Metric) -> [UsageBucket] {
        let days = dayBuckets(for: metric)
        switch span {
        case .day:
            return days
        case .week, .month:
            var map: [String: UsageBucket] = [:]
            for day in days {
                let key = span == .week ? UsageScan.weekKey(day.key) : UsageScan.monthKey(day.key)
                var bucket = map[key] ?? UsageBucket(key: key)
                bucket.requests += day.requests
                bucket.input += day.input
                bucket.output += day.output
                bucket.total += day.total
                bucket.cacheRead += day.cacheRead
                bucket.reasoning += day.reasoning
                bucket.credit += day.credit
                map[key] = bucket
            }
            return map.values.sorted { $0.key < $1.key }
        }
    }

    /// 图表用：最近 N 个桶（升序）
    func visibleBuckets(for metric: Metric) -> [UsageBucket] {
        let limit = span == .day ? Self.dayCount : Self.periodCount
        return Array(allBuckets(for: metric).suffix(limit))
    }

    /// 明细用：最新在前
    func detailBuckets(for metric: Metric) -> [UsageBucket] {
        visibleBuckets(for: metric).reversed()
    }

    /// 今天所在的桶（图表高亮用）
    var currentBucketKey: String {
        let today = UsageScan.todayKey()
        switch span {
        case .day: return today
        case .week: return UsageScan.weekKey(today)
        case .month: return UsageScan.monthKey(today)
        }
    }

    func totalAllTime(for metric: Metric) -> UsageBucket {
        Self.sum(dayBuckets(for: metric), key: "all")
    }

    func todayBucket(for metric: Metric) -> UsageBucket {
        let key = UsageScan.todayKey()
        return dayBuckets(for: metric).first { $0.key == key } ?? UsageBucket(key: key)
    }

    func thisWeekBucket(for metric: Metric) -> UsageBucket {
        let key = UsageScan.weekKey(UsageScan.todayKey())
        return Self.sum(dayBuckets(for: metric).filter { UsageScan.weekKey($0.key) == key }, key: key)
    }

    func thisMonthBucket(for metric: Metric) -> UsageBucket {
        let key = UsageScan.monthKey(UsageScan.todayKey())
        return Self.sum(dayBuckets(for: metric).filter { UsageScan.monthKey($0.key) == key }, key: key)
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
