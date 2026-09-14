//  UsageScan.swift — WorkBuddy 历史「Token 用量 + 积分用量」统计（一次扫描，两个指标）
//  数据源：对话转录 ~/.workbuddy/projects/**/*.jsonl
//     ├─ <cwd slug>/<session_id>.jsonl                 主会话
//     └─ <cwd slug>/<session_id>/subagents/agent-*.jsonl  子代理（同样是真实 API 调用，计入）
//  本机实测：386 个文件 / 约 1.4 GB —— 所以不能"整文件转 String 再逐行"，
//  改用【内存映射 + memchr 定位换行 + 命中标记才解析】，并为每个文件存
//  (size, mtime, 逐日小计) 做增量缓存：重扫时未变动的文件直接复用。
//
//  ⚠️ token：每条消息上有【两个等价】的用量对象，只能取其中之一 —— 同时取会翻倍：
//     message.usage      —— snake_case：input_tokens / output_tokens / total_tokens / cache_read_input_tokens
//     providerData.usage —— camelCase：inputTokens / outputTokens / totalTokens / requests
//                           + inputTokensDetails[].cached_tokens
//                           + outputTokensDetails[].reasoning_tokens（推理 token 只有这里有）
//  ⚠️ 积分：providerData.rawUsage.credit（浮点，单条请求的积分消耗，可能为 0）
//     —— 只在 providerData 里有；对账参照 workbuddy.db 的 session_usage.credit_json。
//  时间轴取每行的 timestamp（毫秒 epoch）。
//  注意：workbuddy.db 的 session_usage 表**不能**做时间序列 —— 它一会话一行、只存最后快照。
//
//  逐日小计的槽位（7 个 Double）：
//     [0]=请求数 [1]=输入token [2]=输出token [3]=合计token [4]=缓存读 [5]=推理token [6]=积分消耗
//
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

/// 一个时间桶（天 / 周 / 月）的用量
struct UsageBucket: Identifiable, Sendable {
    var key: String
    var requests: Int = 0
    var input: Double = 0
    var output: Double = 0
    var total: Double = 0
    var cacheRead: Double = 0
    var reasoning: Double = 0
    /// 积分消耗（Token 视角下恒为 0）
    var credit: Double = 0
    var id: String { key }

    var cacheRatio: Double {
        guard input > 0 else { return 0 }
        return cacheRead / input
    }
}

struct UsageSnapshot: Sendable {
    var generatedAt: Date
    var fileCount: Int
    var hitCount: Int
    /// 本次真正解析过的文件数 / 直接复用缓存的文件数
    var parsedFiles: Int = 0
    var reusedFiles: Int = 0
    /// Token 逐日序列
    var days: [UsageBucket]
    /// 积分逐日序列（key 与 days 一致）
    var creditDays: [UsageBucket]
    /// 按模型分类：模型名 → dayKey → [0]=请求数 [1]=token [2]=积分
    var modelDays: [String: [String: [Double]]] = [:]
}

// MARK: - 数字与标签格式化

/// token 数值口径：.mb = 1.23B / 456.7M（默认）；.cn = 1.23亿 / 456.7万（2026-09-14 用户要求可手动切换）
enum TokenUnitStyle {
    case mb
    case cn
}

enum UsageFormat {
    /// token：默认 xx.x M / x.x B；style 传 .cn 则用 亿/万
    static func human(_ n: Double, decimals: Int = 2, style: TokenUnitStyle = .mb) -> String {
        switch style {
        case .mb:
            if n >= 1_000_000_000 { return String(format: "%.\(decimals)fB", n / 1_000_000_000) }
            if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
            if n >= 1_000 { return String(format: "%.1fK", n / 1_000) }
            if n == n.rounded() { return "\(Int(n))" }
            return String(format: "%.2f", n)
        case .cn:
            if n >= 100_000_000 { return String(format: "%.\(decimals)f亿", n / 100_000_000) }
            if n >= 10_000 { return String(format: "%.1f万", n / 10_000) }
            if n == n.rounded() { return "\(Int(n))" }
            return String(format: "%.2f", n)
        }
    }

