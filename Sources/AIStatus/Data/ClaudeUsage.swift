import Foundation

/// Claude 订阅额度：读取 Claude Code 的 OAuth 凭证，请求 Anthropic 的用量接口（只读）
enum ClaudeUsageClient {
    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileEndpoint = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    struct Credentials {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
        let tier: String?
    }

    static func fetch() async throws -> ProviderQuota {
        let creds = try loadCredentials()
        let data = try await fetchRaw(creds)
        let info = await PlanCache.shared.info(for: creds)
        var quota = try parse(data, plan: info?.plan ?? creds.plan.map { planName($0, tier: creds.tier) })
        quota.renewal = info?.renewal
        return quota
    }

    struct PlanInfo {
        let plan: String
        let renewal: Renewal?
    }

    /// 账户接口返回的当前套餐。凭证里的 subscriptionType 是登录时写下的，升级或降级后要重新登录才会变，
    /// 所以以账户接口为准，拿不到再用凭证里的。
    /// 接口不给续费日，只给订阅开始时间（subscription_created_at），按月推算下一次续费
    static func fetchPlan(_ creds: Credentials) async -> PlanInfo? {
        var req = URLRequest(url: profileEndpoint, timeoutInterval: 15)
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let org = json["organization"] as? [String: Any],
              // claude_max / claude_pro / claude_team / claude_enterprise；其他类型（如 API 账户）不认
              let type = (org["organization_type"] as? String)?.lowercased(), type.hasPrefix("claude_")
        else { return nil }
        let renewal: Renewal? = {
            guard org["subscription_status"] as? String == "active",
                  let start = (org["subscription_created_at"] as? String).flatMap(DateParsing.iso8601),
                  let next = Renewal.nextMonthly(from: start)
            else { return nil }
            return Renewal(date: next, estimated: true)
        }()
        // 套餐改名后（Max 20x → Ultra）接口直接给出显示名
        if let name = org["plan_display_name"] as? String, !name.isEmpty { return PlanInfo(plan: name, renewal: renewal) }
        let raw = String(type.dropFirst("claude_".count))
        guard ["max", "pro", "team", "enterprise"].contains(raw) else { return nil }
        return PlanInfo(plan: planName(raw, tier: org["rate_limit_tier"] as? String), renewal: renewal)
    }

