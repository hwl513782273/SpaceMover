//  DebugSelfie.swift — 开发期自绘截图钩子（env 门控，正常使用不生效）
//  用途：无屏幕录制权限时，让应用自己把窗口内容渲染成 PNG，便于核对界面。
//  用法：SM_SELFIE=/tmp/shots SM_SELFIE_NAME=2_sessions SM_TAB=sessions ./SpaceMover.app/Contents/MacOS/SpaceMover
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit

enum DebugSelfie {
    private static var started = false

    static var initialTab: String? {
        ProcessInfo.processInfo.environment["SM_TAB"]
    }

    /// 开发期可用 SM_SHEET=switch 自动打开「切换账号」弹窗（便于自绘核对）
    static var initialSheet: String? {
        ProcessInfo.processInfo.environment["SM_SHEET"]
    }

    /// 开发期可用 SM_BANNER=文字 在启动时显示一条提示条（便于自绘核对）
    static var initialBanner: String? {
        ProcessInfo.processInfo.environment["SM_BANNER"]
    }

    /// 开发期可用 SM_CREDITS=1 在启动时自动查一次积分（只读：不签到、不派发旅行）
    static var autoRefreshCredits: Bool {
        ProcessInfo.processInfo.environment["SM_CREDITS"] == "1"
    }

    /// 开发期可用 SM_RESCAN=1 让「用量」页启动即强制重扫（验证逐文件增量复用是否生效）
    static var forceRescan: Bool {
        ProcessInfo.processInfo.environment["SM_RESCAN"] == "1"
    }

    /// 开发期可用 SM_WINDOW=1100x1450 把主窗口临时调高，一次拍全滚动内容
    /// （注意：窗口高度会被屏幕上限截断，所以拍「页面最下方」还要配合 SM_SCROLL_BOTTOM）
    static var forcedWindowSize: NSSize? {
        guard let raw = ProcessInfo.processInfo.environment["SM_WINDOW"] else { return nil }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2,
              let w = Double(parts[0]), let h = Double(parts[1]),
              w > 300, h > 300
        else { return nil }
        return NSSize(width: w, height: h)
    }

    /// 开发期可用 SM_SCROLL_BOTTOM=1 把窗口内所有滚动视图滚到底（拍页面底部区块时用）
    static var shouldScrollToBottom: Bool {
        ProcessInfo.processInfo.environment["SM_SCROLL_BOTTOM"] == "1"
    }

    static func boot() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["SM_SELFIE"], !dir.isEmpty, !started else { return }
        started = true
        let name = env["SM_SELFIE_NAME"] ?? "shot"
        let delay = Double(env["SM_SELFIE_DELAY"] ?? "3.0") ?? 3.0

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard
                    let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 300 })
                        ?? NSApp.keyWindow ?? NSApp.mainWindow,
                    let view = window.contentView
                else {
                    FileHandle.standardError.write(Data("SM_SELFIE: 找不到窗口\n".utf8))
                    return
                }
                prepareThenCapture(view: view, dir: dir, name: name, env: env)
            }
        }
    }

    private static func prepareThenCapture(view: NSView, dir: String, name: String, env: [String: String]) {
        if let size = forcedWindowSize, let window = view.window {
            // 保持顶边不动往下撑高
            var frame = window.frame
            frame.origin.y += frame.size.height - size.height
            frame.size = size
            window.setFrame(frame, display: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            // 滚两次：LazyVStack 会在滚动后继续 materialize，把内容撑高，所以需要再滚一次才真正到底
            scrollThenCapture(view: view, dir: dir, name: name, env: env, passes: shouldScrollToBottom ? 2 : 0)
        }
    }

    private static func scrollThenCapture(
        view: NSView, dir: String, name: String, env: [String: String], passes: Int
    ) {
        if passes > 0 { scrollAllToBottom(view) }
        let wait: Double = passes > 0 ? 0.6 : 0.1
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            if passes > 0 {
                scrollThenCapture(view: view, dir: dir, name: name, env: env, passes: passes - 1)
            } else {
                capture(view: view, dir: dir, name: name, env: env)
            }
        }
    }

    private static func scrollAllToBottom(_ view: NSView) {
        if let scroll = view as? NSScrollView, let doc = scroll.documentView {
            let maxY = max(0, doc.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        for sub in view.subviews { scrollAllToBottom(sub) }
    }

    private static func capture(view: NSView, dir: String, name: String, env: [String: String]) {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: dir), withIntermediateDirectories: true
        )
        try? png.write(to: url)
        FileHandle.standardError.write(Data("SM_SELFIE: 已写出 \(url.path) (\(Int(bounds.width))x\(Int(bounds.height)))\n".utf8))
        if env["SM_SELFIE_EXIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
        }
    }
}