    /// token 图表轴用更短：默认 1.5B / 500M；.cn 则 15.0亿 / 5000万
    static func compact(_ n: Double, style: TokenUnitStyle = .mb) -> String {
        switch style {
        case .mb:
            if n >= 1_000_000_000 { return String(format: "%.1fB", n / 1_000_000_000) }
            if n >= 1_000_000 { return String(format: "%.0fM", n / 1_000_000) }
            if n >= 1_000 { return String(format: "%.0fK", n / 1_000) }
            if n == n.rounded() { return "\(Int(n))" }
            return String(format: "%.1f", n)
        case .cn:
            if n >= 100_000_000 { return String(format: "%.2f亿", n / 100_000_000) }
            if n >= 10_000 { return String(format: "%.0f万", n / 10_000) }
            if n == n.rounded() { return "\(Int(n))" }
            return String(format: "%.1f", n)
        }
    }

    /// 积分：10447.90 / 300.5 / 12.3 ；超过 1 万才用万
    static func credit(_ n: Double, decimals: Int = 2) -> String {
        if n >= 10_000 { return String(format: "%.\(decimals)f万", n / 10_000) }
        if n >= 100 { return String(format: "%.1f", n) }
        return String(format: "%.2f", n)
    }

    /// 积分图表用更短：1.04万 / 300 / 12.3
    static func creditCompact(_ n: Double) -> String {
        if n >= 10_000 { return String(format: "%.2f万", n / 10_000) }
        if n >= 100 { return String(format: "%.0f", n) }
        return String(format: "%.1f", n)
    }

    /// 2026-09-13 → 9/13 ；2026-W37 → W37 ；2026-09 → 9月
    static func shortKey(_ key: String) -> String {        // ⚠️ 不能用 split(separator: "-W")：String 版分隔符是 macOS 13+，本项目最低 12
        if key.contains("-W"), let dash = key.firstIndex(of: "-") {
            return "W" + key[key.index(after: dash)...].dropFirst()
        }
        let parts = key.split(separator: "-")
        if parts.count == 3 { return "\(Int(parts[1]) ?? 0)/\(Int(parts[2]) ?? 0)" }
        if parts.count == 2 { return "\(Int(parts[1]) ?? 0)月" }
        return key
    }

    /// 2026-09-13 → 2026/9/13 ；2026-W37 原样 ；2026-09 → 2026 年 9 月
    static func longKey(_ key: String) -> String {
        if key.contains("-W") { return key }
        let parts = key.split(separator: "-")
        guard parts.count >= 2 else { return key }
        if parts.count == 2 { return "\(parts[0]) 年 \(Int(parts[1]) ?? 0) 月" }
        return "\(parts[0])/\(Int(parts[1]) ?? 0)/\(Int(parts[2]) ?? 0)"
    }

    /// 文件体积：1.4 GB / 80.9 MB / 512 KB
    static func bytes(_ value: Int64) -> String {
        let d = Double(value)
        if d >= 1_073_741_824 { return String(format: "%.1f GB", d / 1_073_741_824) }
        if d >= 1_048_576 { return String(format: "%.1f MB", d / 1_048_576) }
        if d >= 1_024 { return String(format: "%.0f KB", d / 1_024) }
        return "\(value) B"
    }

    /// 数据覆盖至：09/13 22:47
    static func shortDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - 扫描进度（扫描在后台线程跑，UI 在主线程读）

final class ScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var doneCount = 0
    private var totalCount = 0
    private var reusedCount = 0
    private var parsedCount = 0
    private var cancelledFlag = false
    private var doneBytes: Int64 = 0
    private var totalBytes: Int64 = 0

    func update(done: Int, total: Int, reused: Int, parsed: Int, bytes: Int64, allBytes: Int64) {
        lock.lock()
        doneCount = done; totalCount = total
        reusedCount = reused; parsedCount = parsed
        doneBytes = bytes; totalBytes = allBytes
        lock.unlock()
    }

