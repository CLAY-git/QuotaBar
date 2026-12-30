import Foundation

struct CodexProvider: QuotaProvider {
    let platform: QuotaPlatform = .codex

    private static let defaultChatGPTBaseURL = "https://chatgpt.com/backend-api"
    private static let refreshEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    private static let oauthClientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    private struct CodexCredential {
        var accessToken: String
        var refreshToken: String?
        var accountId: String?
        var email: String?
        var expiresAt: Date?
        var isAPIKeyOnly: Bool

        var needsRefresh: Bool {
            guard !isAPIKeyOnly, refreshToken != nil, let expiresAt else { return false }
            return expiresAt.timeIntervalSinceNow <= 5 * 60
        }
    }

    func fetchQuota(manualCredential: String?) async throws -> PlatformQuotaSnapshot {
        var credential = try loadCredential(manualCredential: manualCredential)

        if credential.needsRefresh, let refreshToken = credential.refreshToken {
            if let refreshed = try? await refreshAccessToken(credential: credential, refreshToken: refreshToken) {
                credential = refreshed
            }
        }

        do {
            return try await requestUsage(credential: credential)
        } catch QuotaProviderError.unauthorized {
            if !credential.isAPIKeyOnly, let refreshToken = credential.refreshToken {
                let refreshed = try await refreshAccessToken(credential: credential, refreshToken: refreshToken)
                return try await requestUsage(credential: refreshed)
            }
            throw QuotaProviderError.unauthorized("Codex 登录态已过期，请运行 `codex login` 或在下方更新凭证")
        }
    }

    // MARK: - Credential Loading

    private func loadCredential(manualCredential: String?) throws -> CodexCredential {
        if let manual = ProviderHTTPHelper.trimmedNonEmpty(manualCredential) {
            if manual.hasPrefix("{"), let data = manual.data(using: .utf8),
               let parsed = try? parseAuthJSON(data: data) {
                return parsed
            }
            if let token = ProviderHTTPHelper.extractBearerToken(from: manual) {
                return buildTokenCredential(accessToken: token, refreshToken: nil, idToken: nil, accountId: nil)
            }
        }

        let authURL = resolveCodexHomeURL().appendingPathComponent("auth.json")
        guard FileManager.default.fileExists(atPath: authURL.path) else {
            throw QuotaProviderError.missingCredential("未检测到 ~/.codex/auth.json，请运行 `codex login` 或在下方配置")
        }

        let data: Data
        do {
            data = try Data(contentsOf: authURL)
        } catch {
            throw QuotaProviderError.missingCredential("无法读取 ~/.codex/auth.json：\(error.localizedDescription)")
        }

        return try parseAuthJSON(data: data)
    }

    private func parseAuthJSON(data: Data) throws -> CodexCredential {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaProviderError.invalidResponse("Codex auth.json 格式无效")
        }

        if let pat = ProviderHTTPHelper.trimmedNonEmpty(json["personal_access_token"] as? String)
            ?? ProviderHTTPHelper.trimmedNonEmpty(json["personalAccessToken"] as? String)
        {
            return CodexCredential(
                accessToken: pat,
                refreshToken: nil,
                accountId: nil,
                email: nil,
                expiresAt: nil,
                isAPIKeyOnly: true
            )
        }

        if let tokens = json["tokens"] as? [String: Any],
           let accessToken = ProviderHTTPHelper.trimmedNonEmpty(
               (tokens["access_token"] as? String) ?? (tokens["accessToken"] as? String)
           )
        {
            let refreshToken = ProviderHTTPHelper.trimmedNonEmpty(
                (tokens["refresh_token"] as? String) ?? (tokens["refreshToken"] as? String)
            )
            let idToken = ProviderHTTPHelper.trimmedNonEmpty(
                (tokens["id_token"] as? String) ?? (tokens["idToken"] as? String)
            )
            let accountId = ProviderHTTPHelper.trimmedNonEmpty(
                (tokens["account_id"] as? String) ?? (tokens["accountId"] as? String)
            )
            return buildTokenCredential(
                accessToken: accessToken,
                refreshToken: refreshToken,
                idToken: idToken,
                accountId: accountId
            )
        }

        if let apiKey = ProviderHTTPHelper.trimmedNonEmpty(json["OPENAI_API_KEY"] as? String) {
            return CodexCredential(
                accessToken: apiKey,
                refreshToken: nil,
                accountId: nil,
                email: nil,
                expiresAt: nil,
                isAPIKeyOnly: true
            )
        }

