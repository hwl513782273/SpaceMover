//  SpaceMoverApp.swift — 工作空间迁移器（空间层）
//  探查(空间) → 选空间 → 安全闸 → 确认 → mv+反向软链 → 验证
//  Copyright © 2026 banqiu. Released under the MIT License.

import SwiftUI
import AppKit

// MARK: - 应用元信息
struct AppInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
    /// build 号（CFBundleVersion）——版本号不变时用它区分「同版本号的重打包产物」
    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
    /// 「1.3.0 (14)」形式；build 读不到时退化为纯版本号，界面不出现空括号
    static var versionWithBuild: String {
        build.isEmpty ? version : "\(version) (\(build))"
    }
}

@main
struct SpaceMoverApp: App {
    var body: some Scene {
        WindowGroup("SpaceMover · 空间迁移器 / 会话续聊") {
            RootView()
                .frame(minWidth: 1080, minHeight: 720)
                .tint(Color(red: 0.28, green: 0.55, blue: 0.95))
        }
    }
}

// MARK: - 主界面

/// 在 Finder 中打开（高亮选中）一个路径；路径为空时自动禁用，避免误点。
struct OpenInFinderButton: View {
    let path: String?
    var label: String = "打开"
    var body: some View {
        Button(label) {
            guard let p = path, !p.isEmpty else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
        }
        .disabled((path?.isEmpty ?? true))
        .fixedSize()
        .help(path?.isEmpty == false ? "在 Finder 中显示此目录" : "无有效路径可选")
    }
}

/// 探查空间列表的排序方式
enum SpaceSortMode: String, CaseIterable, Identifiable {
    case sizeDesc = "按大小"
    case unmigratedFirst = "按未迁移"
    var id: String { rawValue }
}

struct ContentView: View {
    // 探查
    @State private var rootPath = NSString(string: "~/Downloads/workbuddy 项目").expandingTildeInPath
    @State private var destPath = NSString(string: "~/Downloads/workbuddy 项目").expandingTildeInPath
    @State private var spaces: [SpaceInfo] = []
    @State private var scanning = false
    @State private var selected: Set<UUID> = []
    @State private var workspaces: [WorkspaceInfo] = []
    @State private var expandedSpaces: Set<UUID> = []  // 展开看内含项目
    @State private var spaceSort: SpaceSortMode = .sizeDesc

    // 平台默认目录快捷入口（用户指定，非自动探测）
    private static let wbDefault = NSString(string: "~/WorkBuddy").expandingTildeInPath
    private static let zcodeDefault = NSString(string: "~/Documents").expandingTildeInPath

    // 安全闸
    @State private var hits: [ReferenceHit] = []
    @State private var gateBusy = false
    @State private var gateDone = false
    @State private var allowRed = false
    // 执行
    @State private var commitBefore = true
    @State private var logLines: [String] = []
    @State private var busy = false
    @State private var records: [MigrationRecord] = []
    @State private var verifyLines: [String] = []
    // 其他
    @State private var showAbout = false
    @State private var pendingUnmigrate: SpaceInfo? = nil
    @State private var pendingUnmigrateBatch: [SpaceInfo]? = nil

