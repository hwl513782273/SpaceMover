//  BenefitStore.swift — 福利功能的本地持久化
//  全部落在 SpaceMover 自己的目录 ~/.workbuddy/SpaceMover/，不碰 WorkBuddy 的数据。
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

enum BenefitStore {
    static var directory: URL {
        SessionPaths.workBuddyRoot.appendingPathComponent("SpaceMover", isDirectory: true)
    }

    /// 积分快照（各账号最近一次查询结果，供离线展示 / 汇总）
    static var creditSnapshotURL: URL { directory.appendingPathComponent("credit_snapshots.json") }
    /// 签到日志（30 天 / 500 条）
    static var checkinLogURL: URL { directory.appendingPathComponent("checkin_logs.json") }
    /// 旅行缓存（仅当天，会被跨天覆盖）
    static var travelCacheURL: URL { directory.appendingPathComponent("travel_cache.json") }
    /// 旅行日志（append-only 历史，30 天 / 500 条）
    static var travelLogURL: URL { directory.appendingPathComponent("travel_logs.json") }
    /// 自动签到 / 自动旅行的开关与参数
    static var autoConfigURL: URL { directory.appendingPathComponent("auto_benefits.json") }
    /// 刷新得到的 token（只存这里，不回写 WorkBuddy 身份文件）
    static var tokenCacheURL: URL { directory.appendingPathComponent("token_cache.json") }

    // MARK: 通用读写