        throw QuotaProviderError.missingCredential("Codex auth.json 中缺少有效 Token，请在下方配置")
    }

    private func buildTokenCredential(
        accessToken: String,
        refreshToken: String?,
        idToken: String?,
        accountId: String?
    ) -> CodexCredential {
        let accessClaims = ProviderHTTPHelper.decodeJWTClaims(accessToken)
        let idClaims = ProviderHTTPHelper.decodeJWTClaims(idToken)

        let resolvedAccountId = accountId
            ?? extractAccountID(from: idClaims)
            ?? extractAccountID(from: accessClaims)
        let email = ProviderHTTPHelper.trimmedNonEmpty(idClaims?["email"] as? String)
            ?? ProviderHTTPHelper.trimmedNonEmpty((accessClaims?["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String)

        var expiresAt: Date?
        if let exp = accessClaims?["exp"] as? Double {
            expiresAt = Date(timeIntervalSince1970: exp)
        } else if let exp = accessClaims?["exp"] as? Int {
            expiresAt = Date(timeIntervalSince1970: TimeInterval(exp))
        }

        return CodexCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            accountId: resolvedAccountId,
            email: email,
            expiresAt: expiresAt,
            isAPIKeyOnly: false
        )
    }

    private func extractAccountID(from claims: [String: Any]?) -> String? {
        guard let claims else { return nil }
        if let auth = claims["https://api.openai.com/auth"] as? [String: Any],
           let accountId = ProviderHTTPHelper.trimmedNonEmpty(auth["chatgpt_account_id"] as? String)
        {
            return accountId
        }
        return ProviderHTTPHelper.trimmedNonEmpty(claims["chatgpt_account_id"] as? String)
    }

    // MARK: - Token Refresh & Usage Request

    private func refreshAccessToken(credential: CodexCredential, refreshToken: String) async throws -> CodexCredential {
        var request = URLRequest(url: Self.refreshEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "client_id": Self.oauthClientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "scope": "openid profile email"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = ProviderHTTPHelper.trimmedNonEmpty(json["access_token"] as? String)
        else {
            throw QuotaProviderError.unauthorized("Codex Token 刷新失败，请运行 `codex login` 重新登录")
        }

        let newRefresh = ProviderHTTPHelper.trimmedNonEmpty(json["refresh_token"] as? String) ?? refreshToken
        let newIDToken = ProviderHTTPHelper.trimmedNonEmpty(json["id_token"] as? String)
        return buildTokenCredential(
            accessToken: newAccess,
            refreshToken: newRefresh,
            idToken: newIDToken,
            accountId: credential.accountId
        )
    }

    private func requestUsage(credential: CodexCredential) async throws -> PlatformQuotaSnapshot {
        var request = URLRequest(url: resolveUsageURL())
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("QuotaBar", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountId = credential.accountId {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        switch response.statusCode {
        case 200:
            return try parseUsageResponse(data: data, email: credential.email)
        case 401, 403:
            throw QuotaProviderError.unauthorized("Codex 凭证已过期或无权限（HTTP \(response.statusCode)）")
        default:
            throw QuotaProviderError.networkFailure("Codex 接口异常（HTTP \(response.statusCode)）")
        }
    }

    private func parseUsageResponse(data: Data, email: String?) throws -> PlatformQuotaSnapshot {
        let decoded: CodexUsagePayload
        do {
            decoded = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        } catch {
            throw QuotaProviderError.invalidResponse("Codex 响应解析失败")
        }

        let rawPrimary = decoded.rateLimit?.primaryWindow.map { ($0, $0.toQuotaWindowInfo()) }
        let rawSecondary = decoded.rateLimit?.secondaryWindow.map { ($0, $0.toQuotaWindowInfo()) }

        var sessionWindow: QuotaWindowInfo?
        var weeklyWindow: QuotaWindowInfo?

        for entry in [rawPrimary, rawSecondary].compactMap({ $0 }) {
            let seconds = entry.0.limitWindowSeconds
            if seconds == 18_000 { // 5 hours
                sessionWindow = entry.1
            } else if seconds == 604_800 { // 7 days
                weeklyWindow = entry.1
            } else if sessionWindow == nil {
                sessionWindow = entry.1
            } else if weeklyWindow == nil {
                weeklyWindow = entry.1
            }
        }

        guard sessionWindow != nil || weeklyWindow != nil else {
            throw QuotaProviderError.invalidResponse("Codex 未返回有效配额窗口数据")
        }

        return PlatformQuotaSnapshot(
            platform: .codex,
            sessionWindow: sessionWindow,
            weeklyWindow: weeklyWindow,
            planName: decoded.planType?.capitalized,
            accountEmail: email,
            updatedAt: Date(),
            errorMessage: nil
        )
    }

    // MARK: - Config URL Resolution

    private func resolveCodexHomeURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let custom = ProviderHTTPHelper.trimmedNonEmpty(env["CODEX_HOME"]) {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    private func resolveUsageURL() -> URL {
        let configURL = resolveCodexHomeURL().appendingPathComponent("config.toml")
        var baseURL = Self.defaultChatGPTBaseURL
        if let contents = try? String(contentsOf: configURL, encoding: .utf8),
           let parsed = parseChatGPTBaseURL(from: contents) {
            baseURL = parsed
        }
        var normalized = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            normalized = Self.defaultChatGPTBaseURL
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if (normalized.hasPrefix("https://chatgpt.com") || normalized.hasPrefix("https://chat.openai.com")),
           !normalized.contains("/backend-api") {
            normalized += "/backend-api"
        }
        let path = normalized.contains("/backend-api") ? "/wham/usage" : "/api/codex/usage"
        return URL(string: normalized + path) ?? URL(string: Self.defaultChatGPTBaseURL + "/wham/usage")!
    }

    private func parseChatGPTBaseURL(from contents: String) -> String? {
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            let trimmed = line?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard key == "chatgpt_base_url" else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            return ProviderHTTPHelper.trimmedNonEmpty(value)
        }
        return nil
    }
}

// MARK: - Decodable Response Models

private struct CodexUsagePayload: Decodable {
    let planType: String?
    let rateLimit: RateLimitDetails?

    enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
        case rateLimit = "rate_limit"
    }

    struct RateLimitDetails: Decodable {
        let primaryWindow: WindowPayload?
        let secondaryWindow: WindowPayload?

        enum CodingKeys: String, CodingKey {
            case primaryWindow = "primary_window"
            case secondaryWindow = "secondary_window"
        }
    }

    struct WindowPayload: Decodable {
        let usedPercent: Double
        let resetAt: Int?
        let limitWindowSeconds: Int

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case resetAt = "reset_at"
            case limitWindowSeconds = "limit_window_seconds"
        }

        func toQuotaWindowInfo() -> QuotaWindowInfo {
            let remaining = max(0, min(100, 100.0 - usedPercent))
            let resetDate = resetAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            return QuotaWindowInfo(remainingPercent: remaining, resetsAt: resetDate, resetDescription: nil)
        }
    }
}