    func cancel() {
        lock.lock(); cancelledFlag = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    var value: (done: Int, total: Int, reused: Int, parsed: Int, bytes: Int64, allBytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (doneCount, totalCount, reusedCount, parsedCount, doneBytes, totalBytes)
    }
}

// MARK: - 扫描

enum UsageScan {
    /// dayKey → 7 槽小计（见文件头注释）
    typealias DayNumbers = [String: [Double]]

    /// 模型名 → dayKey → [0]=请求数 [1]=token [2]=积分 [3]=缓存读 [4]=输出
    typealias ModelNumbers = [String: [String: [Double]]]

    /// 单线程使用（scan 内），所以静态 formatter 是安全的
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// 只有含 `"usage"` 的行才需要 JSON 解析（`"rawUsage"` 也包含它）
    private static let marker: [UInt8] = Array("\"usage\"".utf8)

    struct FileCacheEntry: Sendable {
        var size: Int64
        var mtime: Double
        var days: DayNumbers
        var models: ModelNumbers = [:]
    }

    struct ScanResult: Sendable {
        var generatedAt: Date
        var fileCount: Int
        var hitCount: Int
        var parsedFiles: Int
        var reusedFiles: Int
        var days: [UsageBucket]
        var creditDays: [UsageBucket]
        var modelDays: ModelNumbers
        var files: [String: FileCacheEntry]
    }