    static func readDictionary(_ url: URL) -> [String: Any] {
        guard
            let data = try? Data(contentsOf: url),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    static func readArray(_ url: URL) -> [[String: Any]] {
        guard
            let data = try? Data(contentsOf: url),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return obj
    }

    @discardableResult
    static func write(_ object: Any, to url: URL) -> Bool {
        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    // MARK: 跨平台键名归一（2026-09-14）

    // 背景：Windows 版早期把日志字段写成了 accountID / atMS / rewardCredit，而 Mac 侧读的是
    // accountId / ts / reward，键名对不上 —— checkin_logs.json 里 25 条记录在 Mac 上一条都读不出来。
    // 约定：双端契约一律以 Mac 命名为准；读侧宽容（旧键名也认），写回前折叠成新键名（幂等、无损）。

    /// 读取：按候选顺序取第一个存在的键（新键名在前）
    static func field(_ row: [String: Any], _ keys: [String]) -> Any? {
        for key in keys where row[key] != nil { return row[key] }
        return nil
    }

    /// 写回前把旧键名折叠成新键名。新键名已存在时不覆盖（新数据优先），旧键名一律移除。
    static func normalizeLogRow(_ row: [String: Any]) -> [String: Any] {
        var out = row
        let renames = [("accountID", "accountId"), ("atMS", "ts"), ("rewardCredit", "reward")]
        for (legacy, current) in renames {
            guard let value = out.removeValue(forKey: legacy) else { continue }
            if out[current] == nil { out[current] = value }
        }
        return out
    }

    // MARK: 自动开关

    struct AutoConfig {
        var autoCheckin = false
        var autoTravel = false
        /// 积分自动刷新（2026-09-14 用户拍板：默认开、每 10 分钟）
        var autoRefreshCredits = true
        var refreshIntervalMinutes = 10
        /// 签到/旅行每天几点自动执行（0–23，默认 9 点；错过时间开机后补跑）
        var dailyHour = 9
        /// 最近一次自动签到/旅行的日期（YYYY-MM-DD，防同日重复跑）
        var lastCheckinDay: String?
        var lastTravelDay: String?

        static func load() -> AutoConfig {
            let dict = readDictionary(autoConfigURL)
            var config = AutoConfig()
            config.autoCheckin = JSONPath.bool(dict["autoCheckin"]) ?? false
            config.autoTravel = JSONPath.bool(dict["autoTravel"]) ?? false
            if dict["autoRefreshCredits"] != nil {
                config.autoRefreshCredits = JSONPath.bool(dict["autoRefreshCredits"]) ?? true
            }
            if let v = JSONPath.int(dict["refreshIntervalMinutes"]), v >= 1, v <= 1440 {
                config.refreshIntervalMinutes = Int(v)
            }
            if let v = JSONPath.int(dict["dailyHour"]), v >= 0, v <= 23 {
                config.dailyHour = Int(v)
            }
            config.lastCheckinDay = dict["lastCheckinDay"] as? String
            config.lastTravelDay = dict["lastTravelDay"] as? String
            return config
        }

        func save() {
            write([
                "autoCheckin": autoCheckin,
                "autoTravel": autoTravel,
                "autoRefreshCredits": autoRefreshCredits,
                "refreshIntervalMinutes": refreshIntervalMinutes,
                "dailyHour": dailyHour,
                "lastCheckinDay": lastCheckinDay as Any?,
                "lastTravelDay": lastTravelDay as Any?,
            ], to: autoConfigURL)
        }

        static func todayKey(_ date: Date = Date()) -> String {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        }

        /// 今天是否该跑每日任务（已到设定小时且今天没跑过）
        func dueForDaily(hour: Int, lastDay: String?, now: Date = Date()) -> Bool {
            guard lastDay != AutoConfig.todayKey(now) else { return false }
            return Calendar.current.component(.hour, from: now) >= hour
        }
    }

    // MARK: 签到日志

    static let checkinLogKeepDays = 30
    static let checkinLogMaxRecords = 500

    static func checkinLogs() -> [CheckinOutcome] {
        readArray(checkinLogURL).compactMap { row in
            guard
                let accountID = JSONPath.string(field(row, ["accountId", "accountID"])),
                let raw = row["result"] as? String,
                let result = CheckinOutcome.Result(rawValue: raw),
                let ts = JSONPath.int(field(row, ["ts", "atMS"]))
            else { return nil }
            return CheckinOutcome(
                accountID: accountID,
                accountName: (row["accountName"] as? String) ?? accountID,
                result: result,
                message: row["message"] as? String,
                at: Date(timeIntervalSince1970: Double(ts) / 1_000)
            )
        }
        .sorted { $0.at > $1.at }
    }

    /// 只记录「真正提交过签到请求」的结果（already 分支由调用方决定是否记录）
    static func appendCheckinLog(_ outcome: CheckinOutcome) {
        var rows = readArray(checkinLogURL)
        var row: [String: Any] = [
            "ts": Int64(outcome.at.timeIntervalSince1970 * 1_000),
            "accountId": outcome.accountID,
            "accountName": outcome.accountName,
            "result": outcome.result.rawValue,
        ]
        if let message = outcome.message { row["message"] = message }
        rows.append(row)

        rows = trimmed(rows, keepDays: checkinLogKeepDays, maxRecords: checkinLogMaxRecords)
        write(rows, to: checkinLogURL)
    }

    /// 日志修剪：先按天数丢弃过期条目，再截断到最大条数（签到 / 旅行共用）
    private static func trimmed(_ rows: [[String: Any]], keepDays: Int, maxRecords: Int) -> [[String: Any]] {
        let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86_400)
        var kept = rows.filter { row in
            guard let ts = JSONPath.int(row["ts"]) else { return true }
            return Date(timeIntervalSince1970: Double(ts) / 1_000) >= cutoff
        }
        if kept.count > maxRecords {
            kept = Array(kept.suffix(maxRecords))
        }
        return kept
    }

    // MARK: 旅行日志

    static let travelLogKeepDays = 30
    static let travelLogMaxRecords = 500

    /// 倒序（最新在前）
    static func travelLogs() -> [TravelLogEntry] {
        readArray(travelLogURL).compactMap { row in
            guard
                let accountID = JSONPath.string(field(row, ["accountId", "accountID"])),
                let rawAction = row["action"] as? String,
                let action = TravelCycleResult.Action(rawValue: rawAction),
                let ts = JSONPath.int(field(row, ["ts", "atMS"]))
            else { return nil }
            var entry = TravelLogEntry(
                accountID: accountID,
                accountName: (row["accountName"] as? String) ?? accountID,
                action: action,
                state: TravelStatus.State(raw: row["state"] as? String),
                at: Date(timeIntervalSince1970: Double(ts) / 1_000)
            )
            entry.rewardCredit = JSONPath.double(field(row, ["reward", "rewardCredit"]))
            entry.claimed = JSONPath.bool(row["claimed"]) ?? false
            entry.skip = row["skip"] as? String
            entry.message = row["message"] as? String
            return entry
        }
        .sorted { $0.at > $1.at }
    }

    /// 只记录「有意义的动作」：真实派发 / 领奖，以及非稳态的跳过。
    /// 稳态（行进中 traveling、今日已派 daily-limit）不写，否则自动轮询会把日志刷满。
    static func appendTravelLog(_ entry: TravelLogEntry) {
        var rows = readArray(travelLogURL)
        var row: [String: Any] = [
            "ts": Int64(entry.at.timeIntervalSince1970 * 1_000),
            "accountId": entry.accountID,
            "accountName": entry.accountName,
            "action": entry.action.rawValue,
            "state": entry.state.rawValue,
            "claimed": entry.claimed,
        ]
        if let reward = entry.rewardCredit { row["reward"] = reward }
        if let skip = entry.skip, !skip.isEmpty { row["skip"] = skip }
        if let message = entry.message, !message.isEmpty { row["message"] = message }
        rows.append(row)
        rows = trimmed(rows, keepDays: travelLogKeepDays, maxRecords: travelLogMaxRecords)
        write(rows, to: travelLogURL)
    }

    // MARK: 旅行缓存

    struct TravelCache {
        var date: String = ""
        var results: [String: [String: Any]] = [:]

        static func todayKey() -> String {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            return f.string(from: Date())
        }

        static func load() -> TravelCache {
            let dict = readDictionary(travelCacheURL)
            var cache = TravelCache()
            cache.date = (dict["date"] as? String) ?? ""
            cache.results = (dict["results"] as? [String: [String: Any]]) ?? [:]
            return cache
        }

        func save() {
            write(["date": date, "results": results], to: travelCacheURL)
        }
    }

    // MARK: 积分快照

    static func creditSnapshots() -> [String: AccountCredit] {
        let raw = readDictionary(creditSnapshotURL)
        var out: [String: AccountCredit] = [:]
        for (uid, value) in raw {
            guard let dict = value as? [String: Any] else { continue }
            out[uid] = decodeCredit(dict, uid: uid)
        }
        return out
    }

    static func saveCreditSnapshots(_ credits: [String: AccountCredit]) {
        var out: [String: Any] = [:]
        for (uid, credit) in credits where credit.isOK {
            out[uid] = encodeCredit(credit)
        }
        write(out, to: creditSnapshotURL)
    }

    private static func encodeCredit(_ credit: AccountCredit) -> [String: Any] {
        var dict: [String: Any] = [
            "nickname": credit.nickname,
            "totalCapacity": credit.totalCapacity,
            "totalRemaining": credit.totalRemaining,
            "expiringSoonRemaining": credit.expiringSoonRemaining,
            "expiredRemaining": credit.expiredRemaining,
        ]
        if let at = credit.soonestExpireAt { dict["soonestExpireAt"] = at.timeIntervalSince1970 * 1_000 }
        if let at = credit.updatedAt { dict["updatedAt"] = at.timeIntervalSince1970 * 1_000 }
        dict["resources"] = credit.resources.map { resource -> [String: Any] in
            var row: [String: Any] = [
                "name": resource.packageName,
                "code": resource.packageCode,
                "total": resource.total,
                "remaining": resource.remaining,
                "used": resource.used,
            ]
            if let at = resource.expireAt { row["expireAt"] = at.timeIntervalSince1970 * 1_000 }
            return row
        }
        return dict
    }

    private static func decodeCredit(_ dict: [String: Any], uid: String) -> AccountCredit {
        var credit = AccountCredit(
            id: uid,
            nickname: (dict["nickname"] as? String) ?? String(uid.prefix(12))
        )
        credit.totalCapacity = JSONPath.double(dict["totalCapacity"]) ?? 0
        credit.totalRemaining = JSONPath.double(dict["totalRemaining"]) ?? 0
        credit.expiringSoonRemaining = JSONPath.double(dict["expiringSoonRemaining"]) ?? 0
        credit.expiredRemaining = JSONPath.double(dict["expiredRemaining"]) ?? 0
        credit.soonestExpireAt = JSONPath.date(dict["soonestExpireAt"])
        credit.updatedAt = JSONPath.date(dict["updatedAt"])
        credit.resources = ((dict["resources"] as? [[String: Any]]) ?? []).compactMap { row in
            let code = (row["code"] as? String) ?? ""
            let expireAt = JSONPath.date(row["expireAt"])
            let stamp = expireAt.map { String(Int($0.timeIntervalSince1970)) } ?? "none"
            return CreditResource(
                id: "\(code)|\(stamp)",
                packageCode: code,
                packageName: (row["name"] as? String) ?? code,
                total: JSONPath.double(row["total"]) ?? 0,
                remaining: JSONPath.double(row["remaining"]) ?? 0,
                used: JSONPath.double(row["used"]) ?? 0,
                expireAt: expireAt,
                isSummaryOnly: false
            )
        }
        return credit
    }
}
