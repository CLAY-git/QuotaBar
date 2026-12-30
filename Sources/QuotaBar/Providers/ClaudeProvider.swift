import CommonCrypto
import Foundation
import SQLite3

struct ClaudeProvider: QuotaProvider {
    let platform: QuotaPlatform = .claude

    private static let oauthBaseURL = "https://api.anthropic.com"
    private static let oauthUsagePath = "/api/oauth/usage"
    private static let oauthProfilePath = "/api/oauth/profile"
    private static let oauthBetaHeader = "oauth-2025-04-20"
    private static let oauthRefreshEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private static let oauthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private static let claudeWebBaseURL = "https://claude.ai/api"
    private static let fallbackClaudeCodeVersion = "2.1.0"

    private static let cacheLock = NSLock()
    private static var cachedSafeStorageKey: Data?
    private static var cachedRefreshedOAuth: [String: (accessToken: String, refreshToken: String?, expiresAt: Date?)] = [:]

    private struct OAuthCredential {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var rateLimitTier: String?
        var subscriptionType: String?

        var needsRefresh: Bool {
            guard refreshToken != nil, let expiresAt else { return false }
            return expiresAt.timeIntervalSinceNow <= 5 * 60
        }
    }

    private struct WebSessionCredential {
        let sessionKey: String
        let cfClearance: String?
        let lastActiveOrg: String?
        let rawCookieHeader: String?

        var cookieHeader: String {
            if let rawCookieHeader, !rawCookieHeader.isEmpty {
                return rawCookieHeader
            }
            var parts = ["sessionKey=\(sessionKey)"]
            if let cfClearance, !cfClearance.isEmpty {
                parts.append("cf_clearance=\(cfClearance)")
            }
            return parts.joined(separator: "; ")
        }
    }

    private enum ClaudeAuth {
        case oauth(OAuthCredential)
        case webSession(WebSessionCredential)
    }

    func fetchQuota(manualCredential: String?) async throws -> PlatformQuotaSnapshot {
        let auth = try loadCredential(manualCredential: manualCredential)

        switch auth {
        case var .oauth(credential):
            if let refreshToken = credential.refreshToken {
                let cached = Self.cacheLock.withLock { Self.cachedRefreshedOAuth[refreshToken] }
                if let cached, (cached.expiresAt?.timeIntervalSinceNow ?? 3600) > 60 {
                    credential.accessToken = cached.accessToken
                    credential.refreshToken = cached.refreshToken ?? refreshToken
                    credential.expiresAt = cached.expiresAt
                }
            }

            if credential.needsRefresh, let refreshToken = credential.refreshToken {
                if let refreshed = try? await refreshOAuthToken(credential: credential, refreshToken: refreshToken) {
                    credential = refreshed
                }
            }

            do {
                return try await fetchViaOAuth(credential: credential)
            } catch QuotaProviderError.unauthorized {
                if let refreshToken = credential.refreshToken {
                    Self.cacheLock.withLock {
                        _ = Self.cachedRefreshedOAuth.removeValue(forKey: refreshToken)
                    }
                    let refreshed = try await refreshOAuthToken(credential: credential, refreshToken: refreshToken)
                    return try await fetchViaOAuth(credential: refreshed)
                }
                throw QuotaProviderError.unauthorized("Claude OAuth 凭证已过期，请运行 `claude login` 或在下方更新凭证")
            }

        case let .webSession(webSession):
            return try await fetchViaWebAPI(session: webSession)
        }
    }

    // MARK: - Credential Discovery

