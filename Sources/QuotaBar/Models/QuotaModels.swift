import Foundation

/// 监控的 AI 平台标识
enum QuotaPlatform: String, CaseIterable, Identifiable, Sendable {
    case codex
    case claude
    case antigravity
    case grok

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .grok: "Grok / Cursor"
        }
    }

    var iconSymbolName: String {
        switch self {
        case .codex: "terminal"
        case .claude: "asterisk"
        case .antigravity: "sparkles"
        case .grok: "bolt.horizontal.circle"
        }
    }

    var credentialPlaceholder: String {
        switch self {
        case .codex: "Bearer Token 或 auth.json 内容"
        case .claude: "OAuth Token / sessionKey / Cookie"
        case .antigravity: "Google OAuth Access Token 或凭证 JSON"
        case .grok: "Grok Token/Cookie 或 Cursor Cookie"
        }
    }

    var credentialHint: String {
        switch self {
        case .codex: "自动读取 ~/.codex/auth.json"
        case .claude: "自动读取 Claude Code / Claude Desktop"
        case .antigravity: "自动读取本机 Antigravity Keychain / 本地状态"
        case .grok: "自动读取 ~/.grok 或本机 Cursor 登录态"
        }
    }

    var userDefaultsKey: String {
        "quotabar.manualCredential.\(rawValue)"
    }
}

/// 单个配额窗口（5小时滚动窗口 / 周窗口）
struct QuotaWindowInfo: Equatable, Sendable {
    let remainingPercent: Double
    let resetsAt: Date?
    let resetDescription: String?

    var clampedRemainingPercent: Double {
        max(0, min(100, remainingPercent))
    }

    var isWarning: Bool {
        clampedRemainingPercent < 20.0
    }

    var isCritical: Bool {
        clampedRemainingPercent < 10.0
    }
}

/// 单个平台的完整配额状态快照
struct PlatformQuotaSnapshot: Equatable, Sendable {
    let platform: QuotaPlatform
    let sessionWindow: QuotaWindowInfo?
    let weeklyWindow: QuotaWindowInfo?
    let planName: String?
    let accountEmail: String?
    let detailNote: String?
    let updatedAt: Date
    let errorMessage: String?

    init(
        platform: QuotaPlatform,
        sessionWindow: QuotaWindowInfo? = nil,
        weeklyWindow: QuotaWindowInfo? = nil,
        planName: String? = nil,
        accountEmail: String? = nil,
        detailNote: String? = nil,
        updatedAt: Date = Date(),
        errorMessage: String? = nil
    ) {
        self.platform = platform
        self.sessionWindow = sessionWindow
        self.weeklyWindow = weeklyWindow
        self.planName = planName
        self.accountEmail = accountEmail
        self.detailNote = detailNote
        self.updatedAt = updatedAt
        self.errorMessage = errorMessage
    }

    /// 卡片主展示百分比：优先显示 5h 窗口（若缺失则回退周窗口）
    var displayRemainingPercent: Double? {
        if let session = sessionWindow {
            return session.clampedRemainingPercent
        }
        if let weekly = weeklyWindow {
            return weekly.clampedRemainingPercent
        }
        return nil
    }

    /// 当前平台最低的可用剩余百分比（用于菜单栏预警和全局最低值计算）
    var lowestRemainingPercent: Double? {
        let values = [sessionWindow?.clampedRemainingPercent, weeklyWindow?.clampedRemainingPercent].compactMap { $0 }
        return values.min()
    }

    var hasData: Bool {
        sessionWindow != nil || weeklyWindow != nil
    }

    func window(for target: MenuBarTargetWindow) -> QuotaWindowInfo? {
        switch target {
        case .lowest:
            let candidates = [sessionWindow, weeklyWindow].compactMap { $0 }
            return candidates.min { $0.clampedRemainingPercent < $1.clampedRemainingPercent }
        case .session:
            return sessionWindow
        case .weekly:
            return weeklyWindow
        }
    }
}