    static func transcriptFiles() -> [URL] {
        var files: [URL] = []
        guard let en = FileManager.default.enumerator(
            at: SessionPaths.projects,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        for case let url as URL in en where url.pathExtension == "jsonl" {
            files.append(url)
        }
        return files
    }

    static func transcriptCount() -> Int { transcriptFiles().count }

    /// 文件指纹（增量缓存的判据）
    private static func fingerprint(_ url: URL) -> (size: Int64, mtime: Double)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    /// 全量扫描（带增量复用）。重活，务必在后台线程调用。
    static func scan(
        cached: [String: FileCacheEntry] = [:],
        progress: ScanProgress? = nil
    ) -> ScanResult {
        let files = transcriptFiles()
        var newFiles: [String: FileCacheEntry] = [:]
        var tokenDays: DayNumbers = [:]
        var creditDays: DayNumbers = [:]
        var modelDays: ModelNumbers = [:]
        var hitCount = 0
        var parsed = 0
        var reused = 0

        var sizes: [Int64] = []
        sizes.reserveCapacity(files.count)
        var allBytes: Int64 = 0
        for file in files {
            let size = fingerprint(file)?.size ?? 0
            sizes.append(size)
            allBytes += size
        }

        var doneBytes: Int64 = 0
        for (index, file) in files.enumerated() {
            if progress?.isCancelled == true {
                return ScanResult(
                    generatedAt: Date(), fileCount: files.count, hitCount: hitCount,
                    parsedFiles: parsed, reusedFiles: reused,
                    days: [], creditDays: [], modelDays: [:], files: [:]
                )
            }
            let path = file.path
            let prints = fingerprint(file)
            var entry: FileCacheEntry?
            var entryHits = 0

            if let prints, let old = cached[path],
               old.size == prints.size, abs(old.mtime - prints.mtime) < 0.001 {
                // 未变动 → 直接复用上次的逐日小计
                entry = old
                entryHits = Int(old.days.values.reduce(0) { $0 + $1[0] })
                reused += 1
            } else if let prints, let parsedResult = parse(file: file) {
                entry = FileCacheEntry(
                    size: prints.size, mtime: prints.mtime,
                    days: parsedResult.days, models: parsedResult.models
                )
                entryHits = parsedResult.hits
                parsed += 1
            }

            if let entry {
                hitCount += entryHits
                newFiles[path] = entry
                merge(entry.days, into: &tokenDays)
                merge(entry.days, into: &creditDays, creditOnly: true)
                merge(entry.models, into: &modelDays)
            }

            doneBytes += sizes[index]
            progress?.update(done: index + 1, total: files.count, reused: reused,
                             parsed: parsed, bytes: doneBytes, allBytes: allBytes)
        }

        return ScanResult(
            generatedAt: Date(),
            fileCount: files.count,
            hitCount: hitCount,
            parsedFiles: parsed,
            reusedFiles: reused,
            days: buckets(from: tokenDays, credit: false),
            creditDays: buckets(from: creditDays, credit: true),
            modelDays: modelDays,
            files: newFiles
        )
    }

    private static func merge(_ source: DayNumbers, into target: inout DayNumbers, creditOnly: Bool = false) {
        for (key, row) in source {
            var acc = target[key] ?? [0, 0, 0, 0, 0, 0, 0]
            if creditOnly {
                acc[0] += row[0]
                acc[6] += row[6]
            } else {
                for i in 0..<7 { acc[i] += row[i] }
            }
            target[key] = acc
        }
    }

    /// 按模型合并：[0]=请求数 [1]=token [2]=积分 [3]=缓存读 [4]=输出
    private static func merge(_ source: ModelNumbers, into target: inout ModelNumbers) {
        for (model, days) in source {
            for (key, row) in days {
                var acc = target[model]?[key] ?? [0, 0, 0, 0, 0]
                for i in 0..<5 where i < row.count { acc[i] += row[i] }
                target[model, default: [:]][key] = acc
            }
        }
    }

    private static func buckets(from days: DayNumbers, credit: Bool) -> [UsageBucket] {
        days.map { key, row in
            var bucket = UsageBucket(key: key)
            bucket.requests = Int(row[0])
            if credit {
                bucket.credit = row[6]
                bucket.total = row[6]
            } else {
                bucket.input = row[1]
                bucket.output = row[2]
                bucket.total = row[3]
                bucket.cacheRead = row[4]
                bucket.reasoning = row[5]
            }
            return bucket
        }
        .sorted { $0.key < $1.key }
    }

    /// 单文件解析：内存映射 + memchr 找换行 + 只有命中标记的行才 JSON 解析
    private static func parse(file: URL) -> (days: DayNumbers, models: ModelNumbers, hits: Int)? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        var days: DayNumbers = [:]
        var models: ModelNumbers = [:]
        var hits = 0

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var cursor = 0
            while cursor < count {
                let start = base + cursor
                let remaining = count - cursor
                let lineLength: Int
                if let newline = memchr(start, 0x0A, remaining) {
                    lineLength = UnsafeRawPointer(newline) - UnsafeRawPointer(start)
                } else {
                    lineLength = remaining
                }

                if lineLength > 24, containsMarker(start, lineLength) {
                    let lineData = Data(bytes: start, count: lineLength)
                    if let object = try? JSONSerialization.jsonObject(with: lineData),
                       let dict = object as? [String: Any],
                       let ts = JSONPath.int(dict["timestamp"]), ts > 0,
                       let numbers = numbers(from: dict) {
                        let key = dayFormatter.string(from: Date(timeIntervalSince1970: Double(ts) / 1_000))
                        var row = days[key] ?? [0, 0, 0, 0, 0, 0, 0]
                        row[0] += 1
                        row[1] += numbers.input
                        row[2] += numbers.output
                        row[3] += numbers.total
                        row[4] += numbers.cache
                        row[5] += numbers.reason
                        row[6] += numbers.credit
                        days[key] = row

                        let model = modelName(from: dict)
                        var mrow = models[model]?[key] ?? [0, 0, 0, 0, 0]
                        mrow[0] += 1
                        mrow[1] += numbers.total
                        mrow[2] += numbers.credit
                        mrow[3] += numbers.cache
                        mrow[4] += numbers.output
                        models[model, default: [:]][key] = mrow

                        hits += 1
                    }
                }
                cursor += lineLength + 1
            }
        }
        return (days, models, hits)
    }

