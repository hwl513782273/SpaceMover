//  BenefitsService.swift — 积分 / 签到 / 旅行 三个业务服务 + 跨账号汇总
//  契约见 文档/福利功能接口契约.md
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

// MARK: - 积分

enum CreditService {
    // 字段候选（官方同一语义有多个名字，按序取第一个存在的）
    private static let totalKeys = [
        "CycleCapacitySizePrecise", "CycleCapacitySize", "CycleTotalCapacity",
        "CapacitySizePrecise", "CapacitySize",
        "SlicePeriodCapacitySizePrecise", "SlicePeriodCapacitySize",
    ]
    private static let remainKeys = [
        "CycleCapacityRemainPrecise", "CycleCapacityRemain", "CycleRemainCapacity",
        "CapacityRemainPrecise", "CapacityRemain",
        "SlicePeriodCapacityRemainPrecise", "SlicePeriodCapacityRemain",
    ]
    private static let usedKeys = [
        "CycleCapacityUsedPrecise", "CycleCapacityUsed", "CycleUsedCapacity",
        "CapacityUsedPrecise", "CapacityUsed",
        "SlicePeriodCapacityUsedPrecise", "SlicePeriodCapacityUsed",
    ]
    private static let expireKeys = ["DeductionEndTime", "ExpiredTime", "CycleEndTime", "PackageEndTime"]
    private static let nameKeys = ["PackageName", "packageName", "Name", "PackageCode", "packageCode"]
    private static let codeKeys = ["PackageCode", "packageCode", "Code"]

    private static let containerPaths: [[String]] = [
        ["Accounts"], ["accounts"], ["Packages"], ["packages"],
        ["data", "Accounts"], ["data", "accounts"],
        ["data", "Packages"], ["data", "packages"],
        ["data", "data", "Accounts"], ["data", "data", "accounts"],
        ["data", "data", "Packages"], ["data", "data", "packages"],
        ["Response", "Data", "Accounts"], ["Response", "Data", "Packages"],
        ["data", "Response", "Data", "Accounts"], ["data", "Response", "Data", "Packages"],
        ["data", "data", "Response", "Data", "Accounts"],
        ["data", "data", "Response", "Data", "Packages"],
    ]

    private static func doubleField(_ dict: [String: Any], _ keys: [String]) -> Double? {
        for key in keys {
            if let value = dict[key], let number = JSONPath.double(value) { return number }
        }
        return nil
    }