/// 菜单栏展示目标平台
enum MenuBarTargetPlatform: String, CaseIterable, Identifiable, Sendable {
    case auto
    case codex
    case claude
    case antigravity
    case grok

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "最低"
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .grok: "Grok"
        }
    }

    var compactLabel: String {
        switch self {
        case .auto: "最低"
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Anti"
        case .grok: "Grok"
        }
    }

    var shortPrefix: String? {
        switch self {
        case .auto: nil
        case .codex: "C"
        case .claude: "CL"
        case .antigravity: "A"
        case .grok: "G"
        }
    }

    var quotaPlatform: QuotaPlatform? {
        switch self {
        case .auto: nil
        case .codex: .codex
        case .claude: .claude
        case .antigravity: .antigravity
        case .grok: .grok
        }
    }
}

/// 菜单栏展示目标窗口
enum MenuBarTargetWindow: String, CaseIterable, Identifiable, Sendable {
    case lowest
    case session
    case weekly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lowest: "最低"
        case .session: "5h"
        case .weekly: "周"
        }
    }
}

/// 菜单栏显示与界面偏好（持久化至 UserDefaults）
struct MenuBarDisplaySettings: Equatable, Sendable {
    var targetPlatform: MenuBarTargetPlatform
    var targetWindow: MenuBarTargetWindow
    var showCountdown: Bool
    var preciseSeconds: Bool
    /// 毛玻璃背景不透明度（0.45 ~ 1.0，默认 0.72 偏通透清亮毛玻璃）
    var glassOpacity: Double

    private static let platformKey = "quotabar.menubar.targetPlatform"
    private static let windowKey = "quotabar.menubar.targetWindow"
    private static let showCountdownKey = "quotabar.menubar.showCountdown"
    private static let preciseSecondsKey = "quotabar.menubar.preciseSeconds"
    private static let glassOpacityKey = "quotabar.ui.glassOpacity"

    static let defaultGlassOpacity: Double = 0.72
    static let minGlassOpacity: Double = 0.45
    static let maxGlassOpacity: Double = 1.0

    static func load(defaults: UserDefaults = .standard) -> MenuBarDisplaySettings {
        let platform = defaults.string(forKey: platformKey).flatMap(MenuBarTargetPlatform.init(rawValue:)) ?? .auto
        let window = defaults.string(forKey: windowKey).flatMap(MenuBarTargetWindow.init(rawValue:)) ?? .lowest
        let showCountdown = defaults.bool(forKey: showCountdownKey)
        let preciseSeconds = defaults.bool(forKey: preciseSecondsKey)
        let savedOpacity = defaults.object(forKey: glassOpacityKey) as? Double ?? defaultGlassOpacity
        let glassOpacity = max(minGlassOpacity, min(maxGlassOpacity, savedOpacity))
        return MenuBarDisplaySettings(
            targetPlatform: platform,
            targetWindow: window,
            showCountdown: showCountdown,
            preciseSeconds: preciseSeconds,
            glassOpacity: glassOpacity
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(targetPlatform.rawValue, forKey: Self.platformKey)
        defaults.set(targetWindow.rawValue, forKey: Self.windowKey)
        defaults.set(showCountdown, forKey: Self.showCountdownKey)
        defaults.set(preciseSeconds, forKey: Self.preciseSecondsKey)
        defaults.set(max(Self.minGlassOpacity, min(Self.maxGlassOpacity, glassOpacity)), forKey: Self.glassOpacityKey)
    }
}

/// 菜单栏最终呈现的配额与倒计时快照
struct MenuBarDisplayMetric: Equatable, Sendable {
    let platform: QuotaPlatform?
    let window: QuotaWindowInfo?
    let remainingPercent: Double?
}

/// 手动凭证持久化存储（UserDefaults）
enum CredentialSettingsStore {
    static func load(for platform: QuotaPlatform, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: platform.userDefaultsKey) ?? ""
    }

    static func save(_ value: String, for platform: QuotaPlatform, defaults: UserDefaults = .standard) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: platform.userDefaultsKey)
        } else {
            defaults.set(trimmed, forKey: platform.userDefaultsKey)
        }
    }
}