    /// 模型名：providerData.model → providerData.requestModelName → message.model → 未知
    private static func modelName(from dict: [String: Any]) -> String {
        let provider = dict["providerData"] as? [String: Any]
        let message = dict["message"] as? [String: Any]
        if let name = provider?["model"] as? String, !name.isEmpty { return name }
        if let name = provider?["requestModelName"] as? String, !name.isEmpty { return name }
        if let name = message?["model"] as? String, !name.isEmpty { return name }
        return "未知模型"
    }

    /// 在 [start, start+length) 里找 `"usage"`，不分配内存
    @inline(__always)
    private static func containsMarker(_ start: UnsafePointer<UInt8>, _ length: Int) -> Bool {
        let pattern = marker
        let patternCount = pattern.count
        guard length >= patternCount else { return false }
        let limit = length - patternCount
        var index = 0
        while index <= limit {
            if start[index] == 0x22 {
                var offset = 1
                while offset < patternCount, start[index + offset] == pattern[offset] { offset += 1 }
                if offset == patternCount { return true }
            }
            index += 1
        }
        return false
    }

    private struct Numbers {
        var input: Double = 0
        var output: Double = 0
        var total: Double = 0
        var cache: Double = 0
        var reason: Double = 0
        var credit: Double = 0
    }

    /// token 优先取 message.usage（snake_case），缺了才退回 providerData.usage（camelCase）——
    /// 两者同值，**绝不可同时累加**。推理 token 与积分只有 providerData 里有，单独补。
    private static func numbers(from dict: [String: Any]) -> Numbers? {
        let provider = dict["providerData"] as? [String: Any]
        let providerUsage = provider?["usage"] as? [String: Any]
        let rawUsage = provider?["rawUsage"] as? [String: Any]

        var n = Numbers()

        if let message = dict["message"] as? [String: Any],
           let usage = message["usage"] as? [String: Any] {
            n.input = count(usage["input_tokens"])
            n.output = count(usage["output_tokens"])
            n.total = usage["total_tokens"] != nil ? count(usage["total_tokens"]) : n.input + n.output
            n.cache = count(usage["cache_read_input_tokens"])
            n.reason = providerUsage.map { detail($0["outputTokensDetails"], "reasoning_tokens") } ?? 0
        } else if let usage = providerUsage {
            n.input = count(usage["inputTokens"])
            n.output = count(usage["outputTokens"])
            n.total = usage["totalTokens"] != nil ? count(usage["totalTokens"]) : n.input + n.output
            n.cache = detail(usage["inputTokensDetails"], "cached_tokens")
            n.reason = detail(usage["outputTokensDetails"], "reasoning_tokens")
        } else {
            return nil
        }

        if let rawUsage, let credit = JSONPath.double(rawUsage["credit"]) {
            n.credit = credit
        }
        return n
    }

    private static func count(_ value: Any?) -> Double { JSONPath.double(value) ?? 0 }

    /// inputTokensDetails[].cached_tokens / outputTokensDetails[].reasoning_tokens
    private static func detail(_ value: Any?, _ key: String) -> Double {
        guard let rows = value as? [[String: Any]] else { return 0 }
        return rows.reduce(0) { $0 + count($1[key]) }
    }

    // MARK: 时间 key（用量页按天分桶，范围由 ViewModel 控制）

    static func todayKey() -> String { dayFormatter.string(from: Date()) }
}

// MARK: - 快照与逐文件缓存的持久化

enum UsageScanStore {
    /// 只写 SpaceMover 自己的目录，不碰 WorkBuddy 的数据
    static var url: URL { BenefitStore.directory.appendingPathComponent("token_usage.json") }

    /// 缓存格式版本。loadSnapshot / loadFileCache / save 三处必须一致 —— 收口成常量，免得升版本时漏改一处
    private static let schemaVersion = 4
    /// 写入方平台标记（Mac 版固定 darwin，与 Go 版的 runtime.GOOS 取名一致）
    private static let platformTag = "darwin"