    private func loadCredential(manualCredential: String?) throws -> ClaudeAuth {
        if let manual = ProviderHTTPHelper.trimmedNonEmpty(manualCredential) {
            return try parseManualCredential(manual)
        }

        // 1. 优先环境变量 CLAUDE_CODE_OAUTH_TOKEN
        let env = ProcessInfo.processInfo.environment
        if let envToken = ProviderHTTPHelper.extractBearerToken(from: env["CLAUDE_CODE_OAUTH_TOKEN"]) {
            return .oauth(OAuthCredential(accessToken: envToken))
        }

        // 2. 自动读取 Claude Code 本地凭证文件 ~/.claude/.credentials.json
        if let fileCred = loadOAuthFromCredentialsFile() {
            return .oauth(fileCred)
        }

        // 3. 自动读取 macOS Keychain 中的 Claude Code-credentials（仅在条目存在时读取）
        if let keychainCred = loadOAuthFromKeychain() {
            return .oauth(keychainCred)
        }

        // 4. 回退读取本地 Claude Desktop Cookies 中的 sessionKey
        if let desktopSession = loadClaudeDesktopSession() {
            return .webSession(desktopSession)
        }

        throw QuotaProviderError.missingCredential("未检测到 Claude Code / Desktop 登录态，请登录或在下方配置 Token/Cookie")
    }

    private func parseManualCredential(_ raw: String) throws -> ClaudeAuth {
        // JSON（如 .credentials.json 内容）
        if raw.hasPrefix("{"), let data = raw.data(using: .utf8),
           let oauth = parseOAuthJSON(data: data) {
            return .oauth(oauth)
        }

        // 完整 Cookie Header 或 sessionKey=sk-ant-...
        if let normalizedCookie = normalizeCookieHeader(raw) {
            if let sessionKey = extractCookieValue(named: "sessionKey", from: normalizedCookie) {
                return .webSession(WebSessionCredential(
                    sessionKey: sessionKey,
                    cfClearance: extractCookieValue(named: "cf_clearance", from: normalizedCookie),
                    lastActiveOrg: extractCookieValue(named: "lastActiveOrg", from: normalizedCookie),
                    rawCookieHeader: normalizedCookie
                ))
            }
        }

        // 裸 sessionKey (sk-ant-sid...)
        let cleaned = ProviderHTTPHelper.extractBearerToken(from: raw) ?? raw
        if cleaned.hasPrefix("sk-ant-sid") {
            return .webSession(WebSessionCredential(
                sessionKey: cleaned,
                cfClearance: nil,
                lastActiveOrg: nil,
                rawCookieHeader: nil
            ))
        }

        // 其余按 OAuth Access Token (sk-ant-oat...) 处理
        return .oauth(OAuthCredential(accessToken: cleaned))
    }

