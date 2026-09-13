//  WorkBuddyController.swift — 控制 WorkBuddy 应用：停止 / 启动 / 打开会话 / 终端续聊
//  机制参考开源项目 koi128bit/WorkBuddy-Switch（MIT）。
//  Copyright © 2026 banqiu. Released under the MIT License.

import AppKit
import Foundation

struct WorkBuddyController {
    static let bundleIdentifier = "com.workbuddy.workbuddy"
    private static let gracefulTimeout: TimeInterval = 5
    private static let forcedTimeout: TimeInterval = 3
    private static let pollInterval: UInt64 = 150_000_000

    var applicationURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier)
    }

    var cliURL: URL? {
        guard let applicationURL else { return nil }
        let path = applicationURL
            .appendingPathComponent("Contents/Resources/app.asar.unpacked/cli/bin/codebuddy")
        return FileManager.default.isExecutableFile(atPath: path.path) ? path : nil
    }

    var isInstalled: Bool { applicationURL != nil }

    @MainActor
    var isRunning: Bool { !Self.runningApplications().isEmpty }

    @MainActor
    static func runningApplications() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated }
    }

    // MARK: 停止（写库前必须）

    @MainActor
    func stop(timeoutGraceful: TimeInterval = gracefulTimeout) async throws {
        try ensureNoRunningCLI()
        let running = Self.runningApplications()
        guard !running.isEmpty else { return }

        running.forEach { _ = $0.terminate() }
        if await waitUntilStopped(deadline: Date().addingTimeInterval(timeoutGraceful)) {
            try ensureNoRunningCLI()
            return
        }
        Self.runningApplications().forEach { _ = $0.forceTerminate() }
        if await waitUntilStopped(deadline: Date().addingTimeInterval(Self.forcedTimeout)) {
            try ensureNoRunningCLI()
            return
        }
        throw SessionStoreError.commandFailed(
            "WorkBuddy 仍有 \(Self.runningApplications().count) 个实例未退出，无法安全修改本地数据。"
        )
    }

    /// 检查是否存在交互式 CLI 会话（有则拒绝写库）
    func ensureNoRunningCLI() throws {
        guard let cliURL else { return }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        let escaped = NSRegularExpression.escapedPattern(for: cliURL.path)
        process.arguments = ["-f", "(^|[[:space:]])\(escaped)([[:space:]]|$)"]
        process.standardOutput = output
        process.standardError = Pipe()
        do { try process.run() } catch {
            throw SessionStoreError.commandFailed("无法确认 WorkBuddy 终端进程状态。")
        }
        process.waitUntilExit()
        if process.terminationStatus == 1 { return }
        guard process.terminationStatus == 0 else {
            throw SessionStoreError.commandFailed("无法确认 WorkBuddy 终端进程状态。")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let pids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        var interactive: [Substring] = []
        for pid in pids {
            guard
                let command = commandLine(for: pid),
                let terminal = terminalName(for: pid)
            else { continue }
            if Self.isInteractiveCLICommand(command, tty: terminal) {
                interactive.append(pid)
            }
        }
        guard interactive.isEmpty else {
            throw SessionStoreError.commandFailed(
                "检测到 \(interactive.count) 个终端 WorkBuddy 正在运行，请先退出后再迁移对话。"
            )
        }
    }

    /// WorkBuddy 自己以后台模式拉起的 CLI 参数（这些都不是用户在终端里开的会话）
    private static let backgroundCLIFlags: Set<String> = [
        "--serve", "--prewarm", "--print", "--mcp", "--version", "--help"
    ]

    /// 带值的后台参数前缀（例如 --prewarm-id wb-pool-…）
    private static let backgroundCLIPrefixes = ["--prewarm-id", "--mcp-config", "--port"]

    /// 判定某个 CLI 进程是不是「用户在终端里跑着的会话」。
    ///
    /// 早期只判断「不含 --serve」，会漏掉 WorkBuddy 自己预热的 `--prewarm` 进程，
    /// 造成「检测到终端 WorkBuddy 正在运行」的误报。因此这里补两道判定：
    /// ① 排除已知的后台模式参数；
    /// ② 要求进程挂着真实终端 —— 交互式会话在 macOS 上必然有 tty（形如 ttys001），
    ///    而 WorkBuddy 拉起的后台进程一律没有（tty 显示为 `??`）。
    static func isInteractiveCLICommand(_ command: String, tty: String) -> Bool {
        let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.contains(where: { backgroundCLIFlags.contains($0) }) { return false }
        if tokens.contains(where: { token in
            backgroundCLIPrefixes.contains { token.hasPrefix($0) }
        }) { return false }

        let terminal = tty.trimmingCharacters(in: .whitespaces)
        guard !terminal.isEmpty, terminal != "??", terminal != "-" else { return false }
        return true
    }

    private func terminalName(for pid: Substring) -> String? {
        psField(for: pid, field: "tty=")
    }

    private func commandLine(for pid: Substring) -> String? {
        psField(for: pid, field: "command=")
    }

    private func psField(for pid: Substring, field: String) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(pid), "-o", field]
        process.standardOutput = output
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: 启动 / 打开会话

    @MainActor
    func launch() async throws {
        guard let applicationURL else { throw SessionStoreError.workBuddyNotInstalled }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration)
    }

    @MainActor
    func openSession(_ sessionID: String) throws {
        guard let url = Self.sessionDeepLink(sessionID) else {
            throw SessionStoreError.commandFailed("无法构造 WorkBuddy 对话链接。")
        }
        guard NSWorkspace.shared.open(url) else {
            throw SessionStoreError.commandFailed("WorkBuddy 无法打开该对话。")
        }
    }

    static func sessionDeepLink(_ sessionID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "workbuddy"
        components.host = "chat"
        components.path = "/\(sessionID)"
        return components.url
    }

    // MARK: 终端续聊

    func validateTerminalResume(_ session: SessionRecord) throws {
        guard let cliURL else {
            throw SessionStoreError.commandFailed("当前 WorkBuddy 版本没有附带命令行工具。")
        }
        guard FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            throw SessionStoreError.commandFailed("WorkBuddy 命令行工具当前不可执行。")
        }
        var isDir: ObjCBool = false
        guard
            FileManager.default.fileExists(atPath: session.workingDirectory, isDirectory: &isDir),
            isDir.boolValue
        else {
            throw SessionStoreError.commandFailed("该对话的工作目录已不存在，无法在终端继续。")
        }
    }

    @MainActor
    func openSessionInTerminal(_ session: SessionRecord) throws {
        try validateTerminalResume(session)
        guard let cliURL else {
            throw SessionStoreError.commandFailed("当前 WorkBuddy 版本没有附带命令行工具。")
        }
        let script = [
            "cd \(Self.shellQuote(session.workingDirectory))",
            "\(Self.shellQuote(cliURL.path)) --resume \(Self.shellQuote(session.id))"
        ].joined(separator: " && ")
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: appleScript)?.executeAndReturnError(&error)
        if let error {
            throw SessionStoreError.commandFailed(
                error[NSAppleScript.errorMessage] as? String ?? "无法打开终端。"
            )
        }
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @MainActor
    private func waitUntilStopped(deadline: Date) async -> Bool {
        while true {
            if Self.runningApplications().isEmpty { return true }
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }
}
