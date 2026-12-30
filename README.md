# QuotaBar

轻量级 macOS 13+ 菜单栏 AI 配额监控工具，采用原生 SwiftUI + AppKit 高通透毛玻璃浮窗设计，实时监控主流 AI 编程与对话平台的剩余额度及窗口重置倒计时。

## 功能特性

- **多平台并发监控（单平台错误隔离）**：
  - **Codex**：自动读取 `~/.codex/auth.json`，支持 OAuth Token 自动刷新与 5h / 周窗口监控
  - **Claude**：双通道支持（优先读取 `CLAUDE_CODE_OAUTH_TOKEN` / `~/.claude/.credentials.json` / Keychain OAuth，并回退读取本地 Claude Desktop Cookie），展示 5h / 周窗口、Sonnet/Opus 细分剩余及 Extra 额度
  - **Antigravity**：自动读取本机 Antigravity Keychain / 本地状态与 Cloud Code 配额接口
  - **Grok / Cursor**：自动读取 `~/.grok/auth.json` 或本机 Cursor 登录态与共享周额度池
- **高通透毛玻璃视觉**：
  - 基于原生 `NSVisualEffectView`（`.fullScreenUI` + `.behindWindow`），自动协调 `MenuBarExtra` 宿主窗口避免双层磨砂发灰
  - 支持在设置抽屉中实时拖动调节背景玻璃通透度（45% ~ 100%）
- **菜单栏自定义展示**：
  - 可选择展示全部平台最低额度，或固定展示单个平台（Codex / Claude / Antigravity / Grok）
  - 支持按最低 / 5h / 周窗口筛选、菜单栏倒计时显示及精确到秒模式
- **手动凭证降级配置**：
  - 浮窗底部可折叠「凭证 / 设置」抽屉，支持手动粘贴 Token / Cookie（持久化至本机 `UserDefaults`）
- **纯 Swift Package Manager 构建**：
  - 无第三方重型依赖，无需安装完整 Xcode IDE，仅需 Xcode Command Line Tools 即可一键编译并打包为 `.app`

## 环境要求

- macOS 13.0+（Ventura 及以上）
- Swift 5.9+（Xcode Command Line Tools）

## 构建与运行

```bash
chmod +x build.sh
./build.sh
```

脚本会自动完成 Release 编译、生成 `build/QuotaBar.app`、本地 Ad-hoc 签名并启动应用（纯菜单栏运行，不占用 Dock 图标）。
