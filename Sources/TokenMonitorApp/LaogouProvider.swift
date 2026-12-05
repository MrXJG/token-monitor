import Foundation

struct LaogouProvider: UsageProvider {
    let baseURL: URL
    let session: URLSession
    private var gateway: CBCGatewayProvider { CBCGatewayProvider(baseURL: baseURL, session: session) }

    var manifest: ProviderManifest {
        let isDefault = baseURL.absoluteString == "https://api.laogou.org"
        return ProviderManifest(id: isDefault ? "laogou" : "laogou:\(baseURL.absoluteString)",
                                name: isDefault ? "老狗 API" : baseURL.host!,
                                capabilities: [.balance, .usageTrend, .requestDetails, .cacheUsage, .modelBreakdown, .groupRates],
                                supportedAuthMethods: [.webLogin, .apiKey])
    }

    init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    static func endpoint(for address: String) throws -> URL {
        guard var components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "v1", "key-usage", "login", "dashboard", "api/v1"].contains(components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        else { throw ProviderError.invalidURL }
        components.scheme = "https"
        components.host = host.lowercased()
        components.path = ""
        guard let url = components.url else { throw ProviderError.invalidURL }
        return url
    }

    func capabilities(for session: AuthSession) -> ProviderCapabilities {
        session.method == .apiKey ? [.balance, .usageSummary, .usageTrend] : manifest.capabilities
    }

    func authenticate(_ method: AuthMethod, secret: String, username: String?) async throws -> AuthSession {
        let token = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw ProviderError.unauthenticated }
        switch method {
        case .webLogin:
            let refreshToken = username?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = AuthSession(token: token, expiresAt: nil, method: .webLogin,
                                        refreshToken: refreshToken?.isEmpty == false ? refreshToken : nil)
            _ = try await gateway.fetchOverview(session: candidate)
            return candidate
        case .apiKey:
            _ = try await fetchUsage(token: token, days: 1)
            return AuthSession(token: token, expiresAt: nil, method: .apiKey)
        case .password:
            throw ProviderError.unsupported("老狗 API 开启了人机验证，请使用网页登录或 API Key")
        }
    }

    func renewSession(_ old: AuthSession) async throws -> AuthSession {
        guard old.method == .webLogin else { throw ProviderError.unauthenticated }
        var renewed = try await gateway.renewSession(old)
        renewed.method = .webLogin
        return renewed
    }

    func fetchOverview(session: AuthSession) async throws -> UsageOverview {
        if session.method == .webLogin {
            return try await gateway.fetchOverview(session: session)
        }
        let response = try await fetchUsage(token: session.token, days: 1)
        let today = response.usage?.today
        let total = response.usage?.total
        let isQuota = response.balance == nil
        let available = response.balance ?? response.remaining.flatMap { $0 >= 0 ? $0 : nil }
        return UsageOverview(
            availableBalance: available, balance: response.balance, frozenBalance: nil,
            usedBalance: nil, totalUncoveredAmount: nil,
            requestCount: total?.requests ?? 0, todayRequests: today?.requests ?? 0,
            totalTokens: total?.totalTokens ?? 0, inputTokens: today?.inputTokens ?? 0,
            outputTokens: today?.outputTokens ?? 0, cacheReadTokens: today?.cacheReadTokens ?? 0,
            cacheWriteTokens: today?.cacheCreationTokens, reasoningTokens: 0,
            cost: total?.actualCost, todayCost: today?.actualCost, averageFirstTokenTimeMs: nil,
            averageResponseTimeMs: response.usage?.averageDurationMs, apiKeyCount: 0,
            updatedAt: Date(), cacheReadIncludedInInput: false, balanceIsQuota: isQuota,
            hasUsageSummary: response.usage != nil
        )
    }

    func fetchTrend(session: AuthSession, days: Int) async throws -> [UsageBucket] {
        guard days > 0 else { return [] }
        if session.method == .webLogin {
            return try await gateway.fetchTrend(session: session, days: days)
        }
        let response = try await fetchUsage(token: session.token, days: days)
        let formatter = Self.dayFormatter
        return try (response.dailyUsage ?? []).map { item in
            guard let date = formatter.date(from: item.date) else {
                throw ProviderError.decoding("老狗日用量日期格式无效")
            }
            return UsageBucket(id: item.date, date: date, requestCount: item.requests,
                               inputTokens: item.inputTokens, outputTokens: item.outputTokens,
                               totalTokens: item.inputTokens + item.outputTokens + item.cacheReadTokens + item.cacheWriteTokens,
                               cacheReadTokens: item.cacheReadTokens, cacheWriteTokens: item.cacheWriteTokens,
                               cost: item.actualCost ?? item.cost)
        }
    }

    func fetchGroupRates(session: AuthSession) async throws -> [GroupRate] {
        guard session.method == .webLogin else { return [] }
        return try await gateway.fetchGroupRates(session: session)
    }

    func fetchRecentUsage(session: AuthSession, query: UsageQuery) async throws -> UsagePage {
        guard session.method == .webLogin else { return UsagePage(records: [], total: 0) }
        return try await gateway.fetchRecentUsage(session: session, query: query)
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func fetchUsage(token: String, days: Int) async throws -> KeyUsage {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/v1/usage"
        let formatter = Self.dayFormatter
        let today = formatter.string(from: Date())
        components.queryItems = [
            URLQueryItem(name: "days", value: String(days)),
            URLQueryItem(name: "timezone", value: "Asia/Shanghai"),
            URLQueryItem(name: "start_date", value: today),
            URLQueryItem(name: "end_date", value: today)
        ]
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.server("没有收到有效响应") }
        switch http.statusCode {
        case 401: throw ProviderError.unauthenticated
        case 429: throw ProviderError.rateLimited(retryAfter: http.retryAfterSeconds())
        case 200..<300: break
        default: throw ProviderError.server("老狗用量接口返回 HTTP \(http.statusCode)")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result: KeyUsage
        do {
            result = try decoder.decode(KeyUsage.self, from: data)
        } catch {
            throw ProviderError.decoding("无法读取老狗用量响应：\(error.localizedDescription)")
        }
        guard result.isValid else { throw ProviderError.unauthenticated }
        return result
    }
}

private struct KeyUsage: Decodable {
    let isValid: Bool
    let balance: Decimal?
    let remaining: Decimal?
    let usage: Totals?
    let dailyUsage: [DailyUsage]?

    struct Totals: Decodable {
        let today: Counts
        let total: Counts
        let averageDurationMs: Double?
    }

    struct Counts: Decodable {
        let requests: Int
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheCreationTokens: Int
        let totalTokens: Int
        let actualCost: Decimal?
    }

    struct DailyUsage: Decodable {
        let date: String
        let requests: Int
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let actualCost: Decimal?
        let cost: Decimal?
    }
}
