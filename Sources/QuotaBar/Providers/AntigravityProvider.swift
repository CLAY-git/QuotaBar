import Foundation
import SQLite3

struct AntigravityProvider: QuotaProvider {
    let platform: QuotaPlatform = .antigravity

    private static let cloudCodeBaseURL = "https://cloudcode-pa.googleapis.com"
    private static let dailyCloudCodeBaseURL = "https://daily-cloudcode-pa.googleapis.com"
    private static let googleTokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let googleUserInfoURL = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
    private static let consumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

    private static let userAgent: String = {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        let version = resolveInstalledAntigravityVersion() ?? "2.36.0"
        return "antigravity/hub/\(version) darwin/\(arch)"
    }()

    private static func resolveInstalledAntigravityVersion() -> String? {
        let candidates = [
            URL(fileURLWithPath: "/Applications/Antigravity.app/Contents/Info.plist"),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Antigravity.app/Contents/Info.plist")
        ]
        for plistURL in candidates {
            guard let dict = NSDictionary(contentsOf: plistURL),
                  let version = ProviderHTTPHelper.trimmedNonEmpty(dict["CFBundleShortVersionString"] as? String)
            else {
                continue
            }
            return version
        }
        return nil
    }

    private struct OAuthCredential {
        var accessToken: String
        var refreshToken: String?
        var expiryDate: Date?
        var idToken: String?
        var email: String?
        var projectID: String?
        var clientID: String?
        var clientSecret: String?

        var isExpiringSoon: Bool {
            guard let expiryDate else { return false }
            return expiryDate.timeIntervalSinceNow <= 60
        }
    }

    private static let tokenCacheLock = NSLock()
    private static var cachedTokenByRefresh: [String: (accessToken: String, expiryDate: Date)] = [:]

    func fetchQuota(manualCredential: String?) async throws -> PlatformQuotaSnapshot {
        // 1. 优先尝试使用手动配置或本地已保存的 Google OAuth 凭证查询官方 Cloud Code 接口
        if let credential = loadOAuthCredential(manualCredential: manualCredential) {
            do {
                return try await fetchViaRemoteOAuth(credential)
            } catch let error as QuotaProviderError {
                // 若手动配置了凭证并失败，直接暴露错误；否则尝试回退到本地 language_server
                if ProviderHTTPHelper.trimmedNonEmpty(manualCredential) != nil {
                    throw error
                }
                if let local = try? await fetchViaLocalLanguageServer() {
                    return local
                }
                throw error
            }
        }

        // 2. 回退探测本地运行中的 Antigravity language_server
        if let local = try? await fetchViaLocalLanguageServer() {
            return local
        }

        throw QuotaProviderError.missingCredential("未检测到 Antigravity 登录状态，请打开 Antigravity 登录或在下方配置 Token")
    }

    // MARK: - Remote Cloud Code OAuth Flow

    private func fetchViaRemoteOAuth(_ initial: OAuthCredential) async throws -> PlatformQuotaSnapshot {
        var cred = initial
        if let refreshToken = cred.refreshToken {
            let cached = Self.tokenCacheLock.withLock {
                Self.cachedTokenByRefresh[refreshToken]
            }
            if let cached, cached.expiryDate.timeIntervalSinceNow > 60 {
                cred.accessToken = cached.accessToken
                cred.expiryDate = cached.expiryDate
            }
        }

        if cred.isExpiringSoon, let refreshToken = cred.refreshToken {
            if let refreshed = try? await refreshOAuthToken(cred: cred, refreshToken: refreshToken) {
                cred = refreshed
            }
        }

        do {
            return try await performRemoteQuotaQuery(cred: cred)
        } catch QuotaProviderError.unauthorized {
            if let refreshToken = cred.refreshToken {
                Self.tokenCacheLock.withLock {
                    _ = Self.cachedTokenByRefresh.removeValue(forKey: refreshToken)
                }
                let refreshed = try await refreshOAuthToken(cred: cred, refreshToken: refreshToken)
                return try await performRemoteQuotaQuery(cred: refreshed)
            }
            throw QuotaProviderError.unauthorized("Antigravity OAuth Token 已过期，请在下方更新或重新登录")
        }
    }

