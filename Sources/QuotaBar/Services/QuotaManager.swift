import Combine
import Foundation

@MainActor
final class QuotaManager: ObservableObject {
    @Published private(set) var snapshots: [QuotaPlatform: PlatformQuotaSnapshot] = [:]
    @Published private(set) var loadingPlatforms: Set<QuotaPlatform> = []
    @Published private(set) var lastUpdatedAt: Date?
    @Published private(set) var currentTime: Date = Date()
    @Published var manualCredentials: [QuotaPlatform: String] = [:]
    @Published var menuBarSettings: MenuBarDisplaySettings {
        didSet {
            guard menuBarSettings != oldValue else { return }
            menuBarSettings.save()
            restartClockTimerIfNeeded(previousSettings: oldValue)
            currentTime = Date()
        }
    }

    var isRefreshing: Bool {
        !loadingPlatforms.isEmpty
    }

    /// 所有平台中最低的剩余百分比，用于菜单栏汇总显示与状态着色
    var lowestRemainingPercent: Double? {
        QuotaPlatform.allCases
            .compactMap { snapshots[$0]?.lowestRemainingPercent }
            .min()
    }

    /// 根据用户设置解析菜单栏当前应展示的平台、窗口与百分比
    var menuBarDisplayMetric: MenuBarDisplayMetric {
        let targetWindow = menuBarSettings.targetWindow
        if let specificPlatform = menuBarSettings.targetPlatform.quotaPlatform {
            let window = snapshots[specificPlatform]?.window(for: targetWindow)
            return MenuBarDisplayMetric(
                platform: specificPlatform,
                window: window,
                remainingPercent: window?.clampedRemainingPercent
            )
        }

        let candidates: [(QuotaPlatform, QuotaWindowInfo)] = QuotaPlatform.allCases.compactMap { platform in
            guard let window = snapshots[platform]?.window(for: targetWindow) else { return nil }
            return (platform, window)
        }
        guard let lowest = candidates.min(by: { $0.1.clampedRemainingPercent < $1.1.clampedRemainingPercent }) else {
            return MenuBarDisplayMetric(platform: nil, window: nil, remainingPercent: nil)
        }
        return MenuBarDisplayMetric(
            platform: lowest.0,
            window: lowest.1,
            remainingPercent: lowest.1.clampedRemainingPercent
        )
    }

    private let providers: [QuotaPlatform: any QuotaProvider]
    private var refreshTimerCancellable: AnyCancellable?
    private var clockTimerCancellable: AnyCancellable?
    private var activeRefreshTask: Task<Void, Never>?
    private var lastPopoverRefreshTrigger: Date?

    private static let autoRefreshInterval: TimeInterval = 180 // 每 3 分钟自动静默刷新一次
    private static let popoverDebounceInterval: TimeInterval = 5

    init() {
        self.providers = [
            .codex: CodexProvider(),
            .claude: ClaudeProvider(),
            .antigravity: AntigravityProvider(),
            .grok: GrokProvider()
        ]
        self.menuBarSettings = MenuBarDisplaySettings.load()
        for platform in QuotaPlatform.allCases {
            manualCredentials[platform] = CredentialSettingsStore.load(for: platform)
        }
        startTimers()
        refreshAll(force: true)
    }

    deinit {
        refreshTimerCancellable?.cancel()
        clockTimerCancellable?.cancel()
        activeRefreshTask?.cancel()
    }

    func snapshot(for platform: QuotaPlatform) -> PlatformQuotaSnapshot {
        snapshots[platform] ?? PlatformQuotaSnapshot(platform: platform, updatedAt: Date())
    }

