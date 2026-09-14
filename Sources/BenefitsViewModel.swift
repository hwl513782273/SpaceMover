//  BenefitsViewModel.swift — 福利功能的状态与动作（积分 / 签到 / 旅行 + 汇总）
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation
import Combine

@MainActor
final class BenefitsViewModel: ObservableObject {
    /// uid → 最近一次积分结果
    @Published var credits: [String: AccountCredit] = [:]
    @Published var summary = CreditSummary()
    @Published var checkinOutcomes: [String: CheckinOutcome] = [:]
    @Published var travelOutcomes: [String: TravelCycleResult] = [:]
    @Published var checkinLogs: [CheckinOutcome] = []
    @Published var travelLogs: [TravelLogEntry] = []
    @Published var autoConfig = BenefitStore.AutoConfig()
    @Published var busy = false
    @Published var busyText: String?
    /// 成功/信息类提示（顶部提示条，自动消失）
    @Published var note: String?
    /// 失败类提示（顶部提示条，自动消失）
    @Published var problem: String?
    @Published var lastRefresh: Date?

    private var accounts: [AccountInfo] = []
    private var book = CredentialBook()
    private var timers: [Timer] = []
    private var noteTask: Task<Void, Never>?

    /// 每日任务调度器的巡检间隔（轻量，只做时间判断）
    private static let dailyCheckInterval: TimeInterval = 300

    init() {
        reloadFromDisk()
    }

    // MARK: 与账号列表同步

    /// 由账号屏在数据刷新后调用，把最新的账号列表接进来
    func syncAccounts(_ list: [AccountInfo]) {
        let changed = list.map(\.id).sorted() != accounts.map(\.id).sorted()
        accounts = list
        book = CredentialBook()
        if changed { recomputeSummary() }
    }

    var credentialsCount: Int { book.all.count }

    func hasCredentials(for userID: String) -> Bool {
        book.credentials(for: userID) != nil
    }

    /// 本机没有凭据、查不到积分的账号（UI 要显式说明，不能假装是 0）
    var accountsWithoutCredentials: [AccountInfo] {
        let known = Set(book.userIDs)
        return accounts.filter { !known.contains($0.id) }
    }

    // MARK: 载入与提示

    func reloadFromDisk() {
        credits = BenefitStore.creditSnapshots()
        autoConfig = BenefitStore.AutoConfig.load()
        checkinLogs = BenefitStore.checkinLogs()
        travelLogs = BenefitStore.travelLogs()
        // 重启后「更新于」应取快照里最新的那个时间，而不是留空
        lastRefresh = credits.values.compactMap(\.updatedAt).max()
        recomputeSummary()
        restartTimers()
    }

    private func recomputeSummary() {
        summary = CreditSummaryBuilder.make(
            credits: credits,
            expectedAccountIDs: accounts.map(\.id),
            nickname: { uid in accounts.first { $0.id == uid }?.nickname ?? String(uid.prefix(12)) }
        )
        summary.missingCount = max(summary.missingCount, accountsWithoutCredentials.count)
    }