    private func performRemoteQuotaQuery(cred: OAuthCredential) async throws -> PlatformQuotaSnapshot {
        let codeAssist = try await loadCodeAssist(accessToken: cred.accessToken)
        let projectID = cred.projectID ?? codeAssist.projectID
        let planName = resolvePlanName(from: codeAssist)
        let email: String?
        if let cachedEmail = cred.email ?? (ProviderHTTPHelper.decodeJWTClaims(cred.idToken)?["email"] as? String) {
            email = cachedEmail
        } else {
            email = await fetchGoogleEmail(accessToken: cred.accessToken)
        }

        // 优先调用 retrieveUserQuotaSummary（提供精确的 5h 与周窗口）
        if let summaryPayload = try? await fetchQuotaSummary(accessToken: cred.accessToken, projectID: projectID),
           let snapshot = mapQuotaSummary(summaryPayload, planName: planName, email: email) {
            return snapshot
        }

        // 回退到 fetchAvailableModels + retrieveUserQuota
        let models = try await fetchAvailableModelQuotas(accessToken: cred.accessToken, projectID: projectID)
        guard !models.isEmpty else {
            throw QuotaProviderError.invalidResponse("Antigravity 未返回可用模型配额数据")
        }

        return mapModelQuotas(models, planName: planName, email: email)
    }

