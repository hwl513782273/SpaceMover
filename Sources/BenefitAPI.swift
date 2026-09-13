//  BenefitAPI.swift — 福利接口网络层：凭据解析 / 官网指纹头 / POST JSON / 401 刷新
//  契约见 文档/福利功能接口契约.md
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation

// MARK: - 凭据

struct APICredentials: Sendable, Equatable {
    var userID: String
    var nickname: String
    var accessToken: String
    var refreshToken: String?
    var domain: String
    var enterpriseID: String?
    var expiringAt: Date?
    var sourceFile: URL

    /// 实际请求 host 的 origin，用于拼 Origin / Referer
    var origin: String { "https://\(domain)" }

    /// Base 域名必须跟着账号自己的 domain 走
    var baseURL: URL {
        let host = domain.lowercased().contains("workbuddy.cn")
            ? "https://www.workbuddy.cn"
            : "https://www.codebuddy.cn"
        return URL(string: host) ?? URL(string: "https://www.codebuddy.cn")!
    }

    static func load(fromIdentityFile url: URL) -> APICredentials? {
        guard
            let data = try? Data(contentsOf: url),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = obj["account"] as? [String: Any],
            let uid = account["uid"] as? String, !uid.isEmpty,
            let auth = obj["auth"] as? [String: Any],
            let token = auth["accessToken"] as? String, !token.isEmpty
        else { return nil }

        let domain = (auth["domain"] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? "www.codebuddy.cn"
        let enterprise = ((account["enterpriseId"] as? String) ?? (account["enterprise_id"] as? String))
            .flatMap { $0.isEmpty ? nil : $0 }

        return APICredentials(
            userID: uid,
            nickname: (account["nickname"] as? String) ?? String(uid.prefix(12)),
            accessToken: token,
            refreshToken: (auth["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            domain: domain,
            enterpriseID: enterprise,
            expiringAt: JSONPath.date(auth["expiresAt"]),
            sourceFile: url
        )
    }
}

// MARK: - 刷新得到的 token 只缓存在 SpaceMover 自己的目录

enum TokenCache {
    static func overrides() -> [String: [String: Any]] {
        BenefitStore.readDictionary(BenefitStore.tokenCacheURL).compactMapValues { $0 as? [String: Any] }
    }

    static func save(userID: String, accessToken: String, refreshToken: String?, expiresAt: Date?) {
        var all = overrides()
        var row: [String: Any] = [
            "accessToken": accessToken,
            "refreshedAt": Date().timeIntervalSince1970 * 1_000,
        ]
        if let refreshToken { row["refreshToken"] = refreshToken }
        if let expiresAt { row["expiresAt"] = expiresAt.timeIntervalSince1970 * 1_000 }
        all[userID] = row
        BenefitStore.write(all, to: BenefitStore.tokenCacheURL)
    }
}

/// 本机所有可用凭据：auth 目录里的身份快照 + 我们缓存过的刷新结果
struct CredentialBook: Sendable {
    private var entries: [String: APICredentials] = [:]

    init() {
        let overrides = TokenCache.overrides()
        for (uid, identity) in AccountSwitcher.availableIdentities() {
            guard var credentials = APICredentials.load(fromIdentityFile: identity.fileURL) else { continue }
            if let row = overrides[uid] {
                if let token = row["accessToken"] as? String, !token.isEmpty { credentials.accessToken = token }
                if let token = row["refreshToken"] as? String, !token.isEmpty { credentials.refreshToken = token }
                if let at = JSONPath.date(row["expiresAt"]) { credentials.expiringAt = at }
            }
            entries[uid] = credentials
        }
    }

    var all: [APICredentials] { Array(entries.values) }
    var userIDs: [String] { Array(entries.keys) }
    func credentials(for userID: String) -> APICredentials? { entries[userID] }
}

// MARK: - 错误

enum BenefitAPIError: LocalizedError {
    case noCredentials
    case unauthorized(String)
    case wafBlocked
    case badStatus(Int)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .noCredentials:
            return "本机没有该账号的登录凭据，无法查询。"
        case .unauthorized(let why):
            return "登录凭据已失效（\(why)），请先在 WorkBuddy 重新登录该账号。"
        case .wafBlocked:
            return "被官网 WAF 拦截（code 10085），稍后重试即可。"
        case .badStatus(let code):
            return "接口返回 HTTP \(code)。"
        case .transport(let why):
            return why
        }
    }
}

// MARK: - 请求

enum BenefitAPI {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"

    /// 三套请求头指纹：积分接口必须带官网那组，否则被 WAF 挡
    enum Fingerprint { case plain, credits, travel }

    struct Request {
        var path: String
        var method: String = "POST"
        var body: [String: Any]?
        var fingerprint: Fingerprint = .plain
    }