    var selectedSpaces: [SpaceInfo] { spaces.filter { selected.contains($0.id) } }
    /// 已勾选且已迁移(软链)的空间 —— 批量迁回仅作用于这些
    var unmigrateTargets: [SpaceInfo] { selectedSpaces.filter { $0.isSymlink } }
    var canUnmigrateBatch: Bool { !unmigrateTargets.isEmpty && !busy }
    /// 探查空间列表排序：按大小降序 / 未迁移(非软链)优先且同组按大小降序
    var sortedSpaces: [SpaceInfo] {
        switch spaceSort {
        case .sizeDesc:
            return spaces.sorted { $0.size > $1.size }
        case .unmigratedFirst:
            return spaces.sorted {
                if $0.isSymlink != $1.isSymlink { return !$0.isSymlink }
                return $0.size > $1.size
            }
        }
    }
    var greenN: Int { hits.filter { $0.level == 0 }.count }
    var yellowN: Int { hits.filter { $0.level == 1 }.count }
    var redN: Int { hits.filter { $0.level == 2 }.count }
    var canMigrate: Bool {
        !selectedSpaces.isEmpty && gateDone && (redN == 0 || allowRed) && !busy
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                step1
                step3
                step4
                step6
            }.padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("关于") { showAbout = true }
            }
        }
        .sheet(isPresented: $showAbout) { AboutView() }
        .alert("确认反迁移（迁回）", isPresented: Binding(
            get: { pendingUnmigrate != nil },
            set: { if !$0 { pendingUnmigrate = nil } }
        )) {
            Button("取消", role: .cancel) { pendingUnmigrate = nil }
            Button("确认迁回", role: .destructive) { confirmUnmigrate() }
        } message: {
            if let s = pendingUnmigrate {
                Text("将把真实文件从目标目录移回：\n\(s.path)\n并移除原位置的软链。此操作会移动文件，无法自动撤销。")
            }
        }
        .alert("确认批量反迁移（迁回）", isPresented: Binding(
            get: { pendingUnmigrateBatch != nil },
            set: { if !$0 { pendingUnmigrateBatch = nil } }
        )) {
            Button("取消", role: .cancel) { pendingUnmigrateBatch = nil }
            Button("确认批量迁回", role: .destructive) { confirmUnmigrateBatch() }
        } message: {
            if let list = pendingUnmigrateBatch {
                Text("将把 \(list.count) 个已迁移空间迁回原位置：删软链 + 真实文件从目标移回。此操作会移动文件，无法自动撤销。")
            }
        }
        // 选中空间或目标目录变化后，必须重新跑安全闸，避免用过期的引用扫描结果继续迁移
        .onChange(of: selected) { _ in gateDone = false }
        .onChange(of: destPath) { _ in gateDone = false }
    }

    // MARK: Header（与 AboutView 同款风格：左图标 + 右标题）

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            if let icon = loadAppIcon() {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("SpaceMover").font(.system(size: 26, weight: .bold))
                Text("工作空间迁移器 · mv + 反向软链 · 安全闸扫描").foregroundColor(.secondary)
            }
            Spacer()
            Text("v\(AppInfo.versionWithBuild)").foregroundColor(.secondary).font(.callout)
                .padding(.top, 6)
        }
    }

    // 加载 AppIcon（即 app 图标，Resources/AppIcon.icns）
    private func loadAppIcon() -> NSImage? {
        let resDir = Bundle.main.resourcePath ?? ""
        return NSImage(contentsOfFile: resDir + "/AppIcon.icns")
    }

    // MARK: 步骤 1+2 探查与选源

    private var step1: some View {
        GroupBox(label: Text("① 探查空间 / ② 选源与目标").font(.headline)) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("源目录").frame(width: 60, alignment: .leading)
                    TextField("路径", text: $rootPath).textFieldStyle(.roundedBorder)
                    Button("浏览…") { pickDir("选择源根目录") { rootPath = $0 } }
                    OpenInFinderButton(path: rootPath)
                    Button("WorkBuddy 默认") { rootPath = Self.wbDefault }
                    Button("Zcode 默认") { rootPath = Self.zcodeDefault }
                    Button(scanning ? "扫描中…" : "扫描") { rescan() }.disabled(scanning)
                }
                HStack {
                    Text("目标目录").frame(width: 60, alignment: .leading)
                    TextField("路径", text: $destPath).textFieldStyle(.roundedBorder)
                    Button("浏览…") { pickDir("选择目标目录") { destPath = $0 } }
                    OpenInFinderButton(path: destPath)
                }
                // 平台已注册工作空间（可滚动，占用高度保持）
                VStack(alignment: .leading, spacing: 3) {
                    Text("平台已注册工作空间（~/.workbuddy/projects，按大小降序）：\(workspaces.isEmpty ? "读取中…" : "\(workspaces.count) 个")")
                        .font(.caption).foregroundColor(.secondary)
                    if !workspaces.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(workspaces) { w in
                                    HStack(spacing: 6) {
                                        Text("•").foregroundColor(.secondary)
                                        Text(w.slug).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                        Spacer()
                                        if let p = w.path {
                                            Text(p).font(.system(size: 10, design: .monospaced))
                                                .foregroundColor(.secondary).lineLimit(1)
                                        } else {
                                            Text("路径不可还原").font(.caption2).foregroundColor(.orange)
                                        }
                                        Text(w.sizeString).font(.caption).foregroundColor(.secondary).frame(width: 70, alignment: .trailing)
                                        OpenInFinderButton(path: w.path, label: "打开")
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(maxHeight: 150)
                    }
                }
                .padding(6)
                .background(Color.black.opacity(0.18))
                .cornerRadius(6)

                if spaces.isEmpty {
                    Text("点击「扫描」列出源目录下的空间").foregroundColor(.secondary).padding(.vertical, 8)
                } else {
                    HStack {
                        Button(selectedSpaces.count == spaces.count ? "全不选" : "全选") { toggleAll() }
                        Button("全选已迁移") { toggleAllUnmigrated() }
                            .disabled(spaces.filter { $0.isSymlink }.isEmpty)
                        Spacer()
                        Picker("排序", selection: $spaceSort) {
                            ForEach(SpaceSortMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .help("按大小：体积大的在前；按未迁移：未迁移(非软链)优先，同组再按大小")
                        Text("已选 \(selectedSpaces.count) / \(spaces.count) · 可迁回 \(unmigrateTargets.count)").foregroundColor(.secondary)
                    }
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(sortedSpaces) { s in
                                SpaceRow(
                                    info: s,
                                    isOn: Binding(
                                        get: { selected.contains(s.id) },
                                        set: { v in if v { selected.insert(s.id) } else { selected.remove(s.id) } }),
                                    expanded: Binding(
                                        get: { expandedSpaces.contains(s.id) },
                                        set: { v in if v { expandedSpaces.insert(s.id) } else { expandedSpaces.remove(s.id) } }),
                                    onUnmigrate: { pendingUnmigrate = s }
                                )
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 360)
                }
            }.padding(8)
        }
    }

    // MARK: 步骤 3 安全闸

    private var step3: some View {
        GroupBox(label: Text("③ 安全闸 · 引用扫描").font(.headline)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button(gateBusy ? "扫描中…" : "扫描引用") { scanGate() }
                        .disabled(gateBusy || selectedSpaces.isEmpty || !unmigrateTargets.isEmpty)
                    Text("对已选空间全树扫描：源内自引用 / 外部绝对引用 / 相对跨目录引用")
                        .font(.caption).foregroundColor(.secondary)
                }
                if !unmigrateTargets.isEmpty {
                    Text("已选含已迁移(软链)空间，将走反迁移，已禁用安全闸扫描").font(.caption).foregroundColor(.blue)
                }
                if gateDone {
                    HStack(spacing: 16) {
                        Label("\(greenN) 绿·自引用(软链兜底有效)", systemImage: "circle.fill").foregroundColor(.green)
                        Label("\(yellowN) 黄·外部绝对引用(软链兜底)", systemImage: "circle.fill").foregroundColor(.yellow)
                        Label("\(redN) 红·相对跨目录引用(易断)", systemImage: "circle.fill").foregroundColor(.red)
                    }.font(.callout)
                    if !hits.isEmpty {
                        ForEach(hits.prefix(80)) { h in
                            HStack(alignment: .top, spacing: 6) {
                                Circle().fill(colorOf(h.level)).frame(width: 8, height: 8).padding(.top, 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(h.file):\(h.line) · \(h.reason)").font(.caption).bold()
                                    Text(h.text).font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary).lineLimit(1)
                                }
                            }
                        }
                        if hits.count > 80 { Text("…共 \(hits.count) 条").font(.caption).foregroundColor(.secondary) }
                    }
                    if redN > 0 {
                        Toggle("我已审阅红灯项，仍要继续迁移（软链兜底可解绝大多数断链）", isOn: $allowRed)
                            .font(.callout)
                    }
                }
            }.padding(8)
        }
    }

    // MARK: 步骤 4+5 确认与执行

    private var step4: some View {
        GroupBox(label: Text("④ 确认迁移计划 · ⑤ 执行 mv + 反向软链").font(.headline)) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("迁移前对 git 仓库自动 commit 存档（推荐）", isOn: $commitBefore)
                if !selectedSpaces.isEmpty {
                    ForEach(selectedSpaces) { s in
                        Text("\(s.path)  →  \(destPath)/\(s.name)/")
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                    }
                }
                HStack(spacing: 10) {
                    Button(busy ? "迁移中…" : "开始迁移") { migrate() }.disabled(!canMigrate)
                        .buttonStyle(.borderedProminent)
                    Button(busy ? "迁回中…" : "批量迁回") { pendingUnmigrateBatch = unmigrateTargets }
                        .disabled(!canUnmigrateBatch)
                        .buttonStyle(.bordered)
                        .help("把已勾选的已迁移空间批量迁回原位置：删软链 + 真实文件移回")
                }
                if !canMigrate && !selectedSpaces.isEmpty {
                    Text(gateDone ? (redN > 0 && !allowRed ? "存在红灯引用，请审阅后勾选继续" : "") : "请先完成安全闸扫描")
                        .font(.caption).foregroundColor(.orange)
                }
                if !logLines.isEmpty {
                    LogBox(lines: logLines)
                }
            }.padding(8)
        }
    }

    // MARK: 步骤 6 验证

    private var step6: some View {
        GroupBox(label: Text("⑥ 验证报告").font(.headline)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("重新验证") { runVerify() }.disabled(records.isEmpty)
                    Button("导出报告…") { exportReport() }.disabled(records.isEmpty)
                }
                if !verifyLines.isEmpty {
                    LogBox(lines: verifyLines)
                }
            }.padding(8)
        }
    }

    // MARK: 动作

    private func rescan() {
        scanning = true; spaces = []; selected = []
        let root = rootPath.hasPrefix("~") ? NSString(string: rootPath).expandingTildeInPath : rootPath
        DispatchQueue.global(qos: .userInitiated).async {
            let infos = SpaceEngine.discoverSpaces(root: root)
            let s = SpaceEngine.registeredWorkspaces()
            DispatchQueue.main.async {
                spaces = infos; workspaces = s; scanning = false
            }
        }
    }

    private func toggleAll() {
        if selectedSpaces.count == spaces.count { selected = [] }
        else { selected = Set(spaces.map { $0.id }) }
    }

    /// 全选/取消全选「已迁移(软链)」空间 —— 专供批量迁回
    private func toggleAllUnmigrated() {
        let migrated = spaces.filter { $0.isSymlink }.map { $0.id }
        guard !migrated.isEmpty else { return }
        let set = Set(migrated)
        if set.isSubset(of: selected) {
            selected.subtract(set)   // 已全选已迁移 → 取消这些
        } else {
            selected.formUnion(set)  // 否则全部勾上已迁移
        }
    }

    private func scanGate() {
        gateBusy = true; hits = []; gateDone = false
        let srcs = selectedSpaces.map { $0.path }
        let exts = spaces.filter { !selected.contains($0.id) }.map { $0.path }
        DispatchQueue.global(qos: .userInitiated).async {
            var all: [ReferenceHit] = []
            for s in srcs {
                all += SpaceEngine.scanReferences(source: s, externalRoots: exts) { _ in }
            }
            DispatchQueue.main.async { hits = all; gateBusy = false; gateDone = true }
        }
    }

    private func migrate() {
        busy = true
        let items = selectedSpaces.map { $0.path }
        let dest = destPath.hasPrefix("~") ? NSString(string: destPath).expandingTildeInPath : destPath
        var localRecords: [MigrationRecord] = []
        var localLog: [String] = ["—— 迁移开始 \(Self.now()) ——"]
        DispatchQueue.global(qos: .userInitiated).async {
            for src in items {
                let name = (src as NSString).lastPathComponent
                localLog.append("▶ \(name)")
                if SpaceEngine.isSymlink(src) {
                    localLog.append("│  跳过：已是软链")
                    continue
                }
                if commitBefore, let msg = SpaceEngine.gitCommitArchive(src) {
                    localLog.append("│  \(msg)")
                }
                do {
                    let (rec, lg) = try SpaceEngine.moveSpaceWithSymlink(src: src, destRoot: dest)
                    lg.split(separator: "\n").forEach { localLog.append(String($0)) }
                    if rec.source != "TRASHED" { localRecords.append(rec) }
                } catch {
                    localLog.append("│  ❌ 失败: \(error.localizedDescription)")
                }
            }
            localLog.append("—— 迁移结束 ——")
            let vr = SpaceEngine.verify(records: localRecords)
            DispatchQueue.main.async {
                records = localRecords
                logLines = localLog
                verifyLines = vr
                busy = false
                rescan()
            }
        }
    }

    private func confirmUnmigrate() {
        guard let s = pendingUnmigrate else { return }
        pendingUnmigrate = nil
        let src = s.path
        var localLog: [String] = ["—— 反迁移开始 \(Self.now()) ——", "▶ \(src)"]
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let lg = try SpaceEngine.unmigrate(src: src)
                lg.split(separator: "\n").forEach { localLog.append(String($0)) }
            } catch {
                localLog.append("│  ❌ 失败: \(error.localizedDescription)")
            }
            localLog.append("—— 反迁移结束 ——")
            DispatchQueue.main.async {
                logLines = localLog
                rescan()
            }
        }
    }

    /// 批量反迁移：遍历已勾选且已迁移的空间逐个迁回
    private func confirmUnmigrateBatch() {
        guard let list = pendingUnmigrateBatch, !list.isEmpty else { return }
        pendingUnmigrateBatch = nil
        let targets = list
        busy = true
        var localLog: [String] = ["—— 批量反迁移开始 \(Self.now()) ——"]
        DispatchQueue.global(qos: .userInitiated).async {
            for s in targets {
                localLog.append("▶ \(s.path)")
                do {
                    let lg = try SpaceEngine.unmigrate(src: s.path)
                    lg.split(separator: "\n").forEach { localLog.append(String($0)) }
                } catch {
                    localLog.append("│  ❌ 失败: \(error.localizedDescription)")
                }
            }
            localLog.append("—— 批量反迁移结束（共 \(targets.count) 个）——")
            DispatchQueue.main.async {
                logLines = localLog
                busy = false
                rescan()
            }
        }
    }

    private func runVerify() {
        verifyLines = SpaceEngine.verify(records: records)
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SpaceMover迁移报告_\(Self.now()).txt"
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            var text = "SpaceMover 迁移报告 \(Self.now())\n" + String(repeating: "=", count: 40) + "\n\n[迁移日志]\n"
            text += logLines.joined(separator: "\n") + "\n\n[验证结果]\n" + verifyLines.joined(separator: "\n") + "\n"
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func pickDir(_ title: String, done: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = title
        panel.begin { resp in
            if resp == .OK, let url = panel.url { done(url.path) }
        }
    }

    private func colorOf(_ level: Int) -> Color {
        level == 0 ? .green : (level == 1 ? .yellow : .red)
    }

    static func now() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }
}

