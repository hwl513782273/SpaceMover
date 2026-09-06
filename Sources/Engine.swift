//  Engine.swift — SpaceMover 迁移引擎
//  探查(空间层) / 引用安全闸 / mv+反向软链 / 验证
//  Copyright © 2026 banqiu. Released under the MIT License.

import Foundation
import AppKit

// MARK: - 数据模型

/// 单个项目（空间内的子项，仅用于预览/参考，不参与迁移计算）
struct ProjectInfo: Identifiable, Equatable {
    let id = UUID()
    let path: String
    var name: String { (path as NSString).lastPathComponent }
    var isSymlink: Bool = false
    var isGit: Bool = false
    var topItemCount: Int = 0
    var sizeString: String = "…"
}

/// 一个空间 = 容器根目录的**直接子目录**，是迁移的最小单位
struct SpaceInfo: Identifiable, Equatable {
    let id = UUID()
    let path: String                       // 空间绝对路径
    var name: String { (path as NSString).lastPathComponent }
    var isSymlink: Bool = false
    var isGit: Bool = false
    var sizeString: String = "…"
    var size: Int64 = 0
    var projectCount: Int = 0              // 直接子项目数（不含隐藏）
    var projects: [ProjectInfo] = []       // 内部项目（仅预览）
    var topItemCount: Int = 0              // 项目数 + 软链/隐藏等其它直接子
}

struct ReferenceHit: Identifiable, Equatable {
    let id = UUID()
    let file: String          // 相对显示路径
    let line: Int
    let text: String
    let level: Int            // 0=绿 1=黄 2=红
    let reason: String
}

struct MigrationRecord: Identifiable, Equatable {
    let id = UUID()
    let source: String        // 原位置（现为软链）
    let dest: String          // 新位置（真文件）
    var symlinkOK: Bool = false
}

/// 平台已注册工作空间（含体积，便于降序排列）
struct WorkspaceInfo: Identifiable {
    let id = UUID()
    let slug: String
    var path: String? = nil
    var size: Int64 = 0
    var sizeString: String = "?"
}

// MARK: - 引擎

enum SpaceEngine {

    static let junkDirs: Set<String> = [".git", "node_modules", "build", "DerivedData",
        "__pycache__", "venv", ".venv", ".gradle", "Pods", ".zcode", ".codeartsdoer",
        "dist", ".Trash", "build-intel", "staging", "win-unpacked"]
    static let scriptExts: Set<String> = ["py", "sh", "js", "ts", "mjs", "cjs", "jsx", "tsx",
        "swift", "m", "mm", "h", "c", "cpp", "rb", "pl", "yml", "yaml", "json", "toml",
        "ini", "cfg", "command", "zsh", "fish"]
    static let maxScanFileSize = 300 * 1024

    // MARK: 探查 — 空间层