    private func loadCodeAssist(accessToken: String) async throws -> CodeAssistPayload {
        let body: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI"
            ]
        ]
        return try await postCloudCode(
            urlString: "\(Self.cloudCodeBaseURL)/v1internal:loadCodeAssist",
            accessToken: accessToken,
            body: body
        )
    }

    private func fetchQuotaSummary(accessToken: String, projectID: String?) async throws -> AGQuotaSummaryResponse {
        let body: [String: Any] = projectID.map { ["project": $0] } ?? [:]
        return try await postCloudCode(
            urlString: "\(Self.dailyCloudCodeBaseURL)/v1internal:retrieveUserQuotaSummary",
            accessToken: accessToken,
            body: body
        )
    }

    private func fetchAvailableModelQuotas(accessToken: String, projectID: String?) async throws -> [ModelQuotaEntry] {
        let body: [String: Any] = projectID.map { ["project": $0] } ?? [:]
        let available: FetchAvailableModelsPayload = try await postCloudCode(
            urlString: "\(Self.cloudCodeBaseURL)/v1internal:fetchAvailableModels",
            accessToken: accessToken,
            body: body
        )

        var entries = (available.models ?? [:]).compactMap { modelID, model -> ModelQuotaEntry? in
            guard let info = model.quotaInfo, let fraction = info.remainingFraction else { return nil }
            let label = ProviderHTTPHelper.trimmedNonEmpty(model.displayName)
                ?? ProviderHTTPHelper.trimmedNonEmpty(model.label)
                ?? modelID
            return ModelQuotaEntry(
                modelID: modelID,
                label: label,
                remainingFraction: fraction,
                resetTime: QuotaFormatter.parseDate(info.resetTime)
            )
        }

        // 若全部模型均为 100%，按 CodexBar 逻辑核对一次 retrieveUserQuota
        if !entries.isEmpty && entries.allSatisfy({ $0.remainingFraction >= 0.999 }) {
            if let bucketPayload: RetrieveUserQuotaPayload = try? await postCloudCode(
                urlString: "\(Self.cloudCodeBaseURL)/v1internal:retrieveUserQuota",
                accessToken: accessToken,
                body: body
            ), let buckets = bucketPayload.buckets {
                let verified = buckets.compactMap { b -> ModelQuotaEntry? in
                    guard let id = ProviderHTTPHelper.trimmedNonEmpty(b.modelId),
                          let frac = b.remainingFraction else { return nil }
                    return ModelQuotaEntry(
                        modelID: id,
                        label: id,
                        remainingFraction: frac,
                        resetTime: QuotaFormatter.parseDate(b.resetTime)
                    )
                }
                if !verified.isEmpty {
                    entries = verified
                }
            }
        }

        return entries
    }

    private func postCloudCode<T: Decodable>(
        urlString: String,
        accessToken: String,
        body: [String: Any]
    ) async throws -> T {
        guard let url = URL(string: urlString) else {
            throw QuotaProviderError.invalidResponse("Antigravity 请求地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        switch response.statusCode {
        case 200:
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                throw QuotaProviderError.invalidResponse("Antigravity 响应解析失败")
            }
        case 401:
            throw QuotaProviderError.unauthorized("Antigravity 登录态已过期")
        case 403:
            throw QuotaProviderError.unauthorized("Antigravity 接口拒绝访问（HTTP 403）")
        default:
            throw QuotaProviderError.networkFailure("Antigravity 服务异常（HTTP \(response.statusCode)）")
        }
    }

    private func fetchGoogleEmail(accessToken: String) async -> String? {
        var request = URLRequest(url: Self.googleUserInfoURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await ProviderHTTPHelper.performRequest(request),
              response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return ProviderHTTPHelper.trimmedNonEmpty(json["email"] as? String)
    }

    private func refreshOAuthToken(cred: OAuthCredential, refreshToken: String) async throws -> OAuthCredential {
        let client: (id: String, secret: String)
        if let cid = cred.clientID, let csec = cred.clientSecret {
            client = (cid, csec)
        } else if let discovered = discoverInstalledOAuthClient() {
            client = discovered
        } else {
            throw QuotaProviderError.unauthorized("缺少 OAuth Client 信息，无法自动刷新 Antigravity Token")
        }

        var request = URLRequest(url: Self.googleTokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let pairs = [
            "client_id": client.id,
            "client_secret": client.secret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ]
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let encodedBody = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        request.httpBody = encodedBody.data(using: .utf8)

        let (data, response) = try await ProviderHTTPHelper.performRequest(request)
        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = ProviderHTTPHelper.trimmedNonEmpty(json["access_token"] as? String)
        else {
            throw QuotaProviderError.unauthorized("Antigravity Token 刷新失败，请重新登录")
        }

        var updated = cred
        updated.accessToken = newAccess
        let expiry: Date
        if let expiresIn = json["expires_in"] as? Double {
            expiry = Date().addingTimeInterval(expiresIn)
        } else {
            expiry = Date().addingTimeInterval(3500)
        }
        updated.expiryDate = expiry
        if let idToken = ProviderHTTPHelper.trimmedNonEmpty(json["id_token"] as? String) {
            updated.idToken = idToken
        }
        Self.tokenCacheLock.withLock {
            Self.cachedTokenByRefresh[refreshToken] = (newAccess, expiry)
        }
        return updated
    }

    // MARK: - Local Credential Discovery

    private func loadOAuthCredential(manualCredential: String?) -> OAuthCredential? {
        if let manual = ProviderHTTPHelper.trimmedNonEmpty(manualCredential) {
            if manual.hasPrefix("{"), let data = manual.data(using: .utf8),
               let parsed = decodeOAuthJSON(data: data) {
                return parsed
            }
            if let token = ProviderHTTPHelper.extractBearerToken(from: manual) {
                return OAuthCredential(accessToken: token)
            }
        }

        let codexBarURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codexbar/antigravity/oauth_creds.json")
        if let data = try? Data(contentsOf: codexBarURL),
           let parsed = decodeOAuthJSON(data: data) {
            return parsed
        }

        // Antigravity 2.x 当前活跃登录凭证存储于 macOS Keychain (service="gemini", account="antigravity")
        if let keychainCred = loadCredentialFromKeychain() {
            return keychainCred
        }

        if let dbCred = loadCredentialFromAntigravityStateDB() {
            return dbCred
        }

        return nil
    }

    /// 从 macOS Keychain 读取 Antigravity 2.x 的 `go-keyring-base64:` 凭证
    private func loadCredentialFromKeychain() -> OAuthCredential? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let raw = ProviderHTTPHelper.trimmedNonEmpty(String(data: data, encoding: .utf8))
            else {
                return nil
            }
            return parseKeyringPayload(raw)
        } catch {
            return nil
        }
    }

    private func parseKeyringPayload(_ raw: String) -> OAuthCredential? {
        let jsonData: Data
        let prefix = "go-keyring-base64:"
        if raw.hasPrefix(prefix) {
            let b64 = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let decoded = Data(base64Encoded: b64) else { return nil }
            jsonData = decoded
        } else if let data = raw.data(using: .utf8) {
            jsonData = data
        } else {
            return nil
        }

        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        // 支持嵌套格式 `{"token": {...}, "id_token_email": "..."}` 或平铺格式
        let email = ProviderHTTPHelper.trimmedNonEmpty(
            (root["id_token_email"] as? String) ?? (root["email"] as? String)
        )
        let tokenObj = (root["token"] as? [String: Any]) ?? root
        guard let accessToken = ProviderHTTPHelper.trimmedNonEmpty(
            (tokenObj["access_token"] as? String) ?? (tokenObj["accessToken"] as? String)
        ) else {
            return nil
        }
        let refreshToken = ProviderHTTPHelper.trimmedNonEmpty(
            (tokenObj["refresh_token"] as? String) ?? (tokenObj["refreshToken"] as? String)
        )
        let idToken = ProviderHTTPHelper.trimmedNonEmpty(
            (tokenObj["id_token"] as? String) ?? (tokenObj["idToken"] as? String)
        )
        var expiryDate: Date?
        if let expiryStr = tokenObj["expiry"] as? String {
            expiryDate = QuotaFormatter.parseDate(expiryStr)
        } else if let ms = (tokenObj["expiry_date"] as? Double) ?? (tokenObj["expiresAt"] as? Double) {
            expiryDate = Date(timeIntervalSince1970: ms > 10_000_000_000 ? ms / 1000.0 : ms)
        }

        return OAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiryDate: expiryDate,
            idToken: idToken,
            email: email
        )
    }

    private func decodeOAuthJSON(data: Data) -> OAuthCredential? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let access = ProviderHTTPHelper.trimmedNonEmpty(
            (json["access_token"] as? String) ?? (json["accessToken"] as? String)
        ) else {
            return nil
        }
        let refresh = ProviderHTTPHelper.trimmedNonEmpty(
            (json["refresh_token"] as? String) ?? (json["refreshToken"] as? String)
        )
        let idToken = ProviderHTTPHelper.trimmedNonEmpty(
            (json["id_token"] as? String) ?? (json["idToken"] as? String)
        )
        let email = ProviderHTTPHelper.trimmedNonEmpty(json["email"] as? String)
        let projectID = ProviderHTTPHelper.trimmedNonEmpty(
            (json["project_id"] as? String) ?? (json["projectId"] as? String)
        )
        let clientID = ProviderHTTPHelper.trimmedNonEmpty(
            (json["client_id"] as? String) ?? (json["clientId"] as? String)
        )
        let clientSecret = ProviderHTTPHelper.trimmedNonEmpty(
            (json["client_secret"] as? String) ?? (json["clientSecret"] as? String)
        )
        var expiry: Date?
        if let ms = (json["expiry_date"] as? Double) ?? (json["expiresAt"] as? Double) {
            expiry = Date(timeIntervalSince1970: ms > 10_000_000_000 ? ms / 1000.0 : ms)
        }
        return OAuthCredential(
            accessToken: access,
            refreshToken: refresh,
            expiryDate: expiry,
            idToken: idToken,
            email: email,
            projectID: projectID,
            clientID: clientID,
            clientSecret: clientSecret
        )
    }

    /// 从 Antigravity 桌面客户端本地 SQLite 状态库解析 OAuth Token
    private func loadCredentialFromAntigravityStateDB() -> OAuthCredential? {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage/state.vscdb")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }

        var db: OpaquePointer?
        let uri = "file:\(dbURL.path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let database = db
        else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        let query = "SELECT value FROM ItemTable WHERE key = 'antigravityUnifiedStateSync.oauthToken' LIMIT 1"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement
        else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cString = sqlite3_column_text(stmt, 0)
        else {
            return nil
        }

        let base64Value = String(cString: cString)
        guard let outerData = Data(base64Encoded: base64Value) else { return nil }
        return parseStateSyncOAuthProtobuf(outerData)
    }

    private func parseStateSyncOAuthProtobuf(_ outerData: Data) -> OAuthCredential? {
        // 外层结构：field 1 -> field 2 -> field 1 为 Base64 编码的内层 Token Protobuf
        guard let outerFields = ProtoWireReader.fields(in: outerData),
              let f1 = outerFields.first(where: { $0.number == 1 })?.bytes,
              let f1Fields = ProtoWireReader.fields(in: f1),
              let f2 = f1Fields.first(where: { $0.number == 2 })?.bytes,
              let f2Fields = ProtoWireReader.fields(in: f2),
              let innerB64Data = f2Fields.first(where: { $0.number == 1 })?.bytes,
              let innerB64Str = String(data: innerB64Data, encoding: .utf8),
              let innerData = Data(base64Encoded: innerB64Str),
              let tokenFields = ProtoWireReader.fields(in: innerData)
        else {
            return nil
        }

        var accessToken: String?
        var refreshToken: String?
        var expiryDate: Date?

        for field in tokenFields {
            switch field.number {
            case 1:
                if let bytes = field.bytes {
                    accessToken = ProviderHTTPHelper.trimmedNonEmpty(String(data: bytes, encoding: .utf8))
                }
            case 3:
                if let bytes = field.bytes {
                    refreshToken = ProviderHTTPHelper.trimmedNonEmpty(String(data: bytes, encoding: .utf8))
                }
            case 4:
                if let bytes = field.bytes,
                   let tsFields = ProtoWireReader.fields(in: bytes),
                   let seconds = tsFields.first(where: { $0.number == 1 })?.varint {
                    expiryDate = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
            default:
                break
            }
        }

        guard let accessToken else { return nil }
        return OAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiryDate: expiryDate
        )
    }

    private static let clientDiscoveryLock = NSLock()
    private static var cachedOAuthClient: (id: String, secret: String)?
    private static var hasAttemptedClientDiscovery = false

    private func discoverInstalledOAuthClient() -> (id: String, secret: String)? {
        Self.clientDiscoveryLock.lock()
        if Self.hasAttemptedClientDiscovery {
            let cached = Self.cachedOAuthClient
            Self.clientDiscoveryLock.unlock()
            return cached
        }
        Self.clientDiscoveryLock.unlock()

        let appRoots = [
            URL(fileURLWithPath: "/Applications/Antigravity.app", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Antigravity.app", isDirectory: true)
        ]
        let relativePaths = [
            "Contents/Resources/app/out/main.js",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos",
            "Contents/Resources/bin/language_server"
        ]
        var found: (id: String, secret: String)?
        for appURL in appRoots {
            for rel in relativePaths {
                let fileURL = appURL.appendingPathComponent(rel)
                guard FileManager.default.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
                      let pair = extractOAuthClient(from: data)
                else {
                    continue
                }
                found = pair
                break
            }
            if found != nil { break }
        }

        Self.clientDiscoveryLock.lock()
        Self.cachedOAuthClient = found
        Self.hasAttemptedClientDiscovery = true
        Self.clientDiscoveryLock.unlock()
        return found
    }

    private func extractOAuthClient(from data: Data) -> (id: String, secret: String)? {
        if let pair = extractBinaryOAuthClient(in: data) {
            return pair
        }
        // 回退：纯文本文件仅当唯一匹配时使用
        let secretMarker = Data("GOCSPX-".utf8)
        var searchRange = data.startIndex..<data.endIndex
        var secrets: [String] = []
        while let match = data.range(of: secretMarker, in: searchRange) {
            searchRange = match.upperBound..<data.endIndex
            let end = min(data.endIndex, match.upperBound + 28)
            if let str = String(data: data[match.lowerBound..<end], encoding: .ascii),
               str.range(of: #"^GOCSPX-[A-Za-z0-9_-]{28}$"#, options: .regularExpression) != nil {
                secrets.append(str)
                if secrets.count > 2 { break }
            }
        }
        if secrets.count == 1, data.range(of: Data(Self.consumerClientID.utf8)) != nil, let secret = secrets.first {
            return (Self.consumerClientID, secret)
        }
        return nil
    }

    /// 从 Mach-O `__TEXT.__text` 指令配对中精确提取 `clientID` 与对应的 `clientSecret`（支持 arm64 与 x86_64）
    private func extractBinaryOAuthClient(in data: Data) -> (id: String, secret: String)? {
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
        guard data.count >= 32, word(0) == 0xFEED_FACF,
              [0x0100_000C, 0x0100_0007].contains(word(4)),
              Int(word(20)) <= data.count - 32 else { return nil }

        let commandsEnd = 32 + Int(word(20))
        var command = 32
        var firstClient: (id: String, secret: String)?

        for _ in 0..<min(word(16), 4096) {
            guard command <= commandsEnd - 8 else { return nil }
            let size = Int(word(command + 4))
            guard size >= 8, size <= commandsEnd - command else { return nil }
            defer { command += size }

            guard word(command) == 0x19, size >= 72,
                  data[command + 8..<command + 24].starts(with: Data("__TEXT\0".utf8)),
                  word(command + 24) & 4095 == 0,
                  word(command + 40) == 0, word(command + 44) == 0,
                  word(command + 52) == 0,
                  Int(word(command + 48)) <= data.count else { continue }

            let textEnd = Int(word(command + 48))
            let sections = Int(word(command + 64))
            guard sections <= (size - 72) / 80 else { return nil }

            for index in 0..<sections {
                let section = command + 72 + index * 80
                guard data[section..<section + 16].starts(with: Data("__text\0".utf8)),
                      word(section + 44) == 0 else { continue }
                let start = Int(word(section + 48))
                let length = Int(word(section + 40))
                guard start >= commandsEnd, start <= textEnd, length <= textEnd - start else { continue }

                let intel = word(4) == 0x0100_0007
                let marker = Data(intel ? [0x48, 0xC7, 0x40, 0x08] : [0x01, 0x08, 0x00, 0xA9])
                var range = start..<(start + length)

                while let match = data.range(of: marker, in: range) {
                    range = match.upperBound..<range.upperBound
                    let record = match.lowerBound - (intel ? 0 : 12)
                    guard record >= start, record <= start + length - (intel ? 37 : 32) else { continue }

                    func reference(_ offset: Int) -> (Int, Int)? {
                        if intel {
                            guard word(offset) & 0x00FF_FFFF == 0x000D_8D48 else { return nil }
                            return (offset + 7 + Int(Int32(bitPattern: word(offset + 3))), 0)
                        }
                        let page = word(offset)
                        let add = word(offset + 4)
                        let count = word(offset + 8)
                        guard offset % 4 == 0, page & 0x9F00_001F == 0x9000_0001,
                              add & 0xFFC0_03FF == 0x9100_0021,
                              count & 0xFFE0_001F == 0xD280_0002 else { return nil }
                        let immediate = ((page >> 5) & 0x7FFFF) << 2 | ((page >> 29) & 3)
                        let pages = Int(Int32(bitPattern: immediate << 11) >> 11)
                        return (
                            (offset & ~4095) + pages * 4096 + Int((add >> 10) & 4095),
                            Int((count >> 5) & 0xFFFF)
                        )
                    }

                    let id: (Int, Int)
                    let secret: (Int, Int)
                    if intel {
                        guard let idRef = reference(record + 8), let secretRef = reference(record + 26),
                              data[record + 15..<record + 22] == Data([0x48, 0x89, 0x08, 0x48, 0xC7, 0x40, 0x18]),
                              word(record + 33) == 0x1048_8948 else { continue }
                        id = (idRef.0, Int(word(record + 4)))
                        secret = (secretRef.0, Int(word(record + 22)))
                    } else {
                        guard let idRef = reference(record), let secretRef = reference(record + 16),
                              word(record + 28) == 0xA901_0801 else { continue }
                        id = idRef
                        secret = secretRef
                    }

                    guard (30...256).contains(id.1), secret.1 == 35,
                          id.0 >= commandsEnd, id.0 <= textEnd - id.1,
                          secret.0 >= commandsEnd, secret.0 <= textEnd - secret.1,
                          let clientID = String(data: data[id.0..<id.0 + id.1], encoding: .ascii),
                          let clientSecret = String(data: data[secret.0..<secret.0 + secret.1], encoding: .ascii),
                          clientID.range(
                              of: #"^[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$"#,
                              options: .regularExpression
                          ) != nil,
                          clientSecret.range(
                              of: #"^GOCSPX-[A-Za-z0-9_-]{28}$"#,
                              options: .regularExpression
                          ) != nil
                    else { continue }

                    let pair = (clientID, clientSecret)
                    if clientID == Self.consumerClientID { return pair }
                    if firstClient == nil { firstClient = pair }
                }
            }
        }
        return firstClient
    }

    // MARK: - Local Language Server Probe Fallback

    private func fetchViaLocalLanguageServer() async throws -> PlatformQuotaSnapshot {
        let processes = try await runCommand(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,command="]
        )
        let matched = processes
            .split(separator: "\n")
            .compactMap { line -> (pid: Int, csrf: String)? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2, let pid = Int(parts[0]) else { return nil }
                let cmd = String(parts[1])
                let lower = cmd.lowercased()
                guard lower.contains("language_server") && lower.contains("antigravity"),
                      let csrf = extractFlag("--csrf_token", from: cmd)
                else {
                    return nil
                }
                return (pid, csrf)
            }

        guard let proc = matched.first else {
            throw QuotaProviderError.missingCredential("未检测到带 CSRF Token 的本地 Antigravity 进程")
        }

        let lsofOutput = try await runCommand(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", "\(proc.pid)"]
        )
        let ports = parseListeningPorts(from: lsofOutput)
        guard !ports.isEmpty else {
            throw QuotaProviderError.networkFailure("未检测到 Antigravity 本地监听端口")
        }

        let delegate = LocalhostTrustDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        for port in ports {
            for scheme in ["https", "http"] {
                if let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.httpBody = try? JSONSerialization.data(withJSONObject: ["forceRefresh": true])
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
                    req.setValue(proc.csrf, forHTTPHeaderField: "X-Codeium-Csrf-Token")
                    if let (data, resp) = try? await session.data(for: req),
                       let http = resp as? HTTPURLResponse, http.statusCode == 200,
                       let summary = try? JSONDecoder().decode(AGQuotaSummaryResponse.self, from: data),
                       let mapped = mapQuotaSummary(summary, planName: nil, email: nil) {
                        return mapped
                    }
                }
            }
        }

        throw QuotaProviderError.networkFailure("无法连接本地 Antigravity 服务")
    }

    private func runCommand(executable: String, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let output = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(returning: output)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func extractFlag(_ flag: String, from command: String) -> String? {
        let pattern = "\(NSRegularExpression.escapedPattern(for: flag))[=\\s]+([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        guard let match = regex.firstMatch(in: command, options: [], range: range),
              let tokenRange = Range(match.range(at: 1), in: command)
        else { return nil }
        return String(command[tokenRange])
    }

    private func parseListeningPorts(from output: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #":(\d+)\s+\(LISTEN\)"#) else { return [] }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        var ports = Set<Int>()
        regex.enumerateMatches(in: output, options: [], range: range) { match, _, _ in
            if let match, let r = Range(match.range(at: 1), in: output), let port = Int(output[r]) {
                ports.insert(port)
            }
        }
        return ports.sorted()
    }

    // MARK: - Mapping Helpers

    private func resolvePlanName(from codeAssist: CodeAssistPayload) -> String? {
        if let name = ProviderHTTPHelper.trimmedNonEmpty(codeAssist.paidTier?.name) {
            return name
        }
        if let planType = ProviderHTTPHelper.trimmedNonEmpty(codeAssist.planInfo?.planType) {
            return planType
        }
        switch codeAssist.currentTier?.id {
        case "standard-tier": return "Paid"
        case "free-tier": return "Free"
        case "legacy-tier": return "Legacy"
        default: return ProviderHTTPHelper.trimmedNonEmpty(codeAssist.currentTier?.name)
        }
    }

    private func mapQuotaSummary(
        _ payload: AGQuotaSummaryResponse,
        planName: String?,
        email: String?
    ) -> PlatformQuotaSnapshot? {
        let groups = payload.resolvedGroups
        let allBuckets = groups.flatMap { $0.buckets ?? [] }
            .filter { !($0.disabled ?? false) && $0.resolvedRemainingFraction != nil }
        guard !allBuckets.isEmpty else { return nil }

        var sessionBuckets: [QuotaWindowInfo] = []
        var weeklyBuckets: [QuotaWindowInfo] = []
        var otherBuckets: [QuotaWindowInfo] = []

        for bucket in allBuckets {
            guard let fraction = bucket.resolvedRemainingFraction else { continue }
            let percent = max(0, min(100, fraction * 100.0))
            let resetDate = QuotaFormatter.parseDate(bucket.resetTime)
            let window = QuotaWindowInfo(
                remainingPercent: percent,
                resetsAt: resetDate,
                resetDescription: ProviderHTTPHelper.trimmedNonEmpty(bucket.description)
            )
            switch classifyBucket(bucket) {
            case .session: sessionBuckets.append(window)
            case .weekly: weeklyBuckets.append(window)
            case .other: otherBuckets.append(window)
            }
        }

        let mostConstrainedSession = sessionBuckets.min(by: { $0.remainingPercent < $1.remainingPercent })
            ?? otherBuckets.min(by: { $0.remainingPercent < $1.remainingPercent })
        let mostConstrainedWeekly = weeklyBuckets.min(by: { $0.remainingPercent < $1.remainingPercent })

        guard mostConstrainedSession != nil || mostConstrainedWeekly != nil else { return nil }

        return PlatformQuotaSnapshot(
            platform: .antigravity,
            sessionWindow: mostConstrainedSession,
            weeklyWindow: mostConstrainedWeekly,
            planName: planName,
            accountEmail: email,
            updatedAt: Date(),
            errorMessage: nil
        )
    }

    private enum BucketCadence {
        case session
        case weekly
        case other
    }

    private func classifyBucket(_ bucket: AGQuotaSummaryResponse.Bucket) -> BucketCadence {
        let candidates = [bucket.window, bucket.bucketId, bucket.id, bucket.displayName, bucket.name]
            .compactMap { ProviderHTTPHelper.trimmedNonEmpty($0)?.lowercased().replacingOccurrences(of: "_", with: "-") }

        for text in candidates {
            if text.contains("5h") || text.contains("5-hour") || text.contains("five-hour") || text.contains("session") {
                return .session
            }
            if text.contains("weekly") || text.contains("7d") || text.contains("week") {
                return .weekly
            }
        }
        return .other
    }

    private func mapModelQuotas(
        _ entries: [ModelQuotaEntry],
        planName: String?,
        email: String?
    ) -> PlatformQuotaSnapshot {
        // 过滤非主文本配额（如 image / autocomplete / lite），避免噪声拉低展示
        let textEntries = entries.filter { entry in
            let lower = (entry.modelID + " " + entry.label).lowercased()
            return !lower.contains("image") && !lower.contains("autocomplete") && !lower.hasPrefix("tab_")
        }
        let targetPool = textEntries.isEmpty ? entries : textEntries

        // 将接近 7 天的重置周期归为周窗口，其余归为 5h 滚动窗口
        let now = Date()
        var sessionCandidate: ModelQuotaEntry?
        var weeklyCandidate: ModelQuotaEntry?

        for entry in targetPool {
            if let reset = entry.resetTime, reset.timeIntervalSince(now) > 36 * 3600 {
                if weeklyCandidate == nil || entry.remainingFraction < weeklyCandidate!.remainingFraction {
                    weeklyCandidate = entry
                }
            } else {
                if sessionCandidate == nil || entry.remainingFraction < sessionCandidate!.remainingFraction {
                    sessionCandidate = entry
                }
            }
        }

        let sessionWindow = sessionCandidate.map {
            QuotaWindowInfo(
                remainingPercent: max(0, min(100, $0.remainingFraction * 100.0)),
                resetsAt: $0.resetTime,
                resetDescription: nil
            )
        }
        let weeklyWindow = weeklyCandidate.map {
            QuotaWindowInfo(
                remainingPercent: max(0, min(100, $0.remainingFraction * 100.0)),
                resetsAt: $0.resetTime,
                resetDescription: nil
            )
        }

        return PlatformQuotaSnapshot(
            platform: .antigravity,
            sessionWindow: sessionWindow,
            weeklyWindow: weeklyWindow,
            planName: planName,
            accountEmail: email,
            updatedAt: Date(),
            errorMessage: nil
        )
    }
}

