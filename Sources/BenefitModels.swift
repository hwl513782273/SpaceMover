//  BenefitModels.swift — 福利功能的模型与取值容错工具
//  契约见 文档/福利功能接口契约.md（逐字记录，改动前先回归）
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

// MARK: - JSON 取值容错

/// 官方响应字段名不稳定（同一语义有多个候选），统一走这里按候选顺序取第一个有效值
enum JSONPath {
    /// 按 ["data","account","uid"] 逐层取
    static func value(_ root: Any?, _ path: [String]) -> Any? {
        var current: Any? = root
        for key in path {
            guard let dict = current as? [String: Any] else { return nil }
            current = dict[key]
        }
        return current
    }

    /// 在 root 这一层，从多个候选键里取第一个非 nil
    static func first(_ root: Any?, _ keys: [String]) -> Any? {
        guard let dict = root as? [String: Any] else { return nil }
        for key in keys {
            if let v = dict[key], !(v is NSNull) { return v }
        }
        return nil
    }

    /// 在多个候选路径里取第一个有效值：paths 形如 [["data","Accounts"], ["data","accounts"]]
    static func firstPath(_ root: Any?, _ paths: [[String]]) -> Any? {
        for path in paths {
            if let v = value(root, path), !(v is NSNull) { return v }
        }
        return nil
    }

    static func int(_ value: Any?) -> Int64? {
        switch value {
        case let n as Int: return Int64(n)
        case let n as Int64: return n
        case let n as NSNumber: return n.int64Value
        case let s as String: return Int64(Double(s) ?? 0)
        case let d as Double: return Int64(d)
        default: return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let d as Double: return d
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s.isEmpty ? nil : s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["true", "1", "yes"].contains(s.lowercased())
        default: return nil
        }
    }

    static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    static func array(_ value: Any?) -> [Any]? { value as? [Any] }

    /// 时间字段解析：兼容 秒/毫秒时间戳、RFC3339、若干日期字符串
    static func date(_ value: Any?) -> Date? {
        if let n = double(value) {
            guard n > 0 else { return nil }
            let seconds = n < 1e10 ? n : n / 1_000   // < 1e10 视为秒
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = string(value) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: text) { return d }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            formatter.dateFormat = pattern
            if let d = formatter.date(from: text) { return d }
        }
        return nil
    }
}

// MARK: - 响应信封

struct APIEnvelope {
    let raw: [String: Any]

    var code: Int64? { JSONPath.int(JSONPath.first(raw, ["code", "Code", "ret", "errcode"])) }
    var message: String? {
        JSONPath.string(JSONPath.first(raw, ["message", "msg", "Message", "Msg", "error"]))
            ?? JSONPath.string(JSONPath.value(JSONPath.dict(raw["data"]), ["message", "msg"]))
    }
    var data: Any? { raw["data"] ?? raw["Data"] }
    var isSuccess: Bool {
        guard let code else { return false }
        return code == 0 || code == 200
    }
    /// WAF 客户端指纹拦截码：属于硬失败，不触发 token 刷新
    var isWAFBlocked: Bool { code == 10085 }

    /// 展示用失败原因，截断 160 字
    var errorText: String {
        let text = message ?? "code=\(code.map(String.init) ?? "?")"
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }
}

// MARK: - 积分

struct CreditResource: Identifiable, Hashable, Sendable {
    let id: String              // packageCode + 到期时间（同一包可有多条）
    let packageCode: String
    let packageName: String
    let total: Double
    let remaining: Double
    let used: Double
    let expireAt: Date?
    let isSummaryOnly: Bool

    var isExpired: Bool {
        guard let expireAt else { return false }
        return expireAt <= Date()
    }

    var daysUntilExpire: Int? {
        guard let expireAt else { return nil }
        return Calendar.current.dateComponents([.day], from: Date(), to: expireAt).day
    }

    var isExpiringSoon: Bool {
        guard let expireAt, remaining > 0 else { return false }
        let interval = expireAt.timeIntervalSinceNow
        return interval > 0 && interval <= Double(BenefitThresholds.expiringSoonDays) * 86_400
    }