    /// 把 root 的直接子目录当空间扫。每个空间再扫内部项目（仅预览用）。
    /// 隐藏目录、`.workbuddy`、日期会话空间 `2026-*` 默认跳过（按你的约定）。
    static func discoverSpaces(root: String, skipDateSessions: Bool = true) -> [SpaceInfo] {
        let fm = FileManager.default
        let rp = root.hasPrefix("~") ? NSString(string: root).expandingTildeInPath : root
        guard let items = try? fm.contentsOfDirectory(atPath: rp) else { return [] }
        var out: [SpaceInfo] = []
        for name in items.sorted() {
            if name.hasPrefix(".") { continue }
            if skipDateSessions && isDateSession(name) { continue }
            let full = (rp as NSString).appendingPathComponent(name)
            var st: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &st), st.boolValue else { continue }
            var info = SpaceInfo(path: full)
            info.isSymlink = isSymlink(full)
            info.isGit = fm.fileExists(atPath: full + "/.git")
            // 体积（软链=0，跳过递归）
            if !info.isSymlink {
                info.size = dirSize(full)
                info.sizeString = byteString(info.size)
            } else {
                info.sizeString = "链接"
            }
            // 内部项目
            if let kids = try? fm.contentsOfDirectory(atPath: full) {
                info.topItemCount = kids.filter { !$0.hasPrefix(".") }.count
                var projs: [ProjectInfo] = []
                for k in kids.sorted() where !k.hasPrefix(".") {
                    let pfull = (full as NSString).appendingPathComponent(k)
                    var kst: ObjCBool = false
                    guard fm.fileExists(atPath: pfull, isDirectory: &kst), kst.boolValue else { continue }
                    var pi = ProjectInfo(path: pfull)
                    pi.isSymlink = isSymlink(pfull)
                    pi.isGit = fm.fileExists(atPath: pfull + "/.git")
                    if !pi.isSymlink,
                       let gkids = try? fm.contentsOfDirectory(atPath: pfull) {
                        pi.topItemCount = gkids.filter { !$0.hasPrefix(".") }.count
                    }
                    projs.append(pi)
                }
                info.projects = projs
                info.projectCount = projs.count
            }
            out.append(info)
        }
        return out
    }

    /// 识别日期会话空间命名（YYYY-MM-DD… 或 YYYY-MM-DD-N-…）
    static func isDateSession(_ name: String) -> Bool {
        guard name.count >= 10 else { return false }
        let prefix = String(name.prefix(10))
        // 2026-08-15 或 2026-08-15-1
        if prefix.count == 10,
           let _ = prefix.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) {
            return true
        }
        return false
    }

    /// 兼容旧名：保留 `discover` 作为"扫空间"别名
    static func discover(root: String) -> [SpaceInfo] { discoverSpaces(root: root) }

    static func isSymlink(_ path: String) -> Bool {
        guard let rv = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType else { return false }
        return rv == .typeSymbolicLink
    }

    static func computeSize(_ path: String) -> String {
        byteString(dirSize(path))
    }

    static func byteString(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: n)
    }

    /// 目录真实递归体积（字节，跳过 junkDirs）
    static func dirSize(_ path: String) -> Int64 {
        let fm = FileManager.default
        guard !isSymlink(path) else { return 0 }
        var total: Int64 = 0
        guard let walker = fm.enumerator(atPath: path) else { return 0 }
        for case let f as String in walker {
            // 仅当当前目录自身名命中 junkDirs 才跳过其子目录；
            // 用 pathComponents 任意层级命中会误伤（如路径中某层叫 build → 整棵体积被低估）
            let last = (f as NSString).lastPathComponent
            if junkDirs.contains(last) { walker.skipDescendants(); continue }
            let full = (path as NSString).appendingPathComponent(f)
            guard let attr = try? fm.attributesOfItem(atPath: full),
                  let sz = attr[.size] as? Int64,
                  (attr[.type] as? FileAttributeType) == .typeRegular else { continue }
            total += sz
        }
        return total
    }

    // MARK: 平台已注册工作空间

    /// ~/.workbuddy/projects/ 下平台已注册的工作空间信息（按大小降序）
    static func registeredWorkspaces() -> [WorkspaceInfo] {
        let dir = NSString(string: "~/.workbuddy/projects").expandingTildeInPath
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [WorkspaceInfo] = []
        for slug in items.sorted() where !slug.hasPrefix(".") {
            var info = WorkspaceInfo(slug: slug)
            if let p = slugToPath(slug) {
                info.path = p
                info.size = dirSize(p)
                info.sizeString = byteString(info.size)
            }
            out.append(info)
        }
        return out.sorted { $0.size > $1.size }
    }

    /// slug 尽力还原成真实路径（能存在才算还原成功）。
    /// 策略：第一段 `Users` 对应 `/Users`；其余段先全部当分隔符试，
    /// 再逐级把末尾若干段重新合并为含 `-` 的名字重试（k 从 0 到段数）。
    /// 兼容「名字里本就含连字符」的目录（如时间戳命名 `2026-08-20-01-31-07`），
    /// 同时对任意真实已消失的目录仍返回 nil。
    static func slugToPath(_ slug: String) -> String? {
        let parts = slug.components(separatedBy: "-")
        guard !parts.isEmpty else { return nil }
        let root = "/" + parts[0]
        let rest = Array(parts.dropFirst())
        for k in 0...rest.count {
            let prefix = Array(rest.prefix(rest.count - k))
            let merged = rest.suffix(k).joined(separator: "-")
            var segs = prefix
            if !merged.isEmpty { segs.append(merged) }
            let cand = ([root] + segs).joined(separator: "/")
            if FileManager.default.fileExists(atPath: cand) { return cand }
        }
        return nil
    }

    // MARK: 安全闸 — 引用扫描

    /// 自引用: 源内脚本引用自身绝对路径（迁移后软链兜底，绿）
    /// 外部绝对引用: 其他目录脚本用绝对路径引用（软链兜底，黄）
    /// 外部相对引用: 其他目录脚本用 ../<名字> 跨目录引用（迁移后易断，红）
    static func scanReferences(source: String, externalRoots: [String],
                               progress: @escaping (String) -> Void) -> [ReferenceHit] {
        var hits: [ReferenceHit] = []
        let sourceName = (source as NSString).lastPathComponent

        progress("扫描源内自引用…")
        hits += scanDir(source, matchers: [
            (pattern: source, level: 0, reason: "自引用（随目录迁移 + 软链兜底，保持有效）"),
            (pattern: "../" + sourceName, level: 2, reason: "源内跨出目录的相对引用，迁移后可能断链")
        ], relativeTo: source)

        for root in externalRoots {
            guard root != source, FileManager.default.fileExists(atPath: root) else { continue }
            progress("扫描外部引用: \(sourceName) …")
            let ext = scanDir(root, matchers: [
                (pattern: source, level: 1, reason: "外部绝对引用（软链兜底有效，删除软链会断）"),
                (pattern: "../" + sourceName + "/", level: 2, reason: "外部相对路径跨目录引用，迁移后断链风险高"),
                (pattern: "../" + sourceName, level: 2, reason: "外部相对路径跨目录引用，迁移后断链风险高")
            ], relativeTo: root, excludePath: source)
            hits += ext
        }
        var seen = Set<String>()
        hits = hits.filter { seen.insert("\($0.file)|\($0.line)|\($0.text)|\($0.level)").inserted }
        return hits
    }

    private static func scanDir(_ root: String, matchers: [(pattern: String, level: Int, reason: String)],
                                relativeTo: String, excludePath: String? = nil) -> [ReferenceHit] {
        var hits: [ReferenceHit] = []
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: root) else { return hits }
        for case let f as String in walker {
            let comps = (f as NSString).pathComponents
            if comps.contains(where: { junkDirs.contains($0) }) { walker.skipDescendants(); continue }
            let full = (root as NSString).appendingPathComponent(f)
            if let ex = excludePath, full.hasPrefix(ex) { walker.skipDescendants(); continue }
            let ext = (f as NSString).pathExtension.lowercased()
            guard scriptExts.contains(ext) else { continue }
            guard let attr = try? fm.attributesOfItem(atPath: full),
                  let sz = attr[.size] as? Int64, sz <= maxScanFileSize,
                  attr[.type] as? FileAttributeType == .typeRegular else { continue }
            guard let data = fm.contents(atPath: full) else { continue }
            let content = String(decoding: data, as: UTF8.self)
            for (i, line) in content.components(separatedBy: .newlines).enumerated() {
                for m in matchers where line.contains(m.pattern) {
                    hits.append(ReferenceHit(file: f, line: i + 1,
                        text: String(line.prefix(160)), level: m.level, reason: m.reason))
                }
            }
        }
        return hits
    }

    // MARK: 执行 — git 存档 / mv + 反向软链

    static func runGit(_ args: [String], cwd: String) -> (ok: Bool, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (false, "git 启动失败: \(error.localizedDescription)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (p.terminationStatus == 0, out)
    }

    /// 迁移前 git 存档；返回日志（nil=非 git 或干净无需提交）
    static func gitCommitArchive(_ path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path + "/.git") else { return nil }
        let st = runGit(["status", "--porcelain"], cwd: path)
        guard st.ok, !st.out.isEmpty else { return nil }
        let add = runGit(["add", "-A"], cwd: path)
        guard add.ok else { return "git add 失败: \(add.out)" }
        let cm = runGit(["commit", "-m", "chore: SpaceMover 迁移前统一存档"], cwd: path)
        if cm.ok { return "git 存档完成" }
        if cm.out.contains("identity") || cm.out.contains("tell me who you are") {
            return "⚠️ git 身份缺失，跳过存档（可稍后手动 commit）"
        }
        return "git commit 异常: \(cm.out)"
    }

    /// 迁移单个空间：把 src(空间路径) 整个 mv 到 destDir/<空间名>/，原位留反向软链。
    /// 重复副本→废纸篓；重名→(2)。
    static func moveSpaceWithSymlink(src: String, destRoot: String) throws -> (MigrationRecord, String) {
        let fm = FileManager.default
        var log = ""
        try fm.createDirectory(atPath: destRoot, withIntermediateDirectories: true)
        let name = (src as NSString).lastPathComponent
        let targetDir = destRoot
        let target = targetDir + "/" + name
        try fm.createDirectory(atPath: target, withIntermediateDirectories: true)

        if fm.fileExists(atPath: target) {
            if isSameFile(src, target) {
                if trash(src) {
                    log += "│  ⚠️ 与目标重复（MD5 相同）→ 已移入废纸篓: \(name)\n"
                    return (MigrationRecord(source: "TRASHED", dest: target), log)
                }
            }
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var i = 2
            while fm.fileExists(atPath: target) {
                let t = targetDir + "/" + base + " (\(i))" + (ext.isEmpty ? "" : "." + ext)
                i += 1
                if fm.fileExists(atPath: t) { continue }
                try fm.moveItem(atPath: src, toPath: t)
                try fm.createSymbolicLink(atPath: src, withDestinationPath: t)
                log += "│  ✅ 已移动 → \(t)（重名改(2)）\n│  ✅ 反向软链 \(src) → \(t)\n"
                return (MigrationRecord(source: src, dest: t), log)
            }
        }

        try fm.moveItem(atPath: src, toPath: target)
        log += "│  ✅ 已移动 → \(target)\n"
        try fm.createSymbolicLink(atPath: src, withDestinationPath: target)
        log += "│  ✅ 反向软链 \(src) → \(target)\n"
        return (MigrationRecord(source: src, dest: target), log)
    }

    /// 单项目级迁移（保留旧 API 兼容）
    static func moveWithSymlink(src: String, destDir: String) throws -> (MigrationRecord, String) {
        let fm = FileManager.default
        var log = ""
        try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
        let name = (src as NSString).lastPathComponent
        var target = destDir + "/" + name

        if fm.fileExists(atPath: target) {
            if isSameFile(src, target) {
                if trash(src) {
                    log += "│  ⚠️ 与目标重复（MD5 相同）→ 已移入废纸篓: \(name)\n"
                    return (MigrationRecord(source: "TRASHED", dest: target), log)
                }
            }
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var i = 2
            while fm.fileExists(atPath: target) {
                target = destDir + "/" + base + " (\(i))" + (ext.isEmpty ? "" : "." + ext)
                i += 1
            }
            log += "│  重名 → 改名 \(name) → \((target as NSString).lastPathComponent)\n"
        }

        try fm.moveItem(atPath: src, toPath: target)
        log += "│  ✅ 已移动 → \(target)\n"
        try fm.createSymbolicLink(atPath: src, withDestinationPath: target)
        log += "│  ✅ 反向软链 \(src) → \(target)\n"
        return (MigrationRecord(source: src, dest: target), log)
    }

    /// 反迁移（迁回）单个已迁移空间：
    /// 删原位置软链，把真实文件从目标目录移回原位置，目标处副本随之撤销（彻底迁回）。
    static func unmigrate(src: String) throws -> String {
        let fm = FileManager.default
        var log = ""
        guard fm.fileExists(atPath: src) else {
            throw NSError(domain: "SpaceMover", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "原位置不存在：\(src)"])
        }
        guard isSymlink(src) else {
            throw NSError(domain: "SpaceMover", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "该空间未迁移（原位置不是软链），无需反迁移"])
        }
        let realTarget: String
        do {
            realTarget = try fm.destinationOfSymbolicLink(atPath: src)
        } catch {
            throw NSError(domain: "SpaceMover", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "无法解析软链目标：\(error.localizedDescription)"])
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: realTarget, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "SpaceMover", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "目标文件缺失或不是目录：\(realTarget)"])
        }
        let name = (src as NSString).lastPathComponent
        log += "│  反迁移 \(name): \(realTarget) → \(src)\n"
        try fm.removeItem(atPath: src)
        log += "│  🗑 已移除原位置软链\n"
        try fm.moveItem(atPath: realTarget, toPath: src)
        log += "│  ✅ 已移回原位置（目标处副本已撤销）\n"
        return log
    }

    static func isSameFile(_ a: String, _ b: String) -> Bool {
        let fm = FileManager.default
        guard let da = fm.contents(atPath: a), let db = fm.contents(atPath: b) else { return false }
        guard da.count == db.count else { return false }
        if da.count > 50 * 1024 * 1024 {
            guard let fa = FileHandle(forReadingAtPath: a), let fb = FileHandle(forReadingAtPath: b) else { return false }
            defer { try? fa.close(); try? fb.close() }
            for _ in 0..<(da.count / (4 * 1024 * 1024) + 1) {
                let ca = fa.readData(ofLength: 4 * 1024 * 1024)
                let cb = fb.readData(ofLength: 4 * 1024 * 1024)
                if ca != cb { return false }
                if ca.isEmpty { break }
            }
            return true
        }
        return da == db
    }

    static func trash(_ path: String) -> Bool {
        try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
        return !FileManager.default.fileExists(atPath: path)
    }

    // MARK: 验证

    static func verify(records: [MigrationRecord]) -> [String] {
        var lines: [String] = []
        let fm = FileManager.default
        var ok = 0, bad = 0
        for r in records {
            if r.source == "TRASHED" { continue }
            let linkAlive = fm.fileExists(atPath: r.source)
            let destAlive = fm.fileExists(atPath: r.dest)
            let linkOK = linkAlive && isSymlink(r.source)
            if linkOK && destAlive { ok += 1 } else { bad += 1 }
            lines.append("\(linkOK && destAlive ? "✅" : "❌") \(r.source) → \(r.dest)")
        }
        lines.insert("软链 \(ok) 条有效 / \(bad) 条异常", at: 0)
        return lines
    }
}