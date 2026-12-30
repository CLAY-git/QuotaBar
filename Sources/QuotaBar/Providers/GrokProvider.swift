import CommonCrypto
import Foundation
import SQLite3

struct GrokProvider: QuotaProvider {
    let platform: QuotaPlatform = .grok

    private static let proxyEndpoint = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!
    private static let webBillingEndpoint = URL(string: "https://grok.com/grok_api_v2.GrokBuildBilling/GetGrokCreditsConfig")!
    private static let cursorBaseURL = "https://cursor.com"

    private static let cursorKeyLock = NSLock()
    private static var cachedSafeStorageKey: Data?

    private enum GrokAuth {
        case grokBearer(token: String, email: String?, plan: String?)
        case grokCookie(header: String)
        case cursorCookie(header: String, email: String?)
    }

    func fetchQuota(manualCredential: String?) async throws -> PlatformQuotaSnapshot {
        let auth = try loadCredential(manualCredential: manualCredential)

        switch auth {
        case let .grokBearer(token, email, plan):
            do {
                let snapshot = try await fetchViaCreditsProxy(token: token)
                if snapshot.hasData {
                    return enriching(snapshot, email: email, fallbackPlan: plan)
                }
                if let grpc = try? await fetchViaWebGRPC(authorization: "Bearer \(token)", cookieHeader: nil) {
                    return enriching(grpc, email: email, fallbackPlan: plan)
                }
                return enriching(snapshot, email: email, fallbackPlan: plan)
            } catch let error as QuotaProviderError {
                if case .unauthorized = error {
                    throw error
                }
                if let grpc = try? await fetchViaWebGRPC(authorization: nil, cookieHeader: nil, bearerFallback: token) {
                    return enriching(grpc, email: email, fallbackPlan: plan)
                }
                throw error
            }

        case let .grokCookie(cookieHeader):
            return try await fetchViaWebGRPC(authorization: nil, cookieHeader: cookieHeader)

        case let .cursorCookie(cookieHeader, email):
            return try await fetchViaCursorDashboard(cookieHeader: cookieHeader, email: email)
        }
    }

    // MARK: - Credential Discovery

    private func loadCredential(manualCredential: String?) throws -> GrokAuth {
        if let manual = ProviderHTTPHelper.trimmedNonEmpty(manualCredential) {
            if let cookie = normalizeCookieHeader(manual) {
                if cookie.contains("WorkosCursorSessionToken=") {
                    return .cursorCookie(header: cookie, email: nil)
                }
                return .grokCookie(header: cookie)
            }
            if let token = ProviderHTTPHelper.extractBearerToken(from: manual) {
                return .grokBearer(token: token, email: nil, plan: nil)
            }
        }

        // 1. 优先读取原生 ~/.grok/auth.json
        let authURL = resolveGrokHomeURL().appendingPathComponent("auth.json")
        if FileManager.default.fileExists(atPath: authURL.path) {
            let data = try Data(contentsOf: authURL)
            return try parseGrokAuthJSON(data: data)
        }

        // 2. 自动探测本机 Cursor 桌面端登录态（共享 The X Subscription 周额度池）
        if let cursorAuth = loadCursorDesktopSession() {
            return cursorAuth
        }

        throw QuotaProviderError.missingCredential("未检测到 ~/.grok 或本机 Cursor 登录态，请在下方配置 Cookie/Token")
    }

    private func parseGrokAuthJSON(data: Data) throws -> GrokAuth {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaProviderError.invalidResponse("Grok auth.json 格式无效")
        }

        var oidcEntry: [String: Any]?
        var legacyEntry: [String: Any]?

        for (scope, value) in root {
            guard let entry = value as? [String: Any],
                  ProviderHTTPHelper.trimmedNonEmpty(entry["key"] as? String) != nil
            else {
                continue
            }
            if scope.hasPrefix("https://auth.x.ai::") {
                oidcEntry = entry
            } else if scope == "https://accounts.x.ai/sign-in" || scope.contains("/sign-in") {
                legacyEntry = entry
            }
        }