    private static func stringField(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = JSONPath.string(dict[key]) { return value }
        }
        return nil
    }

    private static func dateField(_ dict: [String: Any], _ keys: [String]) -> Date? {
        for key in keys {
            if let value = dict[key], let date = JSONPath.date(value) { return date }
        }
        return nil
    }

    private static func rows(from envelope: APIEnvelope) -> [[String: Any]] {
        for root in [envelope.data, envelope.raw] {
            for path in containerPaths {
                if let array = JSONPath.array(JSONPath.value(root, path)) {
                    return array.compactMap { $0 as? [String: Any] }
                }
            }
            if let array = JSONPath.array(root) { return array.compactMap { $0 as? [String: Any] } }
            if let dict = JSONPath.dict(root), doubleField(dict, remainKeys) != nil { return [dict] }
        }
        return []
    }

    private static func requests() -> [BenefitAPI.Request] {
        [
            BenefitAPI.Request(path: "/billing/meter/get-user-resource-summary", body: [:], fingerprint: .credits),
            BenefitAPI.Request(
                path: "/billing/meter/get-user-resource-paid-packages",
                body: ["PageNumber": 1, "PageSize": 200, "Status": [0, 3], "NeedRenewInfo": true],
                fingerprint: .credits
            ),
            BenefitAPI.Request(
                path: "/billing/meter/get-user-resource-free-packages",
                body: [
                    "PageNumber": 1, "PageSize": 200, "Status": [0, 3],
                    "SlicePeriodStartTime": todayStart(), "SlicePeriodEndTime": todayEnd(),
                ],
                fingerprint: .credits
            ),
            BenefitAPI.Request(
                path: "/v2/billing/meter/get-user-resource",
                body: [
                    "PageNumber": 1, "PageSize": 100, "ProductCode": "p_tcaca",
                    "Status": [0, 3],
                    "PackageEndTimeRangeBegin": ISO8601DateFormatter().string(from: Date()),
                    "PackageEndTimeRangeEnd": ISO8601DateFormatter().string(
                        from: Date().addingTimeInterval(86_400 * 365 * 101)
                    ),
                ],
                fingerprint: .credits
            ),
        ]
    }

    private static func todayStart() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 00:00:00"
        return f.string(from: Date())
    }

    private static func todayEnd() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 23:59:59"
        return f.string(from: Date())
    }

    /// 一揽子上所有候选接口（含旧回退接口）
    private static func collect(_ credentials: APICredentials) async -> (envelopes: [APIEnvelope], errors: [String]) {
        var envelopes: [APIEnvelope] = []
        var errors: [String] = []
        for request in requests() {
            do { envelopes.append(try await BenefitAPI.send(request, credentials: credentials)) }
            catch { errors.append(error.localizedDescription) }
        }
        return (envelopes, errors)
    }

    static func fetch(_ credentials: APICredentials) async -> AccountCredit {
        var credit = AccountCredit(id: credentials.userID, nickname: credentials.nickname)
        credit.updatedAt = Date()

        var (envelopes, errors) = await collect(credentials)
        if envelopes.isEmpty {
            // 官网会偶发限流/超时（实测 4 账号连续查询时出现过），短退避重试一次
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            (envelopes, errors) = await collect(credentials)
        }
        guard !envelopes.isEmpty else {
            credit.error = errors.first ?? "积分查询失败。"
            return credit
        }

        var detailByCode: [String: [CreditResource]] = [:]
        var summaryByCode: [String: CreditResource] = [:]

        for envelope in envelopes {
            for dict in rows(from: envelope) {
                let code = stringField(dict, codeKeys) ?? ""
                guard !code.isEmpty || doubleField(dict, remainKeys) != nil else { continue }
                let total = doubleField(dict, totalKeys) ?? 0
                let remaining = doubleField(dict, remainKeys) ?? 0
                let used = doubleField(dict, usedKeys) ?? max(total - remaining, 0)
                let expireAt = dateField(dict, expireKeys)
                let name = stringField(dict, nameKeys) ?? code
                let stamp = expireAt.map { String(Int($0.timeIntervalSince1970)) } ?? "summary"
                let resource = CreditResource(
                    id: "\(code)|\(stamp)",
                    packageCode: code,
                    packageName: name,
                    total: total,
                    remaining: remaining,
                    used: used,
                    expireAt: expireAt,
                    isSummaryOnly: expireAt == nil
                )
                if expireAt != nil {
                    detailByCode[code, default: []].append(resource)
                } else if let existing = summaryByCode[code] {
                    if remaining > existing.remaining { summaryByCode[code] = resource }
                } else {
                    summaryByCode[code] = resource
                }
            }
        }

        var merged: [CreditResource] = []
        for (_, list) in detailByCode { merged.append(contentsOf: list) }
        for (code, resource) in summaryByCode where detailByCode[code] == nil {
            merged.append(resource)
        }
        // 同一 code + 同一到期时间可能来自多个接口，去重
        var seen = Set<String>()
        merged = merged.filter { seen.insert($0.id).inserted }

        guard !merged.isEmpty else {
            credit.error = errors.first ?? "接口没有返回任何积分资源。"
            return credit
        }

        credit.resources = merged
        credit.totalCapacity = merged.reduce(0) { $0 + $1.total }
        credit.totalRemaining = merged.reduce(0) { $0 + $1.remaining }
        credit.expiredRemaining = merged.filter { $0.isExpired }.reduce(0) { $0 + $1.remaining }
        credit.expiringSoonRemaining = merged.filter { $0.isExpiringSoon }.reduce(0) { $0 + $1.remaining }
        credit.soonestExpireAt = merged.filter { $0.remaining > 0 }.compactMap { $0.expireAt }.min()
        return credit
    }
}

// MARK: - 跨账号汇总

