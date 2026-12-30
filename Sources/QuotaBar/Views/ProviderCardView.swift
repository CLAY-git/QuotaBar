import SwiftUI

/// 单平台毛玻璃圆角卡片组件
struct ProviderCardView: View {
    let snapshot: PlatformQuotaSnapshot
    let isLoading: Bool
    let currentTime: Date
    let preciseSeconds: Bool
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            if isLoading && !snapshot.hasData && snapshot.errorMessage == nil {
                loadingRow
            } else if let error = snapshot.errorMessage {
                errorRow(message: error)
            } else {
                metricsContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9.5)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.13),
                                Color.white.opacity(0.04)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.10)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
        )
    }

    // MARK: - Subviews

    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: snapshot.platform.iconSymbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(accentColor)
                .frame(width: 16, height: 16)

            Text(snapshot.platform.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)

            if let plan = snapshot.planName, !plan.isEmpty {
                Text(plan)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.10))
                    )
            }

            Spacer()

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else if let mainPercent = snapshot.lowestRemainingPercent {
                Text(QuotaFormatter.formatPercent(mainPercent))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(statusColor(for: mainPercent))
            } else if snapshot.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            }
        }
    }

    private var loadingRow: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text("正在探测凭证并查询额度...")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func errorRow(message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundColor(.orange)
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("重试 \(snapshot.platform.displayName)")
        }
        .padding(.vertical, 2)
    }

    private var metricsContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            windowRow(
                title: "5h 窗口",
                window: snapshot.sessionWindow,
                countdown: snapshot.sessionWindow.map {
                    QuotaFormatter.formatSessionCountdown(
                        to: $0.resetsAt,
                        fallback: $0.resetDescription,
                        preciseSeconds: preciseSeconds,
                        now: currentTime
                    )
                }
            )

            windowRow(
                title: "周窗口",
                window: snapshot.weeklyWindow,
                countdown: snapshot.weeklyWindow.map {
                    QuotaFormatter.formatWeeklyCountdown(
                        to: $0.resetsAt,
                        fallback: $0.resetDescription,
                        preciseSeconds: preciseSeconds,
                        now: currentTime
                    )
                }
            )

            if let detailNote = snapshot.detailNote, !detailNote.isEmpty {
                Text(detailNote)
                    .font(.system(size: 9.5))
                    .foregroundColor(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private func windowRow(title: String, window: QuotaWindowInfo?, countdown: String?) -> some View {
        if let window {
            let percent = window.clampedRemainingPercent
            let barColor = statusColor(for: percent)
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)

                    Text("·")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.6))

                    Text(countdown ?? "未知重置时间")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    Spacer()

                    Text(QuotaFormatter.formatPercent(percent))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(percent < 20 ? barColor : .primary)
                }

                QuotaProgressBar(percent: percent, color: barColor)
            }
        } else {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary.opacity(0.75))
                Spacer()
                Text("暂无该周期数据")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary.opacity(0.6))
            }
        }
    }

    // MARK: - Colors

    private var accentColor: Color {
        switch snapshot.platform {
        case .codex: Color(red: 0.29, green: 0.64, blue: 0.69)
        case .claude: Color(red: 0.85, green: 0.47, blue: 0.34)
        case .antigravity: Color(red: 0.38, green: 0.73, blue: 0.49)
        case .grok: Color(red: 0.65, green: 0.68, blue: 0.98)
        }
    }

    private func statusColor(for remainingPercent: Double) -> Color {
        if remainingPercent < 10 {
            return .red
        }
        if remainingPercent < 20 {
            return .orange
        }
        return accentColor
    }
}

/// 轻量级圆角剩余额度进度条
private struct QuotaProgressBar: View {
    let percent: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let fillWidth = width * CGFloat(max(0, min(1, percent / 100.0)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                Capsule()
                    .fill(color)
                    .frame(width: fillWidth)
                    .animation(.easeInOut(duration: 0.25), value: fillWidth)
            }
        }
        .frame(height: 5)
    }
}