        guard let chosen = oidcEntry ?? legacyEntry,
              let token = ProviderHTTPHelper.trimmedNonEmpty(chosen["key"] as? String)
        else {
            throw QuotaProviderError.missingCredential("Grok auth.json 中缺少有效 Token，请在下方配置")
        }

        if let expiresAt = QuotaFormatter.parseDate(chosen["expires_at"] as? String),
           Date() >= expiresAt {
            throw QuotaProviderError.unauthorized("Grok 本地凭证已过期，请运行 `grok login` 或在下方配置")
        }

        let email = ProviderHTTPHelper.trimmedNonEmpty(chosen["email"] as? String)
        let authMode = (chosen["auth_mode"] as? String)?.lowercased()
        let plan = authMode == "oidc" ? "SuperGrok" : nil
        return .grokBearer(token: token, email: email, plan: plan)
    }

    private func resolveGrokHomeURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let custom = ProviderHTTPHelper.trimmedNonEmpty(env["GROK_HOME"]) {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok", isDirectory: true)
    }

    private func normalizeCookieHeader(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard value.contains("=") else { return nil }
        return value
    }

    // MARK: - Cursor Desktop Auth & Unified Usage API

    private func loadCursorDesktopSession() -> GrokAuth? {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        guard FileManager.default.fileExists(atPath: dbURL.path),
              let rawToken = readCursorItem(key: "cursorAuth/accessToken", dbURL: dbURL)
        else {
            return nil
        }

        let accessToken: String
        let safePrefix = "cursor-safe-storage:v1:"
        if rawToken.hasPrefix(safePrefix) {
            let b64 = String(rawToken.dropFirst(safePrefix.count))
            guard let encrypted = Data(base64Encoded: b64),
                  let key = resolveCursorSafeStorageKey(),
                  let decrypted = decryptChromiumSafeStorage(encrypted, key: key)
            else {
                return nil
            }
            accessToken = decrypted
        } else {
            accessToken = rawToken
        }

        guard let claims = ProviderHTTPHelper.decodeJWTClaims(accessToken),
              let sub = ProviderHTTPHelper.trimmedNonEmpty(claims["sub"] as? String),
              let userID = sub.split(separator: "|", omittingEmptySubsequences: true).last.map(String.init),
              !userID.isEmpty
        else {
            return nil
        }

        if let exp = claims["exp"] as? Double, Date(timeIntervalSince1970: exp).timeIntervalSinceNow <= 60 {
            return nil
        }

        let email = ProviderHTTPHelper.trimmedNonEmpty(claims["email"] as? String)
            ?? readCursorItem(key: "cursorAuth/cachedEmail", dbURL: dbURL)
        let cookieHeader = "WorkosCursorSessionToken=\(userID)%3A%3A\(accessToken)"
        return .cursorCookie(header: cookieHeader, email: email)
    }

    private func readCursorItem(key: String, dbURL: URL) -> String? {
        if let value = queryCursorSQLite(key: key, dbPath: dbURL.path, immutable: false) {
            return value
        }
        let walPath = dbURL.path + "-wal"
        if !FileManager.default.fileExists(atPath: walPath) {
            return queryCursorSQLite(key: key, dbPath: dbURL.path, immutable: true)
        }
        return nil
    }

    private func queryCursorSQLite(key: String, dbPath: String, immutable: Bool) -> String? {
        var db: OpaquePointer?
        let uri = immutable ? "file:\(dbPath)?immutable=1" : "file:\(dbPath)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let database = db
        else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(database) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              let statement = stmt
        else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, key, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let cStr = sqlite3_column_text(statement, 0)
        else {
            return nil
        }
        return ProviderHTTPHelper.trimmedNonEmpty(String(cString: cStr))
    }

    private func resolveCursorSafeStorageKey() -> Data? {
        if let cached = Self.cursorKeyLock.withLock({ Self.cachedSafeStorageKey }) {
            return cached
        }

        for account in ["Cursor Key", "Cursor"] {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = ["find-generic-password", "-s", "Cursor Safe Storage", "-a", account, "-w"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      let password = ProviderHTTPHelper.trimmedNonEmpty(String(data: data, encoding: .utf8))
                else {
                    continue
                }
                let derived = deriveChromiumAESKey(from: password)
                Self.cursorKeyLock.withLock {
                    Self.cachedSafeStorageKey = derived
                }
                return derived
            } catch {
                continue
            }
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

    private func decryptChromiumSafeStorage(_ encrypted: Data, key: Data) -> String? {
        guard encrypted.count > 3, encrypted.starts(with: Data("v10".utf8)) else { return nil }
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
        return ProviderHTTPHelper.trimmedNonEmpty(String(data: out, encoding: .utf8))
    }

    private func fetchViaCursorDashboard(cookieHeader: String, email: String?) async throws -> PlatformQuotaSnapshot {
        async let unifiedTask: CursorUnifiedUsagePayload? = try? fetchCursorJSON(
            path: "/api/dashboard/v2/usage-status?scope=user",
            method: "GET",
            cookieHeader: cookieHeader
        )
        async let sandTask: CursorSandUsagePayload? = try? fetchCursorJSON(
            path: "/api/dashboard/get-sand-usage-status",
            method: "POST",
            cookieHeader: cookieHeader
        )
        async let summaryTask: CursorSummaryPayload? = try? fetchCursorJSON(
            path: "/api/usage-summary",
            method: "GET",
            cookieHeader: cookieHeader
        )

        let unified = await unifiedTask
        let sand = await sandTask
        let summary = await summaryTask

        // 1. 优先使用 The X Subscription 共享周额度池（v2/usage-status + get-sand-usage-status）
        var weeklyWindow: QuotaWindowInfo?
        if let weekly = unified?.weeklyIncludedUsage,
           let budget = weekly.budgetCents, budget > 0,
           let used = weekly.usedCents {
            let usedPercent = (used / budget) * 100.0
            let remaining = max(0, min(100, 100.0 - usedPercent))
            weeklyWindow = QuotaWindowInfo(
                remainingPercent: remaining,
                resetsAt: QuotaFormatter.parseDate(weekly.resetsAt),
                resetDescription: nil
            )
        } else if let sand, let usedPercent = sand.usagePercent {
            let remaining = max(0, min(100, 100.0 - usedPercent))
            weeklyWindow = QuotaWindowInfo(
                remainingPercent: remaining,
                resetsAt: QuotaFormatter.parseDate(sand.nextResetTimestampUtc),
                resetDescription: nil
            )
        }

        // 若没有共享周池数据，则回退旧版 Cursor 月度/套餐额度
        if weeklyWindow == nil, let summary {
            if let totalUsed = summary.individualUsage?.plan?.totalPercentUsed {
                let remaining = max(0, min(100, 100.0 - totalUsed))
                weeklyWindow = QuotaWindowInfo(
                    remainingPercent: remaining,
                    resetsAt: QuotaFormatter.parseDate(summary.billingCycleEnd),
                    resetDescription: nil
                )
            } else if let limit = summary.individualUsage?.plan?.limit, limit > 0,
                      let used = summary.individualUsage?.plan?.used {
                let remaining = max(0, min(100, 100.0 - (Double(used) / Double(limit)) * 100.0))
                weeklyWindow = QuotaWindowInfo(
                    remainingPercent: remaining,
                    resetsAt: QuotaFormatter.parseDate(summary.billingCycleEnd),
                    resetDescription: nil
                )
            }
        }

        guard let weeklyWindow else {
            throw QuotaProviderError.unauthorized("Cursor / Grok 会话已失效或未订阅，请打开 Cursor 登录或重新配置")
        }

        let planName = ProviderHTTPHelper.trimmedNonEmpty(sand?.cursorPlanName)
            ?? ProviderHTTPHelper.trimmedNonEmpty(summary?.membershipType?.capitalized)
        let detailNote = formatProductBreakdown(unified?.weeklyIncludedUsageByProduct)

        return PlatformQuotaSnapshot(
            platform: .grok,
            sessionWindow: nil,
            weeklyWindow: weeklyWindow,
            planName: planName,
            accountEmail: email,
            detailNote: detailNote,
            updatedAt: Date(),
            errorMessage: nil
        )
    }

    private func fetchCursorJSON<T: Decodable>(
        path: String,
        method: String,
        cookieHeader: String
    ) async throws -> T {
        guard let url = URL(string: Self.cursorBaseURL + path) else {
            throw QuotaProviderError.invalidResponse("Cursor URL 无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("QuotaBar", forHTTPHeaderField: "User-Agent")
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.cursorBaseURL, forHTTPHeaderField: "Origin")
            request.httpBody = Data("{}".utf8)
        }
        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw QuotaProviderError.unauthorized("Cursor 会话已过期")
        }
        guard response.statusCode == 200 else {
            throw QuotaProviderError.networkFailure("Cursor 接口异常（HTTP \(response.statusCode)）")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func formatProductBreakdown(_ items: [CursorUnifiedUsagePayload.ProductUsage]?) -> String? {
        guard let items, !items.isEmpty else { return nil }
        let parts: [String] = items.compactMap { item in
            guard let cents = item.cents, cents > 0,
                  let product = ProviderHTTPHelper.trimmedNonEmpty(item.product)
            else {
                return nil
            }
            let label: String
            switch product.lowercased() {
            case "cursor": label = "Cursor"
            case "grok-bot": label = "Grok Bot"
            case "grok-chat": label = "Grok Chat"
            case "grok-build": label = "Grok Build"
            default: label = product
            }
            return String(format: "%@ $%.2f", label, cents / 100.0)
        }
        guard !parts.isEmpty else { return nil }
        return "共享周池：" + parts.joined(separator: " · ")
    }

    // MARK: - CLI Proxy Billing Fetcher

    private func fetchViaCreditsProxy(token: String) async throws -> PlatformQuotaSnapshot {
        var request = URLRequest(url: Self.proxyEndpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("xai-grok-cli", forHTTPHeaderField: "x-xai-token-auth")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("QuotaBar", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        switch response.statusCode {
        case 200:
            return try parseCreditsProxyResponse(data: data)
        case 401, 403:
            throw QuotaProviderError.unauthorized("Grok Token 无效或已过期（HTTP \(response.statusCode)）")
        default:
            throw QuotaProviderError.networkFailure("Grok 接口异常（HTTP \(response.statusCode)）")
        }
    }

    private func parseCreditsProxyResponse(data: Data) throws -> PlatformQuotaSnapshot {
        let decoded: GrokCreditsResponse
        do {
            decoded = try JSONDecoder().decode(GrokCreditsResponse.self, from: data)
        } catch {
            throw QuotaProviderError.invalidResponse("Grok 响应解析失败")
        }
        guard let config = decoded.config else {
            throw QuotaProviderError.invalidResponse("Grok 响应缺少 config 字段")
        }

        let currentPeriodEnd = QuotaFormatter.parseDate(config.currentPeriod?.end)
        let resetsAt = currentPeriodEnd ?? QuotaFormatter.parseDate(config.billingPeriodEnd)
        let periodStartRaw = currentPeriodEnd == nil ? config.billingPeriodStart : config.currentPeriod?.start
        let periodStart = QuotaFormatter.parseDate(periodStartRaw)

        let usedPercent: Double?
        if let reported = config.creditUsagePercent, reported.isFinite {
            usedPercent = reported
        } else if let cap = config.onDemandCap?.val, cap > 0, let used = config.onDemandUsed?.val {
            usedPercent = (used / cap) * 100.0
        } else {
            usedPercent = nil
        }

        guard let usedPercent else {
            return PlatformQuotaSnapshot(platform: .grok, updatedAt: Date(), errorMessage: nil)
        }

        let remaining = max(0, min(100, 100.0 - usedPercent))
        let tier = ProviderHTTPHelper.trimmedNonEmpty(config.subscriptionTier ?? decoded.subscriptionTier)
        let window = QuotaWindowInfo(remainingPercent: remaining, resetsAt: resetsAt, resetDescription: nil)

        let isShortSessionWindow: Bool = {
            if let start = periodStart, let end = resetsAt {
                return end.timeIntervalSince(start) <= 12 * 3600
            }
            if let end = resetsAt {
                return end.timeIntervalSinceNow <= 6 * 3600
            }
            return false
        }()

        return PlatformQuotaSnapshot(
            platform: .grok,
            sessionWindow: isShortSessionWindow ? window : nil,
            weeklyWindow: isShortSessionWindow ? nil : window,
            planName: formatTierName(tier),
            accountEmail: nil,
            updatedAt: Date(),
            errorMessage: nil
        )
    }

    // MARK: - Web gRPC-Web Billing Fetcher

    private func fetchViaWebGRPC(
        authorization: String?,
        cookieHeader: String?,
        bearerFallback: String? = nil
    ) async throws -> PlatformQuotaSnapshot {
        var request = URLRequest(url: Self.webBillingEndpoint)
        request.httpMethod = "POST"
        request.httpBody = Data([0x00, 0x00, 0x00, 0x00, 0x02, 0x08, 0x00])
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        } else if let bearerFallback {
            request.setValue("Bearer \(bearerFallback)", forHTTPHeaderField: "Authorization")
        }
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.setValue("https://grok.com", forHTTPHeaderField: "Origin")
        request.setValue("https://grok.com/?_s=usage", forHTTPHeaderField: "Referer")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/grpc-web+proto", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "x-grpc-web")
        request.setValue("connect-es/2.1.1", forHTTPHeaderField: "x-user-agent")
        request.setValue("QuotaBar", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        guard response.statusCode == 200 else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw QuotaProviderError.unauthorized("Grok Cookie 或 Token 已失效（HTTP \(response.statusCode)）")
            }
            throw QuotaProviderError.networkFailure("Grok 网页接口异常（HTTP \(response.statusCode)）")
        }

        if let status = grpcStatusFromHeaders(response.allHeaderFields), status != 0 {
            if status == 16 || status == 7 {
                throw QuotaProviderError.unauthorized("Grok 鉴权失败，请更新 Cookie 或运行 `grok login`")
            }
            throw QuotaProviderError.networkFailure("Grok RPC 错误（status=\(status)）")
        }
        if let status = grpcStatusFromTrailers(data), status != 0 {
            if status == 16 || status == 7 {
                throw QuotaProviderError.unauthorized("Grok 鉴权失败，请更新 Cookie 或运行 `grok login`")
            }
            throw QuotaProviderError.networkFailure("Grok RPC 错误（status=\(status)）")
        }

        return try parseGRPCWebPayload(data)
    }

    private func parseGRPCWebPayload(_ data: Data) throws -> PlatformQuotaSnapshot {
        var payloads = extractGRPCWebDataFrames(from: data)
        if payloads.isEmpty, let first = data.first, (first >> 3) > 0 {
            payloads = [data]
        }
        guard !payloads.isEmpty else {
            throw QuotaProviderError.invalidResponse("Grok 未返回有效配额数据")
        }

        var fixed32Values: [(path: [UInt64], value: Float, order: Int)] = []
        var varintValues: [(path: [UInt64], value: UInt64)] = []
        var order = 0

        for payload in payloads {
            scanProtobuf(payload, depth: 0, path: [], order: &order, fixed32: &fixed32Values, varints: &varintValues)
        }

        let parsedPercent = fixed32Values
            .filter { $0.path.last == 1 && $0.value.isFinite && $0.value >= 0 && $0.value <= 100 }
            .min { lhs, rhs in
                lhs.path.count == rhs.path.count ? lhs.order < rhs.order : lhs.path.count < rhs.path.count
            }
            .map { Double($0.value) }

        let now = Date()
        let resetDates = varintValues.compactMap { item -> (path: [UInt64], date: Date)? in
            guard item.value >= 1_700_000_000, item.value <= 2_100_000_000 else { return nil }
            return (item.path, Date(timeIntervalSince1970: TimeInterval(item.value)))
        }
        let futureResets = resetDates.filter { $0.date > now }
        let resetDate = futureResets.filter { $0.path == [1, 5, 1] }.map(\.date).min()
            ?? futureResets.map(\.date).min()

        let hasUsagePeriod = varintValues.contains { item in
            item.path.starts(with: [1, 6]) || (item.path == [1, 8, 1] && (item.value == 1 || item.value == 2))
        }
        let implicitZero = (parsedPercent == nil && fixed32Values.isEmpty && resetDate != nil && hasUsagePeriod)
        guard let usedPercent = parsedPercent ?? (implicitZero ? 0.0 : nil) else {
            throw QuotaProviderError.invalidResponse("无法从 Grok 响应中解析剩余额度")
        }

        let remaining = max(0, min(100, 100.0 - usedPercent))
        let window = QuotaWindowInfo(remainingPercent: remaining, resetsAt: resetDate, resetDescription: nil)
        let isShortSession = resetDate.map { $0.timeIntervalSince(now) <= 6 * 3600 } ?? false

        return PlatformQuotaSnapshot(
            platform: .grok,
            sessionWindow: isShortSession ? window : nil,
            weeklyWindow: isShortSession ? nil : window,
            planName: nil,
            accountEmail: nil,
            updatedAt: now,
            errorMessage: nil
        )
    }

    private func enriching(
        _ snapshot: PlatformQuotaSnapshot,
        email: String?,
        fallbackPlan: String?
    ) -> PlatformQuotaSnapshot {
        PlatformQuotaSnapshot(
            platform: snapshot.platform,
            sessionWindow: snapshot.sessionWindow,
            weeklyWindow: snapshot.weeklyWindow,
            planName: snapshot.planName ?? fallbackPlan,
            accountEmail: snapshot.accountEmail ?? email,
            detailNote: snapshot.detailNote,
            updatedAt: snapshot.updatedAt,
            errorMessage: snapshot.errorMessage
        )
    }

    private func formatTierName(_ raw: String?) -> String? {
        guard let raw = ProviderHTTPHelper.trimmedNonEmpty(raw) else { return nil }
        let lower = raw.lowercased()
        if lower.contains("super") { return "SuperGrok" }
        if lower.contains("heavy") { return "SuperGrok Heavy" }
        if lower.contains("free") { return "Free" }
        return raw
    }

    // MARK: - gRPC-Web & Protobuf Wire Helpers

    private func extractGRPCWebDataFrames(from data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var frames: [Data] = []
        var index = 0
        while index + 5 <= bytes.count {
            let flags = bytes[index]
            guard flags == 0 || flags == 0x80 else { return [] }
            let length = (Int(bytes[index + 1]) << 24)
                | (Int(bytes[index + 2]) << 16)
                | (Int(bytes[index + 3]) << 8)
                | Int(bytes[index + 4])
            let start = index + 5
            let end = start + length
            guard length >= 0, end <= bytes.count else { return [] }
            if flags & 0x80 == 0 {
                frames.append(Data(bytes[start..<end]))
            }
            index = end
        }
        return frames
    }

    private func grpcStatusFromHeaders(_ headers: [AnyHashable: Any]) -> Int? {
        for (key, value) in headers {
            if String(describing: key).lowercased() == "grpc-status",
               let status = Int(String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)) {
                return status
            }
        }
        return nil
    }

    private func grpcStatusFromTrailers(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        var index = 0
        while index + 5 <= bytes.count {
            let flags = bytes[index]
            let length = (Int(bytes[index + 1]) << 24)
                | (Int(bytes[index + 2]) << 16)
                | (Int(bytes[index + 3]) << 8)
                | Int(bytes[index + 4])
            let start = index + 5
            let end = start + length
            guard length >= 0, end <= bytes.count else { break }
            if flags & 0x80 != 0,
               let text = String(data: Data(bytes[start..<end]), encoding: .utf8) {
                for line in text.components(separatedBy: .newlines) {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2,
                       parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "grpc-status",
                       let status = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) {
                        return status
                    }
                }
            }
            index = end
        }
        return nil
    }

    private func scanProtobuf(
        _ data: Data,
        depth: Int,
        path: [UInt64],
        order: inout Int,
        fixed32: inout [(path: [UInt64], value: Float, order: Int)],
        varints: inout [(path: [UInt64], value: UInt64)]
    ) {
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            guard let key = readVarint(bytes, index: &index), (key >> 3) > 0, (key >> 3) <= 536_870_911 else { return }
            let fieldNumber = key >> 3
            let wireType = key & 0x07
            let fieldPath = path + [fieldNumber]
            switch wireType {
            case 0:
                guard let value = readVarint(bytes, index: &index) else { return }
                varints.append((fieldPath, value))
            case 1:
                guard bytes.count - index >= 8 else { return }
                index += 8
            case 2:
                guard let len = readVarint(bytes, index: &index), len <= UInt64(bytes.count - index) else { return }
                let end = index + Int(len)
                let sub = Data(bytes[index..<end])
                index = end
                if depth < 4, isKnownBillingMessage(path: fieldPath) {
                    scanProtobuf(sub, depth: depth + 1, path: fieldPath, order: &order, fixed32: &fixed32, varints: &varints)
                }
            case 5:
                guard bytes.count - index >= 4 else { return }
                let bits = UInt32(bytes[index]) | (UInt32(bytes[index + 1]) << 8)
                    | (UInt32(bytes[index + 2]) << 16) | (UInt32(bytes[index + 3]) << 24)
                fixed32.append((fieldPath, Float(bitPattern: bits), order))
                order += 1
                index += 4
            default:
                return
            }
        }
    }

    private func isKnownBillingMessage(path: [UInt64]) -> Bool {
        switch path {
        case [1], [1, 2], [1, 3], [1, 4], [1, 5], [1, 6], [1, 7], [1, 8], [1, 12],
             [1, 6, 1], [1, 6, 2], [1, 6, 3], [1, 8, 2], [1, 8, 3], [1, 6, 3, 2], [1, 6, 3, 3]:
            return true
        default:
            return false
        }
    }

    private func readVarint(_ bytes: [UInt8], index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count, shift < 64 {
            let byte = bytes[index]
            index += 1
            if shift == 63, byte > 1 { return nil }
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}

// MARK: - Decodable Proxy & Cursor Models

private struct GrokCreditsResponse: Decodable {
    let config: CreditsConfig?
    let subscriptionTier: String?

    struct CreditsConfig: Decodable {
        let creditUsagePercent: Double?
        let currentPeriod: CurrentPeriod?
        let billingPeriodStart: String?
        let billingPeriodEnd: String?
        let onDemandCap: Amount?
        let onDemandUsed: Amount?
        let subscriptionTier: String?
    }

    struct CurrentPeriod: Decodable {
        let start: String?
        let end: String?
    }

    struct Amount: Decodable {
        let val: Double?
    }
}

private struct CursorUnifiedUsagePayload: Decodable {
    let availability: String?
    let weeklyIncludedUsage: WeeklyIncludedUsage?
    let weeklyIncludedUsageByProduct: [ProductUsage]?

    struct WeeklyIncludedUsage: Decodable {
        let usedCents: Double?
        let budgetCents: Double?
        let resetsAt: String?
    }

    struct ProductUsage: Decodable {
        let product: String?
        let cents: Double?
    }
}

private struct CursorSandUsagePayload: Decodable {
    let nextResetTimestampUtc: String?
    let usagePercent: Double?
    let cursorPlanName: String?
    let isUnified: Bool?
}

private struct CursorSummaryPayload: Decodable {
    let billingCycleEnd: String?
    let membershipType: String?
    let individualUsage: IndividualUsage?

    struct IndividualUsage: Decodable {
        let plan: Plan?
    }

    struct Plan: Decodable {
        let used: Int?
        let limit: Int?
        let totalPercentUsed: Double?
    }
}