    func saveCredential(_ value: String, for platform: QuotaPlatform) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        manualCredentials[platform] = trimmed
        CredentialSettingsStore.save(trimmed, for: platform)
        refreshPlatform(platform)
    }

    func clearCredential(for platform: QuotaPlatform) {
        manualCredentials[platform] = ""
        CredentialSettingsStore.save("", for: platform)
        refreshPlatform(platform)
    }

    /// 弹窗展开时触发一次即时刷新（带短防抖）
    func handlePopoverOpened() {
        currentTime = Date()
        if let lastTrigger = lastPopoverRefreshTrigger,
           Date().timeIntervalSince(lastTrigger) < Self.popoverDebounceInterval {
            return
        }
        lastPopoverRefreshTrigger = Date()
        refreshAll(force: false)
    }

    func refreshAll(force: Bool = true) {
        if !force, isRefreshing {
            return
        }
        activeRefreshTask?.cancel()
        lastPopoverRefreshTrigger = Date()

        let credentialSnapshot = manualCredentials
        loadingPlatforms = Set(QuotaPlatform.allCases)

        activeRefreshTask = Task { [weak self] in
            guard let self else { return }
            let results = await fetchAllConcurrently(credentials: credentialSnapshot)
            guard !Task.isCancelled else { return }

            for (platform, snapshot) in results {
                self.snapshots[platform] = snapshot
                self.loadingPlatforms.remove(platform)
            }
            let now = Date()
            self.lastUpdatedAt = now
            self.currentTime = now
        }
    }

    func refreshPlatform(_ platform: QuotaPlatform) {
        guard let provider = providers[platform] else { return }
        let manual = manualCredentials[platform]
        loadingPlatforms.insert(platform)

        Task { [weak self] in
            guard let self else { return }
            let result = await Self.fetchIsolated(provider: provider, manualCredential: manual)
            self.snapshots[platform] = result
            self.loadingPlatforms.remove(platform)
            let now = Date()
            self.lastUpdatedAt = now
            self.currentTime = now
        }
    }

    // MARK: - Private

    private var needsOneSecondTicker: Bool {
        menuBarSettings.preciseSeconds
    }

    private func startTimers() {
        refreshTimerCancellable = Timer.publish(every: Self.autoRefreshInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.refreshAll(force: false)
            }

        configureClockTimer(oneSecond: needsOneSecondTicker)
    }

    private func restartClockTimerIfNeeded(previousSettings: MenuBarDisplaySettings) {
        let wasOneSecond = previousSettings.preciseSeconds
        let nowOneSecond = needsOneSecondTicker
        if wasOneSecond != nowOneSecond {
            configureClockTimer(oneSecond: nowOneSecond)
        }
    }

    private func configureClockTimer(oneSecond: Bool) {
        clockTimerCancellable?.cancel()
        let interval: TimeInterval = oneSecond ? 1.0 : 30.0
        clockTimerCancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in
                self?.currentTime = date
            }
    }

    private func fetchAllConcurrently(
        credentials: [QuotaPlatform: String]
    ) async -> [(QuotaPlatform, PlatformQuotaSnapshot)] {
        let providerList = QuotaPlatform.allCases.compactMap { platform -> (QuotaPlatform, any QuotaProvider)? in
            guard let provider = providers[platform] else { return nil }
            return (platform, provider)
        }

        return await withTaskGroup(of: (QuotaPlatform, PlatformQuotaSnapshot).self) { group in
            for (platform, provider) in providerList {
                let manual = credentials[platform]
                group.addTask {
                    let snapshot = await Self.fetchIsolated(provider: provider, manualCredential: manual)
                    return (platform, snapshot)
                }
            }

            var collected: [(QuotaPlatform, PlatformQuotaSnapshot)] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }
    }

    /// 单个平台完全隔离抓包，任何错误仅落入该平台的 errorMessage
    private static func fetchIsolated(
        provider: any QuotaProvider,
        manualCredential: String?
    ) async -> PlatformQuotaSnapshot {
        do {
            return try await provider.fetchQuota(manualCredential: manualCredential)
        } catch is CancellationError {
            return PlatformQuotaSnapshot(
                platform: provider.platform,
                updatedAt: Date(),
                errorMessage: "请求已取消"
            )
        } catch {
            return PlatformQuotaSnapshot(
                platform: provider.platform,
                updatedAt: Date(),
                errorMessage: error.localizedDescription
            )
        }
    }
}
