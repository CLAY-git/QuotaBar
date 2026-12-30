import AppKit
import SwiftUI

/// 原生 AppKit 高通透毛玻璃背景封装（严格兼容 macOS 13+）
/// 自动协调 MenuBarExtra 宿主窗口背景，避免双层磨砂叠加发灰，呈现清澈通透的毛玻璃质感
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .fullScreenUI
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active
    var isEmphasized: Bool = false
    /// 背景毛玻璃不透明度（0.45 ~ 1.0，越低越清透）
    var glassOpacity: Double = MenuBarDisplaySettings.defaultGlassOpacity

    func makeNSView(context: Context) -> TransparentGlassEffectView {
        let view = TransparentGlassEffectView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: TransparentGlassEffectView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: TransparentGlassEffectView) {
        view.desiredMaterial = material
        view.desiredBlendingMode = blendingMode
        view.desiredState = state
        view.desiredEmphasized = isEmphasized
        view.desiredGlassOpacity = CGFloat(max(0.35, min(1.0, glassOpacity)))
        view.applyGlassAppearance()
    }
}

final class TransparentGlassEffectView: NSVisualEffectView {
    var desiredMaterial: NSVisualEffectView.Material = .fullScreenUI
    var desiredBlendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var desiredState: NSVisualEffectView.State = .active
    var desiredEmphasized: Bool = false
    var desiredGlassOpacity: CGFloat = 0.72

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyGlassAppearance()
        // 延迟一帧再次同步，确保 MenuBarExtra 窗口完成首次布局后样式不被系统覆盖
        DispatchQueue.main.async { [weak self] in
            self?.applyGlassAppearance()
        }
    }

    override func layout() {
        super.layout()
        applyGlassAppearance()
    }

    func applyGlassAppearance() {
        syncEffectView(self, material: desiredMaterial, blendingMode: desiredBlendingMode, state: desiredState, isEmphasized: desiredEmphasized)

        guard let window else {
            if abs(alphaValue - desiredGlassOpacity) > 0.001 {
                alphaValue = desiredGlassOpacity
            }
            return
        }

        if window.isOpaque {
            window.isOpaque = false
        }
        if window.backgroundColor != .clear {
            window.backgroundColor = .clear
        }
        if let contentView = window.contentView {
            if !contentView.wantsLayer {
                contentView.wantsLayer = true
            }
            contentView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        // 查找系统 MenuBarExtra / Popover 宿主外壳自带的 NSVisualEffectView，避免双重磨砂叠加变厚变暗
        var hostEffectViews: [NSVisualEffectView] = []
        if let rootFrame = window.contentView?.superview {
            collectHostVisualEffectViews(in: rootFrame, into: &hostEffectViews)
        } else if let contentView = window.contentView {
            collectHostVisualEffectViews(in: contentView, into: &hostEffectViews)
        }

        if hostEffectViews.isEmpty {
            // 无系统外层毛玻璃时，直接由当前视图提供单层通透毛玻璃
            if abs(alphaValue - desiredGlassOpacity) > 0.001 {
                alphaValue = desiredGlassOpacity
            }
        } else {
            // 统一将外层系统毛玻璃调整为高通透材质与指定透明度，内层透明避免叠加
            for hostView in hostEffectViews {
                syncEffectView(
                    hostView,
                    material: desiredMaterial,
                    blendingMode: desiredBlendingMode,
                    state: desiredState,
                    isEmphasized: desiredEmphasized
                )
                if abs(hostView.alphaValue - desiredGlassOpacity) > 0.001 {
                    hostView.alphaValue = desiredGlassOpacity
                }
            }
            if alphaValue > 0.001 {
                alphaValue = 0.0
            }
        }
    }

    private func syncEffectView(
        _ view: NSVisualEffectView,
        material: NSVisualEffectView.Material,
        blendingMode: NSVisualEffectView.BlendingMode,
        state: NSVisualEffectView.State,
        isEmphasized: Bool
    ) {
        if view.material != material { view.material = material }
        if view.blendingMode != blendingMode { view.blendingMode = blendingMode }
        if view.state != state { view.state = state }
        if view.isEmphasized != isEmphasized { view.isEmphasized = isEmphasized }
    }

    private func collectHostVisualEffectViews(in root: NSView, into result: inout [NSVisualEffectView]) {
        if let effectView = root as? NSVisualEffectView, effectView !== self {
            result.append(effectView)
        }
        // 只向下查到内容承载层，避免误触弹窗内部子控件
        if root === self { return }
        for subview in root.subviews {
            if subview === self { continue }
            if let effectView = subview as? NSVisualEffectView {
                result.append(effectView)
            } else if subview.isDescendant(of: root), isAncestorOfSelf(subview) {
                collectHostVisualEffectViews(in: subview, into: &result)
            }
        }
    }

    private func isAncestorOfSelf(_ view: NSView) -> Bool {
        var cursor: NSView? = superview
        while let current = cursor {
            if current === view { return true }
            cursor = current.superview
        }
        return false
    }
}