    /// 平台闸门：缓存是 SpaceMover 的私有格式，两端（Mac / Windows）schema 不兼容。
    /// 若文件被别的平台的实现写过（platform 存在但不等于本机），整包作废、强制全量重扫 ——
    /// 宁可慢一次，也不要静默复用一份口径不同的数据。
    /// 字段缺失视为升级前本机写入的缓存，放行，以保住增量复用。
    private static func platformMatches(_ dict: [String: Any]) -> Bool {
        guard let platform = dict["platform"] as? String else { return true }
        return platform == platformTag
    }

    static func loadSnapshot() -> UsageSnapshot? {
        let dict = BenefitStore.readDictionary(url)
        // 版本不匹配（如 v3 的模型行没有缓存读/输出）→ 视为无缓存，强制全量重扫
        guard Int(JSONPath.int(dict["version"]) ?? 0) == schemaVersion else { return nil }
        guard platformMatches(dict) else { return nil }
        guard let generated = JSONPath.int(dict["generatedAt"]), generated > 0 else { return nil }
        return UsageSnapshot(
            generatedAt: Date(timeIntervalSince1970: Double(generated) / 1_000),
            fileCount: Int(JSONPath.int(dict["fileCount"]) ?? 0),
            hitCount: Int(JSONPath.int(dict["hitCount"]) ?? 0),
            parsedFiles: Int(JSONPath.int(dict["parsedFiles"]) ?? 0),
            reusedFiles: Int(JSONPath.int(dict["reusedFiles"]) ?? 0),
            days: buckets(fromRows: dict["days"] as? [[String: Any]]),
            creditDays: buckets(fromRows: dict["creditDays"] as? [[String: Any]]),
            modelDays: modelDays(fromRaw: dict["modelDays"])
        )
    }

    /// 持久化格式：{ 模型名: [ {key, requests, tokens, credit, cacheRead, output}, … ] }
    private static func modelDays(fromRaw raw: Any?) -> UsageScan.ModelNumbers {
        guard let outer = raw as? [String: Any] else { return [:] }
        var out: UsageScan.ModelNumbers = [:]
        for (model, rowsAny) in outer {
            guard let rows = rowsAny as? [[String: Any]] else { continue }
            var days: [String: [Double]] = [:]
            for row in rows {
                guard let key = row["key"] as? String else { continue }
                days[key] = [
                    JSONPath.double(row["requests"]) ?? 0,
                    JSONPath.double(row["tokens"]) ?? 0,
                    JSONPath.double(row["credit"]) ?? 0,
                    JSONPath.double(row["cacheRead"]) ?? 0,
                    JSONPath.double(row["output"]) ?? 0,
                ]
            }
            out[model] = days
        }
        return out
    }

    private static func rawModelDays(_ modelDays: UsageScan.ModelNumbers) -> [String: Any] {
        var out: [String: Any] = [:]
        for (model, days) in modelDays {
            out[model] = days.map { key, row in
                [
                    "key": key,
                    "requests": row.count > 0 ? row[0] : 0,
                    "tokens": row.count > 1 ? row[1] : 0,
                    "credit": row.count > 2 ? row[2] : 0,
                    "cacheRead": row.count > 3 ? row[3] : 0,
                    "output": row.count > 4 ? row[4] : 0,
                ]
            }
            .sorted { ($0["key"] as? String ?? "") < ($1["key"] as? String ?? "") }
        }
        return out
    }