// MARK: - Localhost Self-Signed TLS Delegate

private final class LocalhostTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handleChallenge(challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handleChallenge(challenge)
    }

    private func handleChallenge(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let host = challenge.protectionSpace.host.lowercased()
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           (host == "127.0.0.1" || host == "localhost"),
           let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

// MARK: - Minimal Protobuf Wire Reader

private enum ProtoWireReader {
    struct Field {
        let number: UInt64
        let varint: UInt64?
        let bytes: Data?
    }

    static func fields(in data: Data) -> [Field]? {
        let raw = [UInt8](data)
        var result: [Field] = []
        var index = 0
        while index < raw.count {
            guard let key = readVarint(raw, index: &index), (key >> 3) > 0 else { return nil }
            let fieldNumber = key >> 3
            let wireType = key & 0x07
            switch wireType {
            case 0:
                guard let value = readVarint(raw, index: &index) else { return nil }
                result.append(Field(number: fieldNumber, varint: value, bytes: nil))
            case 1:
                guard raw.count - index >= 8 else { return nil }
                index += 8
            case 2:
                guard let len = readVarint(raw, index: &index), len <= UInt64(raw.count - index) else { return nil }
                let end = index + Int(len)
                result.append(Field(number: fieldNumber, varint: nil, bytes: Data(raw[index..<end])))
                index = end
            case 5:
                guard raw.count - index >= 4 else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return result
    }

    private static func readVarint(_ bytes: [UInt8], index: inout Int) -> UInt64? {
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

// MARK: - Decodable Cloud Code Models

private struct ModelQuotaEntry {
    let modelID: String
    let label: String
    let remainingFraction: Double
    let resetTime: Date?
}

private struct CodeAssistPayload: Decodable {
    let planInfo: PlanInfo?
    let currentTier: TierInfo?
    let paidTier: TierInfo?
    let cloudaicompanionProject: ProjectRef?

    var projectID: String? {
        ProviderHTTPHelper.trimmedNonEmpty(cloudaicompanionProject?.value)
    }

    struct PlanInfo: Decodable {
        let planType: String?
    }

    struct TierInfo: Decodable {
        let id: String?
        let name: String?
    }

    struct ProjectRef: Decodable {
        let value: String?

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let str = try? single.decode(String.self) {
                self.value = str
                return
            }
            let keyed = try decoder.container(keyedBy: CodingKeys.self)
            self.value = (try? keyed.decodeIfPresent(String.self, forKey: .id))
                ?? (try? keyed.decodeIfPresent(String.self, forKey: .projectId))
        }

        enum CodingKeys: String, CodingKey {
            case id
            case projectId
        }
    }
}

private struct AGQuotaSummaryResponse: Decodable {
    let response: SummaryPayload?
    let summary: SummaryPayload?
    let groups: [Group]?

    var resolvedGroups: [Group] {
        response?.groups ?? summary?.groups ?? groups ?? []
    }

    struct SummaryPayload: Decodable {
        let groups: [Group]?
    }

    struct Group: Decodable {
        let displayName: String?
        let name: String?
        let buckets: [Bucket]?
    }

    struct Bucket: Decodable {
        let bucketId: String?
        let id: String?
        let displayName: String?
        let name: String?
        let description: String?
        let disabled: Bool?
        let remainingFraction: Double?
        let remaining: RemainingWrapper?
        let resetTime: String?
        let window: String?

        var resolvedRemainingFraction: Double? {
            remainingFraction ?? remaining?.remainingFraction
        }
    }

    struct RemainingWrapper: Decodable {
        let remainingFraction: Double?
        let value: Double?
        let oneofCase: String?

        enum CodingKeys: String, CodingKey {
            case remainingFraction
            case value
            case oneofCase = "case"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let direct = try? container.decodeIfPresent(Double.self, forKey: .remainingFraction)
            let caseVal = try? container.decodeIfPresent(String.self, forKey: .oneofCase)
            let inner = try? container.decodeIfPresent(Double.self, forKey: .value)
            self.remainingFraction = direct ?? (caseVal == "remainingFraction" ? inner : nil)
            self.value = inner
            self.oneofCase = caseVal
        }
    }
}

private struct FetchAvailableModelsPayload: Decodable {
    let models: [String: RemoteModel]?

    struct RemoteModel: Decodable {
        let displayName: String?
        let label: String?
        let quotaInfo: QuotaInfo?
    }

    struct QuotaInfo: Decodable {
        let remainingFraction: Double?
        let resetTime: String?
    }
}

private struct RetrieveUserQuotaPayload: Decodable {
    let buckets: [Bucket]?

    struct Bucket: Decodable {
        let modelId: String?
        let remainingFraction: Double?
        let resetTime: String?
    }
}