// MARK: - 子视图

struct SpaceRow: View {
    let info: SpaceInfo
    @Binding var isOn: Bool
    @Binding var expanded: Bool
    var onUnmigrate: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Toggle("", isOn: $isOn).labelsHidden()
                Button(action: { expanded.toggle() }) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundColor(.secondary).frame(width: 14)
                }.buttonStyle(.plain)
                Text(info.name).bold()
                if info.isSymlink { Text("软链").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.blue.opacity(0.3)).cornerRadius(4) }
                if info.isGit { Text("git").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.orange.opacity(0.3)).cornerRadius(4) }
                Spacer()
                if info.isSymlink {
                    Button("迁回") { onUnmigrate() }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("反迁移：把真实文件从目标移回原位置，并移除软链")
                }
                Text("\(info.projectCount) 项目 · \(info.sizeString)").foregroundColor(.secondary).font(.caption)
            }.padding(.vertical, 2)
            if expanded && !info.projects.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(info.projects.prefix(20)) { p in
                        HStack(spacing: 4) {
                            Text("├").foregroundColor(.secondary).font(.system(size: 10))
                            Text(p.name).font(.system(size: 11))
                            if p.isSymlink { Text("软链").font(.system(size: 9)).foregroundColor(.blue) }
                            Spacer()
                            Text("\(p.topItemCount)项").font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    if info.projects.count > 20 {
                        Text("└ …还有 \(info.projects.count - 20) 个").font(.caption2).foregroundColor(.secondary)
                    }
                }.padding(.leading, 50).padding(.vertical, 2)
            }
        }
    }
}