    static func loadCredentials() throws -> Credentials {
        let fileURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
        let raw = SecurityCLI.read(service: "Claude Code-credentials")
            ?? (try? String(contentsOf: fileURL, encoding: .utf8))
        guard let raw,
              let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String
        else { throw FetchError.noCredentials(L("本机未登录 Claude Code，登录后自动显示")) }
        return Credentials(
            accessToken: token,
            expiresAt: jsonNumber(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) },
            plan: oauth["subscriptionType"] as? String,
            tier: oauth["rateLimitTier"] as? String
        )
    }

    static func fetchRaw(_ creds: Credentials) async throws -> Data {
        // 不自己刷新令牌：刷新会让 Claude Code 保存的凭证失效。用一下 Claude Code 就会自动续期。
        if let exp = creds.expiresAt, exp < Date() {
            throw FetchError.expired(L("登录凭证已过期，使用一次 Claude Code 后自动恢复"))
        }
        var req = URLRequest(url: endpoint, timeoutInterval: 15)
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw FetchError.unauthorized(L("凭证无效，使用一次 Claude Code 后自动恢复"))
        }
        if status == 429, let http = response as? HTTPURLResponse { throw FetchError.rateLimited(http) }
        guard status == 200 else { throw FetchError.http(status) }
        return data
    }

    static func parse(_ data: Data, plan: String?) throws -> ProviderQuota {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badResponse
        }
        var windows = parseLimits(json)
        // 旧字段：没有 limits 的旧接口，或者 limits 里没有的额度（如未验证的 Ultra 账户临时的 5 小时额度）
        let known: [(key: String, name: QuotaWindow.Name, always: Bool)] = [
            ("five_hour", .fiveHour, true),
            ("seven_day", .weekly, true),
            ("seven_day_opus", .weeklyModel("Opus"), false),
            ("seven_day_sonnet", .weeklyModel("Sonnet"), false),
        ]
        for item in known where !windows.contains(where: { $0.id == item.key }) {
            guard let w = json[item.key] as? [String: Any], let used = jsonNumber(w["utilization"]) else { continue }
            let resets = (w["resets_at"] as? String).flatMap(DateParsing.iso8601)
            // 按模型区分的周额度只在实际使用过（有重置时间）时显示
            if !item.always && resets == nil { continue }
            windows.append(QuotaWindow(id: item.key, name: item.name, usedPercent: used, resetsAt: resets,
                                       weekly: item.key == "seven_day"))
        }
        guard !windows.isEmpty else { throw FetchError.badResponse }
        // 5 小时在前，然后是总的周额度，最后是单个模型的
        let rank = ["five_hour": 0, "seven_day": 1]
        windows.sort { (rank[$0.id] ?? 2) < (rank[$1.id] ?? 2) }
        return ProviderQuota(plan: plan, windows: windows, credits: nil, source: .live, asOf: Date())
    }

    /// 2026 年 10 月起（Max 20x 改名 Ultra、取消 5 小时额度）各项额度放在 limits 里：weekly_all 是所有模型共用的周额度，
    /// weekly_scoped 是某个模型单独的周额度，比如 Fable 最多用掉周额度的一半（比例在 weekly_scoped_shares 里）。
    /// Claude 设置页里也列着还没用过的模型额度，这里一样都显示
    private static func parseLimits(_ json: [String: Any]) -> [QuotaWindow] {
        let limits = json["limits"] as? [[String: Any]] ?? []
        let shares = json["weekly_scoped_shares"] as? [[String: Any]] ?? []
        return limits.enumerated().compactMap { index, limit in
            guard let used = jsonNumber(limit["percent"]) else { return nil }
            let resets = (limit["resets_at"] as? String).flatMap(DateParsing.iso8601)
            let kind = limit["kind"] as? String ?? ""
            let model = ((limit["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
            switch kind {
            case "weekly_all":
                return QuotaWindow(id: "seven_day", name: .weekly, usedPercent: used, resetsAt: resets, weekly: true)
            case "weekly_scoped":
                guard let model else { return nil }
                let allowance = shares.first { jsonNumber($0["limit_index"]) == Double(index) }
                    .flatMap { jsonNumber($0["allowance_percent_of_weekly"]) }
                return QuotaWindow(id: "seven_day_\(model.lowercased())", name: .weeklyModel(model), usedPercent: used,
                                   resetsAt: resets, allowance: allowance.map { Int($0) })
            default:
                // 不认识的种类里只认 5 小时额度，其他的不知道怎么解释，宁可不显示
                guard kind.contains("five_hour") || limit["group"] as? String == "session" else { return nil }
                return QuotaWindow(id: "five_hour", name: .fiveHour, usedPercent: used, resetsAt: resets)
            }
        }
    }

    /// 账户接口拿不到套餐名时，用凭证推算。subscriptionType 只区分 max / pro，Max 的两个档位要看 rateLimitTier
    /// （如 default_claude_max_20x）。2026 年 10 月起 Max 20x 改名 Ultra，Max 5x 改名 Max
    static func planName(_ raw: String, tier: String?) -> String {
        switch raw.lowercased() {
        case "max":
            let tier = tier?.lowercased() ?? ""
            return tier.contains("20x") ? "Ultra" : "Max"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// 个人套餐的月费（美元）；团队、企业版按席位计费，不显示
    static func monthlyPrice(_ plan: String) -> Int? {
        ["Pro": 20, "Max": 100, "Ultra": 200][plan]
    }
}

/// 套餐很少变，同一个登录凭证 6 小时内只问一次账户接口
private actor PlanCache {
    static let shared = PlanCache()
    private var entry: (token: String, info: ClaudeUsageClient.PlanInfo, at: Date)?

    func info(for creds: ClaudeUsageClient.Credentials) async -> ClaudeUsageClient.PlanInfo? {
        let cached = entry?.token == creds.accessToken ? entry : nil
        if let cached, Date().timeIntervalSince(cached.at) < 6 * 3600 { return cached.info }
        guard let info = await ClaudeUsageClient.fetchPlan(creds) else { return cached?.info }
        entry = (creds.accessToken, info, Date())
        return info
    }
}
