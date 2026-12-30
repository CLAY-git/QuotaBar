import AppKit
import SwiftUI

/// 菜单栏主高通透毛玻璃浮窗容器（严格兼容 macOS 13）
struct ContentView: View {
    @ObservedObject var quotaManager: QuotaManager

    @State private var isSettingsExpanded = false
    @State private var draftCredentials: [QuotaPlatform: String] = [:]
    @State private var savedHintPlatform: QuotaPlatform?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topStatusBar

            VStack(spacing: 8) {
                ForEach(QuotaPlatform.allCases) { platform in
                    ProviderCardView(
                        snapshot: quotaManager.snapshot(for: platform),
                        isLoading: quotaManager.loadingPlatforms.contains(platform),
                        currentTime: quotaManager.currentTime,
                        preciseSeconds: quotaManager.menuBarSettings.preciseSeconds,
                        onRefresh: {
                            quotaManager.refreshPlatform(platform)
                        }
                    )
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.16))

            credentialDrawerSection
        }
        .padding(12)
        .frame(width: 332)
        .background(
            ZStack {
                VisualEffectView(
                    material: .fullScreenUI,
                    blendingMode: .behindWindow,
                    state: .active,
                    glassOpacity: quotaManager.menuBarSettings.glassOpacity
                )
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.10),
                        Color.white.opacity(0.02)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        )
        .onAppear {
            syncDrafts()
            quotaManager.handlePopoverOpened()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? NSWindow,
               window.className.contains("MenuBarExtra") || window.level == .popUpMenu || window.level == .statusBar {
                quotaManager.handlePopoverOpened()
            }
        }
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("QuotaBar")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)

                HStack(spacing: 4) {
                    if quotaManager.isRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在刷新...")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    } else {
                        Text("更新于 \(QuotaFormatter.formatUpdatedTime(quotaManager.lastUpdatedAt))")
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer()

            Button {
                quotaManager.refreshAll(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(quotaManager.isRefreshing ? .secondary : .primary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.white.opacity(0.20), lineWidth: 0.7)
                    )
            }
            .buttonStyle(.plain)
            .disabled(quotaManager.isRefreshing)
            .help("立即刷新全部平台")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.white.opacity(0.20), lineWidth: 0.7)
                    )
            }
            .buttonStyle(.plain)
            .help("退出 QuotaBar")
        }
    }

    // MARK: - Collapsible Credential Drawer

    private var credentialDrawerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isSettingsExpanded.toggle()
                    if isSettingsExpanded {
                        syncDrafts()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text("凭证 / 设置")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: isSettingsExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isSettingsExpanded {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        menuBarSettingsSection

                        Divider()
                            .overlay(Color.white.opacity(0.14))

                        ForEach(QuotaPlatform.allCases) { platform in
                            credentialInputRow(for: platform)
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(maxHeight: 280)
            }
        }
    }

    private var menuBarSettingsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("显示与外观")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("平台")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .frame(width: 26, alignment: .leading)

                    glassSegmentedBar(
                        items: MenuBarTargetPlatform.allCases,
                        selected: quotaManager.menuBarSettings.targetPlatform,
                        label: { $0.compactLabel },
                        onSelect: { quotaManager.menuBarSettings.targetPlatform = $0 }
                    )
                }

                HStack(spacing: 6) {
                    Text("窗口")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .frame(width: 26, alignment: .leading)

                    glassSegmentedBar(
                        items: MenuBarTargetWindow.allCases,
                        selected: quotaManager.menuBarSettings.targetWindow,
                        label: { $0.displayName },
                        onSelect: { quotaManager.menuBarSettings.targetWindow = $0 }
                    )
                }

                HStack(spacing: 6) {
                    Text("玻璃")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .frame(width: 26, alignment: .leading)

                    Slider(
                        value: $quotaManager.menuBarSettings.glassOpacity,
                        in: MenuBarDisplaySettings.minGlassOpacity...MenuBarDisplaySettings.maxGlassOpacity,
                        step: 0.03
                    )
                    .controlSize(.mini)

                    Text("\(Int((quotaManager.menuBarSettings.glassOpacity * 100).rounded()))%")
                        .font(.system(size: 10, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .frame(width: 30, alignment: .trailing)
                }
            }

            HStack(spacing: 12) {
                Toggle(isOn: $quotaManager.menuBarSettings.showCountdown) {
                    Text("菜单栏显示倒计时")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Spacer()

                Toggle(isOn: $quotaManager.menuBarSettings.preciseSeconds) {
                    Text("精确到秒")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
        )
    }

    private func glassSegmentedBar<T: Identifiable & Equatable>(
        items: [T],
        selected: T,
        label: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = (item == selected)
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        onSelect(item)
                    }
                } label: {
                    Text(label(item))
                        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(isSelected ? Color.white.opacity(0.22) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .stroke(isSelected ? Color.white.opacity(0.28) : Color.clear, lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.08))
        )
    }

    private func credentialInputRow(for platform: QuotaPlatform) -> some View {
        let binding = Binding<String>(
            get: { draftCredentials[platform] ?? "" },
            set: { draftCredentials[platform] = $0 }
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(platform.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.primary)

                Spacer()

                if savedHintPlatform == platform {
                    Text("已保存")
                        .font(.system(size: 10))
                        .foregroundColor(.green)
                } else {
                    Text(platform.credentialHint)
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 5) {
                TextField(platform.credentialPlaceholder, text: binding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))

                Button("保存") {
                    let value = draftCredentials[platform] ?? ""
                    quotaManager.saveCredential(value, for: platform)
                    showSavedHint(for: platform)
                }
                .controlSize(.small)

                if !(draftCredentials[platform] ?? "").isEmpty {
                    Button("清除") {
                        draftCredentials[platform] = ""
                        quotaManager.clearCredential(for: platform)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func syncDrafts() {
        for platform in QuotaPlatform.allCases {
            draftCredentials[platform] = quotaManager.manualCredentials[platform] ?? ""
        }
    }

    private func showSavedHint(for platform: QuotaPlatform) {
        savedHintPlatform = platform
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if savedHintPlatform == platform {
                savedHintPlatform = nil
            }
        }
    }
}