struct LogBox: View {
    let lines: [String]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(6)
        }
        .frame(maxHeight: 180)
        .background(Color.black.opacity(0.35))
        .cornerRadius(6)
    }
}

// MARK: - AboutView（与主界面 header 同款风格：左图标 + 右标题）

struct AboutView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                if let icon = loadAboutIcon() {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("SpaceMover").font(.title2).bold()
                        Spacer()
                        Text("v\(AppInfo.versionWithBuild)").foregroundColor(.secondary).font(.callout)
                    }
                    Text("工作空间迁移器").foregroundColor(.secondary)
                    Text("探查空间 → 选源 → 安全闸 → 确认 → mv+反向软链 → 验证")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Label("mv 整文件夹 + 反向软链，旧路径照常可读", systemImage: "arrow.triangle.swap")
                    .font(.caption)
                Label("三色安全闸：自引用 / 外部绝对 / 相对跨目录", systemImage: "checkmark.shield")
                    .font(.caption)
                Label("重复→废纸篓、重名→(2)，零数据丢失", systemImage: "trash")
                    .font(.caption)
            }.foregroundColor(.secondary)
            Spacer().frame(height: 4)
            Text("Copyright © 2026 banqiu.\nReleased under the MIT License.")
                .font(.caption2).foregroundColor(.secondary)
        }.padding(24).frame(width: 440, height: 240)
    }

    // 关于页图标 = app 图标（Resources/AppIcon.icns）
    private func loadAboutIcon() -> NSImage? {
        let resDir = Bundle.main.resourcePath ?? ""
        return NSImage(contentsOfFile: resDir + "/AppIcon.icns")
    }
}