    static func headers(_ credentials: APICredentials, fingerprint: Fingerprint) -> [String: String] {
        var headers: [String: String] = [
            "Authorization": "Bearer \(credentials.accessToken)",
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-User-Id": credentials.userID,
            "X-Domain": credentials.domain,
            "User-Agent": userAgent,
        ]
        if let enterprise = credentials.enterpriseID {
            headers["X-Enterprise-Id"] = enterprise
            headers["X-Tenant-Id"] = enterprise
        }
        switch fingerprint {
        case .plain:
            break
        case .credits:
            headers["X-Client-Platform"] = "web"
            headers["Accept"] = "application/json, text/plain, */*"
            headers["Origin"] = credentials.origin
            headers["Referer"] = "\(credentials.origin)/profile/plans-usage"
        case .travel:
            headers["x-client-platform"] = "web"
            headers["origin"] = credentials.origin
            headers["referer"] = "\(credentials.origin)/profile/growth-center"
        }
        return headers
    }

    /// 发一次请求；401/403 时用 refreshToken 刷新一次再重试
    static func send(_ request: Request, credentials: APICredentials) async throws -> APIEnvelope {
        let (envelope, status) = try await rawSend(request, credentials: credentials)

        if status == 401 || status == 403 {
            guard let refreshed = await TokenRefresher.refresh(credentials) else {
                throw BenefitAPIError.unauthorized(envelope.errorText)
            }
            let (retry, retryStatus) = try await rawSend(request, credentials: refreshed)
            if retryStatus == 401 || retryStatus == 403 {
                throw BenefitAPIError.unauthorized(retry.errorText)
            }
            if retry.isWAFBlocked { throw BenefitAPIError.wafBlocked }
            guard (200..<300).contains(retryStatus) else { throw BenefitAPIError.badStatus(retryStatus) }
            return retry
        }

        if envelope.isWAFBlocked { throw BenefitAPIError.wafBlocked }
        guard (200..<300).contains(status) else { throw BenefitAPIError.badStatus(status) }
        return envelope
    }

    private static func rawSend(_ request: Request, credentials: APICredentials) async throws -> (APIEnvelope, Int) {
        let full = request.path.hasPrefix("http")
            ? request.path
            : "\(credentials.baseURL.absoluteString)\(request.path)"
        guard let url = URL(string: full) else {
            throw BenefitAPIError.transport("接口地址无效：\(full)")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = 20
        for (key, value) in headers(credentials, fingerprint: request.fingerprint) {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if let body = request.body {
            urlRequest.httpBody = try? JSONSerialization.data(withJSONObject: body)
        } else if request.method.uppercased() != "GET" {
            urlRequest.httpBody = Data("{}".utf8)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (APIEnvelope(raw: object), status)
        } catch {
            throw BenefitAPIError.transport("网络请求失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - Token 刷新（带并发防重）

private actor RefreshCoordinator {
    static let shared = RefreshCoordinator()
    private var inFlight = Set<String>()

    func shouldStart(_ userID: String) -> Bool {
        if inFlight.contains(userID) { return false }
        inFlight.insert(userID)
        return true
    }

    func finish(_ userID: String) { inFlight.remove(userID) }
}

enum TokenRefresher {
    /// 用 refreshToken 换新 token。结果只写入 SpaceMover 的缓存，**不回写 WorkBuddy 身份文件**。
    static func refresh(_ credentials: APICredentials) async -> APICredentials? {
        guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty else { return nil }

        guard await RefreshCoordinator.shared.shouldStart(credentials.userID) else {
            // 已有并发刷新在跑，等一会儿直接取缓存结果
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard
                let row = TokenCache.overrides()[credentials.userID],
                let token = row["accessToken"] as? String, !token.isEmpty
            else { return nil }
            var copy = credentials
            copy.accessToken = token
            if let rt = row["refreshToken"] as? String { copy.refreshToken = rt }
            return copy
        }
        defer { Task { await RefreshCoordinator.shared.finish(credentials.userID) } }

        guard let url = URL(string: "https://www.codebuddy.cn/v2/plugin/auth/token/refresh") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(refreshToken, forHTTPHeaderField: "X-Refresh-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(BenefitAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("{}".utf8)

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let envelope = APIEnvelope(raw: object)
            guard envelope.isSuccess else { return nil }
            let node = envelope.data
            guard let token = JSONPath.string(JSONPath.first(node, ["accessToken", "access_token"])) else { return nil }
            let newRefresh = JSONPath.string(JSONPath.first(node, ["refreshToken", "refresh_token"])) ?? refreshToken

            var expires: Date?
            if let raw = JSONPath.first(node, ["expiresAt", "expires_at"]),
               let number = JSONPath.double(raw), number > 1_000_000_000 {
                expires = Date(timeIntervalSince1970: number < 1e10 ? number : number / 1_000)
            } else if let seconds = JSONPath.double(JSONPath.first(node, ["expiresIn", "expires_in"])), seconds > 0 {
                expires = Date().addingTimeInterval(seconds)
            }

            TokenCache.save(
                userID: credentials.userID,
                accessToken: token,
                refreshToken: newRefresh,
                expiresAt: expires
            )
            var updated = credentials
            updated.accessToken = token
            updated.refreshToken = newRefresh
            updated.expiringAt = expires
            return updated
        } catch {
            return nil
        }
    }
}