    static func loadFileCache() -> [String: UsageScan.FileCacheEntry] {
        let dict = BenefitStore.readDictionary(url)
        // ⚠️ 版本闸门：格式版本不一致时必须整包作废，否则旧条目会按新格式缺槽复用
        guard Int(JSONPath.int(dict["version"]) ?? 0) == schemaVersion else { return [:] }
        // ⚠️ 平台闸门：被别的平台的实现写过的缓存，schema 不兼容，整包作废
        guard platformMatches(dict) else { return [:] }
        guard let raw = dict["files"] as? [String: Any] else { return [:] }
        var out: [String: UsageScan.FileCacheEntry] = [:]
        out.reserveCapacity(raw.count)
        for (path, value) in raw {
            guard let row = value as? [String: Any] else { continue }
            let size = JSONPath.int(row["size"]) ?? 0
            let mtime = JSONPath.double(row["mtime"]) ?? 0
            var days: UsageScan.DayNumbers = [:]
            if let rawDays = row["days"] as? [String: Any] {
                for (key, numbers) in rawDays {
                    guard let list = numbers as? [Any] else { continue }
                    let doubles = list.map { JSONPath.double($0) ?? 0 }
                    if doubles.count >= 7 { days[key] = Array(doubles.prefix(7)) }
                }
            }
            var models: UsageScan.ModelNumbers = [:]
            if let rawModels = row["models"] as? [String: Any] {
                for (model, rawModelDays) in rawModels {
                    guard let rawEntries = rawModelDays as? [String: Any] else { continue }
                    var entries: [String: [Double]] = [:]
                    for (key, numbers) in rawEntries {
                        guard let list = numbers as? [Any] else { continue }
                        let doubles = list.map { JSONPath.double($0) ?? 0 }
                        if doubles.count >= 5 { entries[key] = Array(doubles.prefix(5)) }
                    }
                    models[model] = entries
                }
            }
            out[path] = UsageScan.FileCacheEntry(size: size, mtime: mtime, days: days, models: models)
        }
        return out
    }

    static func save(_ snapshot: UsageSnapshot, files: [String: UsageScan.FileCacheEntry]) {
        var fileRows: [String: Any] = [:]
        fileRows.reserveCapacity(files.count)
        for (path, entry) in files {
            var modelRows: [String: Any] = [:]
            for (model, entries) in entry.models { modelRows[model] = entries }
            fileRows[path] = [
                "size": entry.size,
                "mtime": entry.mtime,
                "days": entry.days,
                "models": modelRows,
            ]
        }
        BenefitStore.write([
            "version": schemaVersion,
            "platform": platformTag,
            "generatedAt": Int64(snapshot.generatedAt.timeIntervalSince1970 * 1_000),
            "fileCount": snapshot.fileCount,
            "hitCount": snapshot.hitCount,
            "parsedFiles": snapshot.parsedFiles,
            "reusedFiles": snapshot.reusedFiles,
            "days": rows(from: snapshot.days),
            "creditDays": rows(from: snapshot.creditDays),
            "modelDays": rawModelDays(snapshot.modelDays),
            "files": fileRows,
        ], to: url)
    }

    private static func rows(from buckets: [UsageBucket]) -> [[String: Any]] {
        buckets.map { bucket in
            [
                "key": bucket.key,
                "requests": bucket.requests,
                "input": bucket.input,
                "output": bucket.output,
                "total": bucket.total,
                "cacheRead": bucket.cacheRead,
                "reasoning": bucket.reasoning,
                "credit": bucket.credit,
            ]
        }
    }

    private static func buckets(fromRows rows: [[String: Any]]?) -> [UsageBucket] {
        (rows ?? []).compactMap { row in
            guard let key = row["key"] as? String else { return nil }
            var bucket = UsageBucket(key: key)
            bucket.requests = Int(JSONPath.int(row["requests"]) ?? 0)
            bucket.input = JSONPath.double(row["input"]) ?? 0
            bucket.output = JSONPath.double(row["output"]) ?? 0
            bucket.total = JSONPath.double(row["total"]) ?? 0
            bucket.cacheRead = JSONPath.double(row["cacheRead"]) ?? 0
            bucket.reasoning = JSONPath.double(row["reasoning"]) ?? 0
            bucket.credit = JSONPath.double(row["credit"]) ?? 0
            return bucket
        }
        .sorted { $0.key < $1.key }
    }
}
