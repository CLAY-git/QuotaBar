import Foundation

/// 各平台统一的错误类型，确保错误文案友好且平台间完全隔离
enum QuotaProviderError: LocalizedError, Sendable {
    case missingCredential(String)
    case unauthorized(String)
    case networkFailure(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case let .missingCredential(message): message
        case let .unauthorized(message): message
        case let .networkFailure(message): message
        case let .invalidResponse(message): message
        }
    }
}

/// 统一的配额抓取协议
protocol QuotaProvider: Sendable {
    var platform: QuotaPlatform { get }
    func fetchQuota(manualCredential: String?) async throws -> PlatformQuotaSnapshot
}

/// 共享的原生网络与解析辅助工具（10 秒超时，无重型第三方依赖）
enum ProviderHTTPHelper {
    static let defaultTimeout: TimeInterval = 10.0

    static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = defaultTimeout
        config.timeoutIntervalForResource = defaultTimeout
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    static func performRequest(
        _ request: URLRequest,
        session: URLSession = sharedSession
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var mutableRequest = request
        mutableRequest.timeoutInterval = defaultTimeout
        mutableRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let finalRequest = mutableRequest

        let box = RequestContinuationBox()

        let (data, urlResponse): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.setContinuation(continuation)

                let task = session.dataTask(with: finalRequest) { data, response, error in
                    if let error {
                        if let urlError = error as? URLError {
                            if urlError.code == .timedOut {
                                box.finish(with: .failure(QuotaProviderError.networkFailure("请求超时（10s），请检查网络连接")))
                                return
                            }
                            if urlError.code == .cancelled {
                                box.finish(with: .failure(CancellationError()))
                                return
                            }
                            box.finish(with: .failure(QuotaProviderError.networkFailure("网络请求失败：\(urlError.localizedDescription)")))
                            return
                        }
                        box.finish(with: .failure(QuotaProviderError.networkFailure("网络请求失败：\(error.localizedDescription)")))
                        return
                    }
                    guard let data, let response else {
                        box.finish(with: .failure(QuotaProviderError.invalidResponse("服务器返回空响应")))
                        return
                    }
                    box.finish(with: .success((data, response)))
                }
                box.setTask(task)

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + defaultTimeout) {
                    box.timeout(message: "请求超时（10s），请检查网络连接")
                }

                task.resume()
            }
        } onCancel: {
            box.cancel()
        }

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw QuotaProviderError.invalidResponse("服务器返回无效响应")
        }
        return (data, httpResponse)
    }

    private final class RequestContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var task: URLSessionDataTask?
        private var finished = false
        private var cancelled = false

        func setContinuation(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            self.continuation = continuation
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled {
                finish(with: .failure(CancellationError()))
            }
        }

        func setTask(_ task: URLSessionDataTask) {
            lock.lock()
            self.task = task
            let shouldCancel = cancelled || finished
            lock.unlock()
            if shouldCancel {
                task.cancel()
            }
        }

        func timeout(message: String) {
            finish(with: .failure(QuotaProviderError.networkFailure(message)))
        }

        func cancel() {
            finish(with: .failure(CancellationError()))
        }

        func finish(with result: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            cancelled = true
            let cont = continuation
            continuation = nil
            let currentTask = task
            task = nil
            lock.unlock()

            currentTask?.cancel()
            cont?.resume(with: result)
        }
    }

    static func decodeJWTClaims(_ jwt: String?) -> [String: Any]? {
        guard let jwt else { return nil }
        let parts = jwt.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func extractBearerToken(from raw: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(raw) else { return nil }
        if trimmed.lowercased().hasPrefix("bearer ") {
            return trimmedNonEmpty(String(trimmed.dropFirst(7)))
        }
        return trimmed
    }
}