enum CreditSummaryBuilder {
    static func make(
        credits: [String: AccountCredit],
        expectedAccountIDs: [String],
        nickname: (String) -> String
    ) -> CreditSummary {
        var summary = CreditSummary()
        for uid in expectedAccountIDs {
            guard let credit = credits[uid] else {
                summary.missingCount += 1
                continue
            }
            guard credit.isOK else {
                summary.failedCount += 1
                continue
            }
            summary.accountCount += 1
            summary.totalRemaining += credit.totalRemaining

            guard let urgent = credit.urgentExpireAt else { continue }
            if summary.soonestExpireAt == nil || urgent < summary.soonestExpireAt! {
                summary.soonestExpireAt = urgent
                summary.soonestAccountID = uid
                summary.soonestAccountName = credit.nickname.isEmpty ? nickname(uid) : credit.nickname
                // 最先到期的那（几）个积分包：按到期时间取同一批，剩余求和，并记下包名
                let packs = credit.resources
                    .filter { $0.remaining > 0 && ($0.expireAt ?? .distantFuture) >= urgent }
                    .sorted { ($0.expireAt ?? .distantFuture) < ($1.expireAt ?? .distantFuture) }
                summary.soonestRemaining = packs.reduce(0) { $0 + $1.remaining }
                summary.soonestPackName = packs.first?.packageName
            }
        }
        return summary
    }
}

// MARK: - 签到

enum CheckinService {
    private static let statusPaths = [
        "/v2/billing/meter/checkin-activity-status",
        "/v2/billing/meter/checkin-status",
    ]

    static func alreadyCheckedIn(_ credentials: APICredentials) async -> Bool {
        for path in statusPaths {
            do {
                let envelope = try await BenefitAPI.send(
                    BenefitAPI.Request(path: path, body: [:]), credentials: credentials
                )
                guard envelope.isSuccess else { continue }
                if let value = JSONPath.bool(
                    JSONPath.first(envelope.data, ["today_checked_in", "todayCheckedIn"])
                ) {
                    return value
                }
            } catch {
                continue
            }
        }
        return false
    }

    /// 完整跑一次签到：先查状态，未签才提交
    static func run(_ credentials: APICredentials) async -> CheckinOutcome {
        let outcome = await attempt(credentials)
        // 只有真正提交过请求的结果才落日志（already 由 attempt 内部区分：状态判定得到的 already 也记录，便于看历史）
        BenefitStore.appendCheckinLog(outcome)
        return outcome
    }

    private static func attempt(_ credentials: APICredentials) async -> CheckinOutcome {
        let name = credentials.nickname
        func outcome(_ result: CheckinOutcome.Result, _ message: String?) -> CheckinOutcome {
            CheckinOutcome(
                accountID: credentials.userID, accountName: name,
                result: result, message: message, at: Date()
            )
        }

        if await alreadyCheckedIn(credentials) {
            return outcome(.already, "今日已签到")
        }

        do {
            let envelope = try await BenefitAPI.send(
                BenefitAPI.Request(path: "/v2/billing/meter/daily-checkin", body: [:]),
                credentials: credentials
            )
            if envelope.isSuccess { return outcome(.success, nil) }

            let text = envelope.errorText
            let lower = text.lowercased()
            if text.contains("已签到") || lower.contains("repeat") || lower.contains("already") {
                return outcome(.already, text)
            }
            return outcome(.error, text)
        } catch {
            return outcome(.error, error.localizedDescription)
        }
    }
}

// MARK: - 旅行（派猫猫）

enum TravelService {
    private static let prefix = "/activity/growth/buddy/travel"

