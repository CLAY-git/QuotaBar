import SwiftUI

@main
struct QuotaBarApp: App {
    @StateObject private var quotaManager = QuotaManager()

    var body: some Scene {
        MenuBarExtra {
            ContentView(quotaManager: quotaManager)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarLabel: some View {
        let metric = quotaManager.menuBarDisplayMetric
        let settings = quotaManager.menuBarSettings

        return HStack(spacing: 4) {
            Image(systemName: symbolName(for: metric.remainingPercent))
            if let text = menuBarText(metric: metric, settings: settings) {
                Text(text)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
        }
    }

    private func menuBarText(metric: MenuBarDisplayMetric, settings: MenuBarDisplaySettings) -> String? {
        var parts: [String] = []

        if let prefix = settings.targetPlatform.shortPrefix {
            parts.append(prefix)
        }

        if let percent = metric.remainingPercent {
            parts.append(QuotaFormatter.formatPercent(percent))
        } else if settings.targetPlatform != .auto {
            parts.append("--")
        }

        if settings.showCountdown,
           let countdown = QuotaFormatter.formatMenuBarCountdown(
               to: metric.window?.resetsAt,
               preciseSeconds: settings.preciseSeconds,
               now: quotaManager.currentTime
           )
        {
            parts.append(countdown)
        }

        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func symbolName(for remainingPercent: Double?) -> String {
        guard let remainingPercent else {
            return "gauge"
        }
        if remainingPercent < 20 {
            return "gauge.low"
        }
        if remainingPercent <= 65 {
            return "gauge.medium"
        }
        return "gauge.high"
    }
}