    private func flashNote(_ text: String) {
        note = text
        noteTask?.cancel()
        noteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.note == text { self?.note = nil }
        }
    }

    // MARK: 积分

    func refreshCredits(silent: Bool = false) async {
        guard !busy else { return }
        busy = true
        if !silent { busyText = "正在查询积分…" }
        defer { busy = false; busyText = nil }

        let targets = book.all
        guard !targets.isEmpty else {
            problem = "本机没有可用于查询的登录凭据。"
            reloadFromDisk()
            return
        }

        var results: [String: AccountCredit] = [:]
        var failures: [String] = []
        for (index, credentials) in targets.enumerated() {
            let name = accounts.first { $0.id == credentials.userID }?.nickname ?? credentials.nickname
            if !silent { busyText = "正在查询积分 \(index + 1)/\(targets.count) · \(name)" }
            let credit = await CreditService.fetch(credentials)
            results[credentials.userID] = credit
            if let error = credit.error { failures.append("\(name)：\(error)") }
            // 官网对连续请求较敏感，留一点间隔
            if index < targets.count - 1 {
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }

        // 失败的账号保留旧快照，避免把已有数据抹掉
        var merged = BenefitStore.creditSnapshots()
        for (uid, credit) in results where credit.isOK { merged[uid] = credit }
        credits = merged
        BenefitStore.saveCreditSnapshots(merged)
        lastRefresh = Date()
        recomputeSummary()
        busyText = nil

        if failures.isEmpty {
            if !silent { flashNote("积分已更新（\(results.count) 个账号）。") }
        } else {
            problem = "有 \(failures.count) 个账号查询失败：\(failures.prefix(2).joined(separator: "；"))"
        }
    }

    // MARK: 签到

    func checkInAll(silent: Bool = false) async {
        guard !busy else { return }
        busy = true
        if !silent { busyText = "正在签到…" }
        defer { busy = false; busyText = nil }

        let targets = book.all
        guard !targets.isEmpty else {
            problem = "本机没有可用于签到的登录凭据。"
            return
        }

        var succeeded = 0, already = 0
        var failures: [String] = []
        for (index, credentials) in targets.enumerated() {
            let name = accounts.first { $0.id == credentials.userID }?.nickname ?? credentials.nickname
            if !silent { busyText = "正在签到 \(index + 1)/\(targets.count) · \(name)" }
            let outcome = await CheckinService.run(credentials)
            checkinOutcomes[credentials.userID] = outcome
            switch outcome.result {
            case .success: succeeded += 1
            case .already: already += 1
            case .error, .skipped: failures.append("\(name)：\(outcome.message ?? "失败")")
            }
            if index < targets.count - 1 { try? await Task.sleep(nanoseconds: 800_000_000) }
        }

        checkinLogs = BenefitStore.checkinLogs()
        if failures.isEmpty {
            flashNote("签到完成：新签 \(succeeded) 个，已签 \(already) 个。")
        } else {
            problem = "签到有 \(failures.count) 个失败：\(failures.prefix(2).joined(separator: "；"))"
        }
    }

    func checkinOutcome(for uid: String) -> CheckinOutcome? { checkinOutcomes[uid] }

    // MARK: 旅行

    func runTravelAll(silent: Bool = false) async {
        guard !busy else { return }
        busy = true
        if !silent { busyText = "正在处理旅行…" }
        defer { busy = false; busyText = nil }

        let targets = book.all
        guard !targets.isEmpty else {
            problem = "本机没有可用于旅行的登录凭据。"
            return
        }

        var cache = BenefitStore.TravelCache.load()
        cache.date = BenefitStore.TravelCache.todayKey()

        var departed = 0, claimed = 0, rewards: Double = 0
        var failures: [String] = []
        for (index, credentials) in targets.enumerated() {
            let name = accounts.first { $0.id == credentials.userID }?.nickname ?? credentials.nickname
            if !silent { busyText = "正在处理旅行 \(index + 1)/\(targets.count) · \(name)" }
            let result = await TravelService.runCycle(credentials)
            travelOutcomes[credentials.userID] = result
            if shouldLogTravel(result) {
                BenefitStore.appendTravelLog(
                    TravelLogEntry(
                        accountID: result.accountID,
                        accountName: name,
                        action: result.action,
                        state: result.state,
                        rewardCredit: result.rewardCredit,
                        claimed: result.claimed,
                        skip: result.skip,
                        message: result.message,
                        at: Date()
                    )
                )
            }
            if result.action == .depart { departed += 1 }
            if result.claimed, let reward = result.rewardCredit, reward > 0 {
                claimed += 1
                rewards += reward
            }
            if result.action == .skip, result.skip != "daily-limit", result.skip != "no-buddy" {
                failures.append("\(name)：\(result.message ?? result.skip ?? "失败")")
            }
            cache.results[credentials.userID] = [
                "state": result.state.rawValue,
                "action": result.action.rawValue,
                "skip": result.skip ?? "",
                "message": result.message ?? "",
                "reward": result.rewardCredit ?? 0,
                "claimed": result.claimed,
                "at": Date().timeIntervalSince1970 * 1_000,
            ]
            if index < targets.count - 1 { try? await Task.sleep(nanoseconds: 800_000_000) }
        }
        cache.save()
        travelLogs = BenefitStore.travelLogs()

        var parts: [String] = []
        if departed > 0 { parts.append("派发 \(departed) 个") }
        if claimed > 0 { parts.append("领到奖励 \(claimed) 个（\(String(format: "%.2f", rewards)) 积分）") }
        if parts.isEmpty { parts.append("暂无需要处理的动作") }
        if failures.isEmpty {
            flashNote("旅行：" + parts.joined(separator: "，"))
        } else {
            problem = "旅行有 \(failures.count) 个失败：\(failures.prefix(2).joined(separator: "；"))"
        }
    }

    func travelOutcome(for uid: String) -> TravelCycleResult? { travelOutcomes[uid] }

    /// 稳态不入日志（行进中 / 今日已派），否则自动轮询会把日志刷满
    private func shouldLogTravel(_ result: TravelCycleResult) -> Bool {
        switch result.action {
        case .depart, .claim: return true
        case .wait: return false
        case .skip: return result.skip != "daily-limit"
        }
    }

    // MARK: 自动开关

    func setAutoCheckin(_ on: Bool) {
        autoConfig.autoCheckin = on
        if on {
            // 开启即跑一轮，并把今天标记为已跑，避免调度器同日重复
            autoConfig.lastCheckinDay = BenefitStore.AutoConfig.todayKey()
        }
        autoConfig.save()
        restartTimers()
        if on {
            flashNote("已开启自动签到（每天 \(autoConfig.dailyHour) 点，错过时间会在开机后补跑）。")
            Task { await checkInAll(silent: true) }
        } else {
            flashNote("已关闭自动签到。")
        }
    }

    func setAutoTravel(_ on: Bool) {
        autoConfig.autoTravel = on
        if on {
            autoConfig.lastTravelDay = BenefitStore.AutoConfig.todayKey()
        }
        autoConfig.save()
        restartTimers()
        if on {
            flashNote("已开启自动旅行（每天 \(autoConfig.dailyHour) 点，错过时间会在开机后补跑）。")
            Task { await runTravelAll(silent: true) }
        } else {
            flashNote("已关闭自动旅行。")
        }
    }

    func setAutoRefreshCredits(_ on: Bool) {
        autoConfig.autoRefreshCredits = on
        autoConfig.save()
        restartTimers()
        flashNote(on ? "已开启积分自动刷新（每 \(autoConfig.refreshIntervalMinutes) 分钟）。" : "已关闭积分自动刷新。")
    }

    func setDailyHour(_ hour: Int) {
        autoConfig.dailyHour = max(0, min(23, hour))
        autoConfig.save()
        flashNote("签到 / 旅行已改为每天 \(autoConfig.dailyHour) 点自动执行。")
    }

    func setRefreshInterval(minutes: Int) {
        autoConfig.refreshIntervalMinutes = max(1, min(1440, minutes))
        autoConfig.save()
        restartTimers()
        flashNote("积分自动刷新已改为每 \(autoConfig.refreshIntervalMinutes) 分钟。")
    }

    private func restartTimers() {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        // 积分自动刷新：默认开，每 N 分钟一轮（静默，不打扰）
        if autoConfig.autoRefreshCredits {
            let interval = TimeInterval(max(1, autoConfig.refreshIntervalMinutes)) * 60
            timers.append(Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { await self?.refreshCredits(silent: true) }
            })
        }
        // 签到 / 旅行：每天「dailyHour」点执行一次；巡检器每 5 分钟看一眼，
        // 错过设定时间（没开机）则在启动后补跑；当天已跑过不再重复
        if autoConfig.autoCheckin || autoConfig.autoTravel {
            timers.append(Timer.scheduledTimer(withTimeInterval: Self.dailyCheckInterval, repeats: true) { [weak self] _ in
                self?.runDailySchedule()
            })
            runDailySchedule() // 启动立即补跑一次
        }
    }

    /// 检查今天的签到 / 旅行是否该跑（到了设定小时且今天没跑过）
    private func runDailySchedule() {
        let today = BenefitStore.AutoConfig.todayKey()
        if autoConfig.autoCheckin,
           autoConfig.dueForDaily(hour: autoConfig.dailyHour, lastDay: autoConfig.lastCheckinDay) {
            autoConfig.lastCheckinDay = today
            autoConfig.save()
            Task { await checkInAll(silent: true) }
        }
        if autoConfig.autoTravel,
           autoConfig.dueForDaily(hour: autoConfig.dailyHour, lastDay: autoConfig.lastTravelDay) {
            autoConfig.lastTravelDay = today
            autoConfig.save()
            Task { await runTravelAll(silent: true) }
        }
    }

    deinit {
        timers.forEach { $0.invalidate() }
    }
}