/// 日期解析与倒计时格式化工具
enum QuotaFormatter {
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoFormatterStandard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let updateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func parseDate(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let date = isoFormatterWithFractional.date(from: trimmed) {
            return date
        }
        if let date = isoFormatterStandard.date(from: trimmed) {
            return date
        }
        if let seconds = Double(trimmed) {
            return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000.0 : seconds)
        }
        return nil
    }

    /// 5 小时滚动窗口倒计时：默认精确到分钟（如 `2h 15m 后重置`），开启秒级精度时精确到秒
    static func formatSessionCountdown(
        to resetsAt: Date?,
        fallback: String? = nil,
        preciseSeconds: Bool = false,
        now: Date = Date()
    ) -> String {
        guard let resetsAt else {
            return fallback ?? "未知重置时间"
        }
        if preciseSeconds {
            return formatPreciseCountdown(to: resetsAt, now: now, suffix: " 后重置")
        }
        let interval = resetsAt.timeIntervalSince(now)
        if interval <= 60 {
            return "即将重置"
        }
        let totalMinutes = Int(ceil(interval / 60.0))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m 后重置"
        }
        return "\(minutes)m 后重置"
    }

    /// 周窗口倒计时：默认精确到小时（如 `3d 4h 后重置`），开启秒级精度时精确到秒
    static func formatWeeklyCountdown(
        to resetsAt: Date?,
        fallback: String? = nil,
        preciseSeconds: Bool = false,
        now: Date = Date()
    ) -> String {
        guard let resetsAt else {
            return fallback ?? "未知重置时间"
        }
        if preciseSeconds {
            return formatPreciseCountdown(to: resetsAt, now: now, suffix: " 后重置")
        }
        let interval = resetsAt.timeIntervalSince(now)
        if interval <= 0 {
            return "即将重置"
        }
        let totalHours = Int(ceil(interval / 3600.0))
        if totalHours < 1 {
            return "<1h 后重置"
        }
        let days = totalHours / 24
        let hours = totalHours % 24
        if days > 0 {
            return "\(days)d \(hours)h 后重置"
        }
        return "\(hours)h 后重置"
    }

    /// 菜单栏紧凑倒计时文案（如 `04:12:09`、`3d 04:12:09` 或 `4h12m`）
    static func formatMenuBarCountdown(
        to resetsAt: Date?,
        preciseSeconds: Bool,
        now: Date = Date()
    ) -> String? {
        guard let resetsAt else { return nil }
        let interval = resetsAt.timeIntervalSince(now)
        if interval <= 0 {
            return preciseSeconds ? "00:00" : "即将"
        }

        if preciseSeconds {
            let totalSeconds = Int(interval)
            let days = totalSeconds / 86_400
            let hours = (totalSeconds % 86_400) / 3600
            let minutes = (totalSeconds % 3600) / 60
            let seconds = totalSeconds % 60
            if days > 0 {
                return String(format: "%dd %02d:%02d:%02d", days, hours, minutes, seconds)
            }
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, seconds)
            }
            return String(format: "%02d:%02d", minutes, seconds)
        }

        let totalMinutes = Int(ceil(interval / 60.0))
        if totalMinutes >= 24 * 60 {
            let totalHours = Int(ceil(interval / 3600.0))
            let days = totalHours / 24
            let hours = totalHours % 24
            return "\(days)d\(hours)h"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h\(minutes)m"
        }
        return "\(minutes)m"
    }

    private static func formatPreciseCountdown(to resetsAt: Date, now: Date, suffix: String) -> String {
        let interval = resetsAt.timeIntervalSince(now)
        if interval <= 0 {
            return "即将重置"
        }
        let totalSeconds = Int(interval)
        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        if days > 0 {
            return String(format: "%dd %02dh %02dm %02ds%@", days, hours, minutes, seconds, suffix)
        }
        if hours > 0 {
            return String(format: "%dh %02dm %02ds%@", hours, minutes, seconds, suffix)
        }
        if minutes > 0 {
            return String(format: "%dm %02ds%@", minutes, seconds, suffix)
        }
        return "\(seconds)s\(suffix)"
    }

    static func formatUpdatedTime(_ date: Date?) -> String {
        guard let date else { return "尚未更新" }
        return updateTimeFormatter.string(from: date)
    }

    static func formatPercent(_ value: Double) -> String {
        let clamped = max(0, min(100, value))
        if clamped >= 99.95 {
            return "100%"
        }
        if clamped <= 0.05 {
            return "0%"
        }
        if abs(clamped - clamped.rounded()) < 0.05 {
            return "\(Int(clamped.rounded()))%"
        }
        return String(format: "%.1f%%", clamped)
    }
}