    /// 进度条比例：已用 / 总量
    var usedRatio: Double {
        guard total > 0 else { return 0 }
        return min(max(used / total, 0), 1)
    }
}

enum BenefitThresholds {
    /// 几天内到期算「即将过期」并高亮
    static let expiringSoonDays = 7
}

struct AccountCredit: Identifiable, Sendable {
    let id: String              // userID
    let nickname: String
    var totalCapacity: Double = 0
    var totalRemaining: Double = 0
    var expiringSoonRemaining: Double = 0
    var expiredRemaining: Double = 0
    var soonestExpireAt: Date?
    var resources: [CreditResource] = []
    var error: String?
    var updatedAt: Date?

    var isOK: Bool { error == nil }

    /// 紧迫到期时间：先看 7 天内到期的剩余资源，再回退到全部资源的最早到期
    var urgentExpireAt: Date? {
        let soon = resources
            .filter { $0.remaining > 0 && $0.isExpiringSoon && $0.expireAt != nil }
            .compactMap { $0.expireAt }
            .min()
        return soon ?? soonestExpireAt
    }

    /// 排除掉已过期、剩余为 0 的包，供 UI 列表展示
    var visibleResources: [CreditResource] {
        resources
            .filter { $0.remaining > 0 }
            .sorted { ($0.expireAt ?? .distantFuture) < ($1.expireAt ?? .distantFuture) }
    }
}

/// 跨账号汇总
struct CreditSummary: Sendable {
    var totalRemaining: Double = 0
    var accountCount: Int = 0        // 统计进去的账号数
    var missingCount: Int = 0        // 本机无凭据、查不到的账号数
    var failedCount: Int = 0         // 查询失败的账号数
    var soonestAccountID: String?
    var soonestAccountName: String?
    var soonestExpireAt: Date?
    var soonestRemaining: Double = 0
    var soonestPackName: String?
}

// MARK: - 签到

struct CheckinOutcome: Sendable {
    enum Result: String, Sendable { case success, already, error, skipped }
    let accountID: String
    let accountName: String
    let result: Result
    let message: String?
    let at: Date
}

// MARK: - 旅行

struct TravelLocation: Identifiable, Hashable, Sendable {
    let id: Int64
    let name: String
}

struct TravelStatus: Sendable {
    enum State: String, Sendable {
        case idle, traveling, arrived, unknown
        init(raw: String?) {
            self = State(rawValue: (raw ?? "").lowercased()) ?? .unknown
        }
    }
    var state: State = .unknown
    var locationName: String?
    var departAt: Date?
    var arriveAt: Date?
    var dailyLimitReached = false
    var recordID: Int64 = 0
    var rewardCredit: Double?
}

struct TravelCycleResult: Sendable {
    enum Action: String, Sendable { case depart, claim, wait, skip }
    let accountID: String
    let accountName: String
    let action: Action
    let state: TravelStatus.State
    var rewardCredit: Double?
    var claimed = false
    var skip: String?
    var message: String?
}

// MARK: - 日志

/// 旅行日志条目（append-only 历史，供账号页最下方展示）
struct TravelLogEntry: Sendable {
    let accountID: String
    let accountName: String
    let action: TravelCycleResult.Action
    let state: TravelStatus.State
    var rewardCredit: Double?
    var claimed = false
    var skip: String?
    var message: String?
    let at: Date

    /// 短标签：已派发 / 已领奖 / 行进中 / 各失败态
    var title: String {
        switch action {
        case .depart: return "已派发"
        case .claim: return "已领奖"
        case .wait: return "行进中"
        case .skip:
            switch skip {
            case "daily-limit": return "今日已派"
            case "no-buddy": return "无猫猫可派"
            case "no-location": return "无可用地点"
            case "config-error": return "配置获取失败"
            case "location-unavailable": return "地点不可用"
            case "status-error": return "状态查询失败"
            case "error": return "请求失败"
            default: return "跳过"
            }
        }
    }

    /// 是否为「该关注的问题」，UI 用橙色标出（今日已派 / 无猫猫 属正常态，不标）
    var isProblem: Bool {
        guard action == .skip else { return false }
        return !(skip == "daily-limit" || skip == "no-buddy")
    }
}