    private func loadOAuthFromCredentialsFile() -> OAuthCredential? {
        let env = ProcessInfo.processInfo.environment
        let configDir: URL
        if let custom = ProviderHTTPHelper.trimmedNonEmpty(env["CLAUDE_CONFIG_DIR"]) {
            configDir = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
        }

        let candidates = [
            configDir.appendingPathComponent(".credentials.json"),
            configDir.appendingPathComponent("credentials.json")
        ]
        for fileURL in candidates {
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL),
                  let cred = parseOAuthJSON(data: data)
            else {
                continue
            }
            return cred
        }
        return nil
    }

    private func loadOAuthFromKeychain() -> OAuthCredential? {
        var services = ["Claude Code-credentials"]
        let env = ProcessInfo.processInfo.environment
        if let customDir = ProviderHTTPHelper.trimmedNonEmpty(env["CLAUDE_CONFIG_DIR"]) {
            let hashPrefix = sha256Hex(Data(customDir.precomposedStringWithCanonicalMapping.utf8)).prefix(8)
            services.insert("Claude Code-credentials-\(hashPrefix)", at: 0)
        }

        for service in services {
            // 先不带 -w 快速探测是否存在，避免无条目时浪费时间
            guard keychainItemExists(service: service, account: nil),
                  let raw = readKeychainPassword(service: service, account: nil),
                  let data = raw.data(using: .utf8),
                  let cred = parseOAuthJSON(data: data)
            else {
                continue
            }
            return cred
        }
        return nil
    }

    private func parseOAuthJSON(data: Data) -> OAuthCredential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let oauthObj = (root["claudeAiOauth"] as? [String: Any]) ?? root
        guard let accessToken = ProviderHTTPHelper.trimmedNonEmpty(
            (oauthObj["accessToken"] as? String) ?? (oauthObj["access_token"] as? String)
        ) else {
            return nil
        }

        let refreshToken = ProviderHTTPHelper.trimmedNonEmpty(
            (oauthObj["refreshToken"] as? String) ?? (oauthObj["refresh_token"] as? String)
        )
        let rateLimitTier = ProviderHTTPHelper.trimmedNonEmpty(
            (oauthObj["rateLimitTier"] as? String) ?? (oauthObj["rate_limit_tier"] as? String)
        )
        let subscriptionType = ProviderHTTPHelper.trimmedNonEmpty(
            (oauthObj["subscriptionType"] as? String) ?? (oauthObj["subscription_type"] as? String)
        )

        var expiresAt: Date?
        if let num = (oauthObj["expiresAt"] as? Double) ?? (oauthObj["expires_at"] as? Double) {
            expiresAt = Date(timeIntervalSince1970: num > 10_000_000_000 ? num / 1000.0 : num)
        } else if let num = (oauthObj["expiresAt"] as? Int) ?? (oauthObj["expires_at"] as? Int) {
            let seconds = Double(num)
            expiresAt = Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000.0 : seconds)
        } else if let str = (oauthObj["expiresAt"] as? String) ?? (oauthObj["expires_at"] as? String) {
            expiresAt = QuotaFormatter.parseDate(str)
        }

        return OAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            rateLimitTier: rateLimitTier,
            subscriptionType: subscriptionType
        )
    }

    // MARK: - Claude Desktop Cookies Discovery

    private func loadClaudeDesktopSession() -> WebSessionCredential? {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/Cookies")
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return nil
        }

        guard let cookieResult = readClaudeCookiesFromSQLite(dbURL: dbURL),
              !cookieResult.rows.isEmpty
        else {
            return nil
        }

        var safeStorageKey: Data?
        var sessionKey: String?
        var cfClearance: String?
        var lastActiveOrg: String?

        for row in cookieResult.rows {
            let decrypted: String?
            if let plain = ProviderHTTPHelper.trimmedNonEmpty(row.plainValue) {
                decrypted = plain
            } else if let encrypted = row.encryptedValue, !encrypted.isEmpty {
                if safeStorageKey == nil {
                    safeStorageKey = resolveClaudeSafeStorageKey()
                }
                guard let key = safeStorageKey else { continue }
                decrypted = decryptChromiumCookie(
                    encrypted,
                    key: key,
                    hostKey: row.hostKey,
                    dbVersion: cookieResult.dbVersion
                )
            } else {
                decrypted = nil
            }

            guard let value = ProviderHTTPHelper.trimmedNonEmpty(decrypted) else { continue }
            switch row.name {
            case "sessionKey":
                if value.hasPrefix("sk-ant-"), sessionKey == nil {
                    sessionKey = value
                }
            case "cf_clearance":
                if cfClearance == nil {
                    cfClearance = value
                }
            case "lastActiveOrg":
                if lastActiveOrg == nil {
                    lastActiveOrg = value
                }
            default:
                break
            }
        }

        guard let sessionKey else { return nil }
        return WebSessionCredential(
            sessionKey: sessionKey,
            cfClearance: cfClearance,
            lastActiveOrg: lastActiveOrg,
            rawCookieHeader: nil
        )
    }

    private struct CookieRow {
        let hostKey: String
        let name: String
        let plainValue: String?
        let encryptedValue: Data?
    }

    private func readClaudeCookiesFromSQLite(dbURL: URL) -> (dbVersion: Int, rows: [CookieRow])? {
        if let result = queryClaudeCookiesSQLite(dbPath: dbURL.path, immutable: false) {
            return result
        }
        let walPath = dbURL.path + "-wal"
        if !FileManager.default.fileExists(atPath: walPath) {
            return queryClaudeCookiesSQLite(dbPath: dbURL.path, immutable: true)
        }
        return nil
    }

    private func queryClaudeCookiesSQLite(dbPath: String, immutable: Bool) -> (dbVersion: Int, rows: [CookieRow])? {
        var db: OpaquePointer?
        let uri = immutable ? "file:\(dbPath)?immutable=1" : "file:\(dbPath)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let database = db
        else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(database) }

        var dbVersion = 0
        var metaStmt: OpaquePointer?
        if sqlite3_prepare_v2(database, "SELECT value FROM meta WHERE key = 'version' LIMIT 1", -1, &metaStmt, nil) == SQLITE_OK,
           let stmt = metaStmt
        {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                dbVersion = Int(String(cString: cStr)) ?? 0
            }
        }

        let query = """
            SELECT host_key, name, value, encrypted_value
            FROM cookies
            WHERE host_key LIKE '%claude.ai'
              AND name IN ('sessionKey', 'cf_clearance', 'lastActiveOrg')
            ORDER BY last_access_utc DESC
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &stmt, nil) == SQLITE_OK,
              let statement = stmt
        else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        var rows: [CookieRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let hostCStr = sqlite3_column_text(statement, 0),
                  let nameCStr = sqlite3_column_text(statement, 1)
            else {
                continue
            }
            let hostKey = String(cString: hostCStr)
            let name = String(cString: nameCStr)
            let plainValue = sqlite3_column_text(statement, 2).map { String(cString: $0) }
            var encryptedData: Data?
            if let blob = sqlite3_column_blob(statement, 3) {
                let length = Int(sqlite3_column_bytes(statement, 3))
                if length > 0 {
                    encryptedData = Data(bytes: blob, count: length)
                }
            }
            rows.append(CookieRow(
                hostKey: hostKey,
                name: name,
                plainValue: plainValue,
                encryptedValue: encryptedData
            ))
        }
        return (dbVersion, rows)
    }

    private func resolveClaudeSafeStorageKey() -> Data? {
        if let cached = Self.cacheLock.withLock({ Self.cachedSafeStorageKey }) {
            return cached
        }

        for account in ["Claude Key", "Claude"] {
            guard keychainItemExists(service: "Claude Safe Storage", account: account),
                  let password = readKeychainPassword(service: "Claude Safe Storage", account: account)
            else {
                continue
            }
            let derived = deriveChromiumAESKey(from: password)
            Self.cacheLock.withLock {
                Self.cachedSafeStorageKey = derived
            }
            return derived
        }
        return nil
    }

    private func deriveChromiumAESKey(from password: String) -> Data {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        _ = key.withUnsafeMutableBytes { keyBytes in
            password.utf8CString.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress,
                        passBytes.count - 1,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress,
                        keyLength
                    )
                }
            }
        }
        return key
    }

    private func decryptChromiumCookie(
        _ encrypted: Data,
        key: Data,
        hostKey: String,
        dbVersion: Int
    ) -> String? {
        guard encrypted.count > 3, encrypted.starts(with: Data("v10".utf8)) else {
            return nil
        }
        let payload = Data(encrypted.dropFirst(3))
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var outLength = 0
        var out = Data(count: payload.count + kCCBlockSizeAES128)
        let capacity = out.count

        let status = out.withUnsafeMutableBytes { outBytes in
            payload.withUnsafeBytes { payloadBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            payloadBytes.baseAddress,
                            payload.count,
                            outBytes.baseAddress,
                            capacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { return nil }
        out.count = outLength

        // Chromium Cookies DB version >= 24 在密文解密后的明文头部包含 32 字节 SHA-256(host_key)
        if dbVersion >= 24, out.count >= 32 {
            let expectedHash = sha256Data(Data(hostKey.utf8))
            if out.prefix(32) == expectedHash {
                out = Data(out.dropFirst(32))
            } else if String(data: out, encoding: .utf8) == nil {
                out = Data(out.dropFirst(32))
            }
        }

        return ProviderHTTPHelper.trimmedNonEmpty(String(data: out, encoding: .utf8))
    }

    // MARK: - Keychain Helpers

    private func keychainItemExists(service: String, account: String?) -> Bool {
        var args = ["find-generic-password", "-s", service]
        if let account {
            args.append(contentsOf: ["-a", account])
        }
        let result = runSecurityCommand(arguments: args, timeout: 3.0)
        return result.exitCode == 0
    }

    private func readKeychainPassword(service: String, account: String?) -> String? {
        var args = ["find-generic-password", "-s", service]
        if let account {
            args.append(contentsOf: ["-a", account])
        }
        args.append("-w")
        let result = runSecurityCommand(arguments: args, timeout: 6.0)
        guard result.exitCode == 0 else { return nil }
        return ProviderHTTPHelper.trimmedNonEmpty(result.output)
    }

    private func runSecurityCommand(arguments: [String], timeout: TimeInterval) -> (exitCode: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            semaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return (-1, "")
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return (-1, "")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }

    // MARK: - OAuth API Fetcher

    private func refreshOAuthToken(credential: OAuthCredential, refreshToken: String) async throws -> OAuthCredential {
        var request = URLRequest(url: Self.oauthRefreshEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let pairs = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.oauthClientID
        ]
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        request.httpBody = encoded.data(using: .utf8)

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = ProviderHTTPHelper.trimmedNonEmpty(json["access_token"] as? String)
        else {
            throw QuotaProviderError.unauthorized("Claude Token 刷新失败，请运行 `claude login` 重新登录")
        }

        let newRefresh = ProviderHTTPHelper.trimmedNonEmpty(json["refresh_token"] as? String) ?? refreshToken
        let expiresAt: Date?
        if let expiresIn = json["expires_in"] as? Double {
            expiresAt = Date().addingTimeInterval(expiresIn)
        } else if let expiresIn = json["expires_in"] as? Int {
            expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
        } else {
            expiresAt = Date().addingTimeInterval(3600)
        }

        Self.cacheLock.withLock {
            Self.cachedRefreshedOAuth[refreshToken] = (newAccess, newRefresh, expiresAt)
        }

        var updated = credential
        updated.accessToken = newAccess
        updated.refreshToken = newRefresh
        updated.expiresAt = expiresAt
        return updated
    }

    private func fetchViaOAuth(credential: OAuthCredential) async throws -> PlatformQuotaSnapshot {
        guard let url = URL(string: Self.oauthBaseURL + Self.oauthUsagePath) else {
            throw QuotaProviderError.invalidResponse("Claude OAuth 接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.oauthBetaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/\(Self.fallbackClaudeCodeVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        switch response.statusCode {
        case 200:
            let email = await fetchOAuthEmail(accessToken: credential.accessToken)
            let planName = resolvePlanName(
                subscriptionType: credential.subscriptionType,
                rateLimitTier: credential.rateLimitTier,
                billingType: nil,
                seatTier: nil
            )
            return try parseUsagePayload(data: data, planName: planName, email: email)
        case 401, 403:
            throw QuotaProviderError.unauthorized("Claude OAuth 凭证无效或已过期（HTTP \(response.statusCode)）")
        case 429:
            throw QuotaProviderError.networkFailure("Claude 接口触发限流（HTTP 429），请稍后刷新")
        default:
            throw QuotaProviderError.networkFailure("Claude 接口异常（HTTP \(response.statusCode)）")
        }
    }

    private func fetchOAuthEmail(accessToken: String) async -> String? {
        guard let url = URL(string: Self.oauthBaseURL + Self.oauthProfilePath) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await ProviderHTTPHelper.performRequest(request),
              response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        let account = json["account"] as? [String: Any]
        return ProviderHTTPHelper.trimmedNonEmpty(
            (account?["email_address"] as? String)
                ?? (account?["email"] as? String)
                ?? (json["email_address"] as? String)
                ?? (json["email"] as? String)
        )
    }

    // MARK: - Claude.ai Web API Fetcher

    private func fetchViaWebAPI(session: WebSessionCredential) async throws -> PlatformQuotaSnapshot {
        let orgs = try await fetchWebOrganizations(session: session)
        let selectedOrg = selectPreferredOrganization(orgs, preferredID: session.lastActiveOrg)

        async let accountInfoTask: (email: String?, plan: String?) = fetchWebAccountInfo(
            session: session,
            orgId: selectedOrg.uuid
        )

        var lastError: Error?
        let candidateOrgs = [selectedOrg] + orgs.filter { $0.uuid != selectedOrg.uuid }.prefix(2)

        for org in candidateOrgs {
            do {
                let usageData = try await fetchWebUsageData(orgId: org.uuid, session: session)
                let accountInfo = await accountInfoTask
                let planName = accountInfo.plan ?? resolvePlanName(
                    subscriptionType: nil,
                    rateLimitTier: org.rateLimitTier,
                    billingType: org.billingType,
                    seatTier: nil
                )
                let snapshot = try parseUsagePayload(
                    data: usageData,
                    planName: planName,
                    email: accountInfo.email
                )
                if snapshot.hasData {
                    return snapshot
                }
            } catch {
                lastError = error
                if case QuotaProviderError.unauthorized = error {
                    throw error
                }
            }
        }

        if let lastError {
            throw lastError
        }
        throw QuotaProviderError.invalidResponse("Claude 未返回有效配额窗口数据")
    }

    private func makeWebRequest(url: URL, session: WebSessionCredential) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func fetchWebOrganizations(session: WebSessionCredential) async throws -> [ClaudeWebOrganization] {
        guard let url = URL(string: "\(Self.claudeWebBaseURL)/organizations") else {
            throw QuotaProviderError.invalidResponse("Claude 组织接口地址无效")
        }
        let request = makeWebRequest(url: url, session: session)
        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        if response.statusCode != 200 {
            throw mapWebHTTPError(response: response, data: data)
        }
        guard let orgs = try? JSONDecoder().decode([ClaudeWebOrganization].self, from: data),
              !orgs.isEmpty
        else {
            throw QuotaProviderError.invalidResponse("未找到可用的 Claude 组织信息")
        }
        return orgs
    }

    private func fetchWebUsageData(orgId: String, session: WebSessionCredential) async throws -> Data {
        guard let url = URL(string: "\(Self.claudeWebBaseURL)/organizations/\(orgId)/usage") else {
            throw QuotaProviderError.invalidResponse("Claude 配额接口地址无效")
        }
        let request = makeWebRequest(url: url, session: session)
        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        guard response.statusCode == 200 else {
            throw mapWebHTTPError(response: response, data: data)
        }
        return data
    }

    private func fetchWebAccountInfo(
        session: WebSessionCredential,
        orgId: String
    ) async -> (email: String?, plan: String?) {
        guard let url = URL(string: "\(Self.claudeWebBaseURL)/account") else {
            return (nil, nil)
        }
        let request = makeWebRequest(url: url, session: session)
        guard let (data, response) = try? await ProviderHTTPHelper.performRequest(request),
              response.statusCode == 200,
              let account = try? JSONDecoder().decode(ClaudeWebAccountResponse.self, from: data)
        else {
            return (nil, nil)
        }
        let email = ProviderHTTPHelper.trimmedNonEmpty(account.emailAddress)
        let membership = account.memberships?.first(where: { $0.organization.uuid == orgId })
            ?? account.memberships?.first
        let plan = resolvePlanName(
            subscriptionType: nil,
            rateLimitTier: membership?.organization.rateLimitTier,
            billingType: membership?.organization.billingType,
            seatTier: membership?.seatTier
        )
        return (email, plan)
    }

    private func selectPreferredOrganization(
        _ orgs: [ClaudeWebOrganization],
        preferredID: String?
    ) -> ClaudeWebOrganization {
        if let preferredID,
           let matched = orgs.first(where: { $0.uuid.caseInsensitiveCompare(preferredID) == .orderedSame }) {
            return matched
        }
        if let chatOrg = orgs.first(where: { ($0.capabilities ?? []).map { $0.lowercased() }.contains("chat") }) {
            return chatOrg
        }
        if let nonAPI = orgs.first(where: { !($0.capabilities ?? []).map { $0.lowercased() }.contains("api") }) {
            return nonAPI
        }
        return orgs[0]
    }

    private func mapWebHTTPError(response: HTTPURLResponse, data: Data) -> QuotaProviderError {
        if response.statusCode == 403 && isCloudflareChallenge(response: response, data: data) {
            return .networkFailure("claude.ai 触发 Cloudflare 验证，请切换网络或运行 `claude login` 使用 OAuth")
        }
        switch response.statusCode {
        case 401, 403:
            return .unauthorized("Claude 会话已失效（HTTP \(response.statusCode)），请重新登录或在下方更新凭证")
        case 429:
            return .networkFailure("Claude 请求过于频繁（HTTP 429），请稍后刷新")
        default:
            return .networkFailure("Claude 接口异常（HTTP \(response.statusCode)）")
        }
    }

    private func isCloudflareChallenge(response: HTTPURLResponse, data: Data) -> Bool {
        if response.value(forHTTPHeaderField: "cf-mitigated")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("challenge") == .orderedSame
        {
            return true
        }
        guard let prefix = String(bytes: data.prefix(4096), encoding: .utf8) else { return false }
        return prefix.localizedCaseInsensitiveContains("Just a moment")
    }

    // MARK: - Usage Payload Parsing

    private func parseUsagePayload(
        data: Data,
        planName: String?,
        email: String?
    ) throws -> PlatformQuotaSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaProviderError.invalidResponse("Claude 响应解析失败")
        }

        let sessionWindow = parseUsageWindow(json["five_hour"] as? [String: Any])
        let weeklyWindow = parseUsageWindow(json["seven_day"] as? [String: Any])

        guard sessionWindow != nil || weeklyWindow != nil else {
            throw QuotaProviderError.invalidResponse("Claude 未返回有效配额窗口数据")
        }

        var notes: [String] = []
        if let sonnet = parseUsageWindow(json["seven_day_sonnet"] as? [String: Any]) {
            notes.append("Sonnet 周剩余 \(QuotaFormatter.formatPercent(sonnet.clampedRemainingPercent))")
        } else if let opus = parseUsageWindow(json["seven_day_opus"] as? [String: Any]) {
            notes.append("Opus 周剩余 \(QuotaFormatter.formatPercent(opus.clampedRemainingPercent))")
        }

        if let extra = json["extra_usage"] as? [String: Any],
           (extra["is_enabled"] as? Bool) == true,
           let used = numericValue(extra["used_credits"]),
           let limit = numericValue(extra["monthly_limit"] ?? extra["monthly_credit_limit"]),
           limit > 0
        {
            notes.append(String(format: "Extra $%.2f/$%.0f", used / 100.0, limit / 100.0))
        }

        let detailNote = notes.isEmpty ? nil : notes.joined(separator: " · ")

        return PlatformQuotaSnapshot(
            platform: .claude,
            sessionWindow: sessionWindow,
            weeklyWindow: weeklyWindow,
            planName: planName,
            accountEmail: email,
            detailNote: detailNote,
            updatedAt: Date(),
            errorMessage: nil
        )
    }

    private func parseUsageWindow(_ dict: [String: Any]?) -> QuotaWindowInfo? {
        guard let dict, let utilization = numericValue(dict["utilization"]) else {
            return nil
        }
        let remaining = max(0, min(100, 100.0 - utilization))
        let resetsAt = QuotaFormatter.parseDate(dict["resets_at"] as? String)
        return QuotaWindowInfo(
            remainingPercent: remaining,
            resetsAt: resetsAt,
            resetDescription: nil
        )
    }

    private func numericValue(_ value: Any?) -> Double? {
        if let num = value as? Double, num.isFinite { return num }
        if let num = value as? Int { return Double(num) }
        if let str = value as? String, let num = Double(str), num.isFinite { return num }
        return nil
    }

    private func resolvePlanName(
        subscriptionType: String?,
        rateLimitTier: String?,
        billingType: String?,
        seatTier: String?
    ) -> String? {
        let tier = (rateLimitTier ?? "").lowercased()
        let sub = (subscriptionType ?? "").lowercased()
        let billing = (billingType ?? "").lowercased()
        let seat = (seatTier ?? "").lowercased()

        if tier.contains("max") || sub.contains("max") {
            let words = tier.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if let idx = words.firstIndex(of: "max"), words.indices.contains(idx + 1) {
                let mult = words[idx + 1]
                if mult.hasSuffix("x"), Int(mult.dropLast()) != nil {
                    return "Max \(mult)"
                }
            }
            return "Max"
        }
        if tier.contains("pro") || sub.contains("pro") {
            return "Pro"
        }
        if tier.contains("team") || sub.contains("team") || seat.contains("team") {
            if seat == "team_tier_1" { return "Team Premium" }
            return "Team"
        }
        if tier.contains("enterprise") || sub.contains("enterprise") {
            return "Enterprise"
        }
        if billing.contains("stripe"), tier.contains("claude") {
            return "Pro"
        }
        return nil
    }

    // MARK: - Cookie & Crypto Utilities

    private func normalizeCookieHeader(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard value.contains("=") else { return nil }
        return value
    }

    private func extractCookieValue(named name: String, from cookieHeader: String) -> String? {
        for part in cookieHeader.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if key == name {
                return ProviderHTTPHelper.trimmedNonEmpty(String(pair[1]))
            }
        }
        return nil
    }

    private func sha256Data(_ data: Data) -> Data {
        var digest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = digest.withUnsafeMutableBytes { digestBytes in
            data.withUnsafeBytes { dataBytes in
                CC_SHA256(dataBytes.baseAddress, CC_LONG(data.count), digestBytes.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return digest
    }

    private func sha256Hex(_ data: Data) -> String {
        sha256Data(data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Decodable Models

private struct ClaudeWebOrganization: Decodable {
    let uuid: String
    let name: String?
    let capabilities: [String]?
    let rateLimitTier: String?
    let billingType: String?

    enum CodingKeys: String, CodingKey {
        case uuid
        case name
        case capabilities
        case rateLimitTier = "rate_limit_tier"
        case billingType = "billing_type"
    }
}

private struct ClaudeWebAccountResponse: Decodable {
    let emailAddress: String?
    let memberships: [Membership]?

    enum CodingKeys: String, CodingKey {
        case emailAddress = "email_address"
        case memberships
    }

    struct Membership: Decodable {
        let organization: Organization
        let seatTier: String?

        enum CodingKeys: String, CodingKey {
            case organization
            case seatTier = "seat_tier"
        }

        struct Organization: Decodable {
            let uuid: String?
            let name: String?
            let rateLimitTier: String?
            let billingType: String?

            enum CodingKeys: String, CodingKey {
                case uuid
                case name
                case rateLimitTier = "rate_limit_tier"
                case billingType = "billing_type"
            }
        }
    }
}