    private static func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) -> BenefitAPI.Request {
        BenefitAPI.Request(path: path, method: method, body: body, fingerprint: .travel)
    }

    static func config(_ credentials: APICredentials) async throws -> [TravelLocation] {
        let envelope = try await BenefitAPI.send(request("\(prefix)/config"), credentials: credentials)
        let list = JSONPath.array(JSONPath.firstPath(envelope.data, [[
            "locations"],
        ])) ?? []
        return list.compactMap { item in
            guard let dict = item as? [String: Any], let id = JSONPath.int(dict["id"]) else { return nil }
            return TravelLocation(id: id, name: (dict["name"] as? String) ?? "地点 \(id)")
        }
    }

    static func status(_ credentials: APICredentials) async throws -> TravelStatus {
        let envelope = try await BenefitAPI.send(request("\(prefix)/status"), credentials: credentials)
        let data = envelope.data
        var status = TravelStatus()
        status.state = TravelStatus.State(raw: JSONPath.string(JSONPath.first(data, ["state", "State"])))
        status.locationName = JSONPath.string(
            JSONPath.value(JSONPath.dict(JSONPath.first(data, ["location", "Location"])), ["name"])
        )
        status.departAt = JSONPath.date(JSONPath.first(data, ["depart_at", "departAt"]))
        status.arriveAt = JSONPath.date(JSONPath.first(data, ["arrive_at", "arriveAt"]))
        status.dailyLimitReached = JSONPath.bool(
            JSONPath.first(data, ["daily_limit_reached", "dailyLimitReached"])
        ) ?? false
        status.recordID = JSONPath.int(JSONPath.first(data, ["record_id", "recordId"])) ?? 0
        status.rewardCredit = JSONPath.double(JSONPath.first(data, ["reward_credit", "rewardCredit"]))
        return status
    }

    @discardableResult
    static func depart(_ credentials: APICredentials, locationID: Int64) async throws -> APIEnvelope {
        try await BenefitAPI.send(
            request("\(prefix)/depart", method: "POST", body: ["location_id": locationID]),
            credentials: credentials
        )
    }

    @discardableResult
    static func claim(_ credentials: APICredentials, recordID: Int64) async throws -> APIEnvelope {
        let body: [String: Any] = recordID > 0 ? ["record_id": recordID] : [:]
        return try await BenefitAPI.send(
            request("\(prefix)/claim", method: "POST", body: body), credentials: credentials
        )
    }

    /// 可重试的跳过原因：当日不标记完成，后续轮次继续试
    private static let retryableSkips = Set([
        "error", "config-error", "no-location", "location-unavailable", "status-error",
    ])

    static func isRetryableSkip(_ skip: String?) -> Bool {
        guard let skip else { return false }
        return retryableSkips.contains(skip)
    }

    /// 跑一轮：判断该派发 / 该领奖 / 该等待
    static func runCycle(_ credentials: APICredentials) async -> TravelCycleResult {
        let name = credentials.nickname
        func result(
            _ action: TravelCycleResult.Action,
            _ state: TravelStatus.State,
            skip: String? = nil,
            message: String? = nil,
            reward: Double? = nil,
            claimed: Bool = false
        ) -> TravelCycleResult {
            TravelCycleResult(
                accountID: credentials.userID, accountName: name, action: action,
                state: state, rewardCredit: reward, claimed: claimed, skip: skip, message: message
            )
        }

        do {
            let status = try await Self.status(credentials)

            switch status.state {
            case .arrived:
                let envelope = try await claim(credentials, recordID: status.recordID)
                let reward = JSONPath.double(JSONPath.first(envelope.data, ["reward_credit", "rewardCredit"]))
                    ?? status.rewardCredit
                return result(.claim, status.state, reward: reward, claimed: true)

            case .traveling:
                return result(.wait, status.state, message: status.locationName)

            case .idle:
                if status.dailyLimitReached {
                    return result(.skip, status.state, skip: "daily-limit", message: "今日已派发", claimed: true)
                }
                let locations = try await config(credentials)
                guard let location = locations.first else {
                    return result(.skip, status.state, skip: "no-location", message: "没有可用的旅行地点")
                }
                do {
                    let envelope = try await depart(credentials, locationID: location.id)
                    if envelope.isSuccess {
                        return result(.depart, .traveling, message: location.name)
                    }
                    let text = envelope.errorText
                    if text.lowercased().contains("no active buddy") {
                        return result(.skip, status.state, skip: "no-buddy", message: text)
                    }
                    return result(.skip, status.state, skip: "error", message: text)
                } catch BenefitAPIError.badStatus(let code) where code == 429 {
                    // 限流不能当成「今日已派」
                    return result(.skip, status.state, skip: "error", message: "请求过于频繁（429），稍后重试")
                }

            case .unknown:
                return result(.skip, status.state, skip: "status-error", message: "拿不到旅行状态")
            }
        } catch {
            return result(.skip, .unknown, skip: "error", message: error.localizedDescription)
        }
    }
}
