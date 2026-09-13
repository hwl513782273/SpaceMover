<p align="center">
  <img src="app-icon.png" width="128" alt="SpaceMover">
</p>

<h1 align="center">SpaceMover / 空间迁移器</h1>

<p align="center">
  <b>中文</b> | <a href="#english">English</a>
</p>


<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS-black" alt="platform">
  <img src="https://img.shields.io/badge/arch-universal-blue" alt="arch">
  <img src="https://img.shields.io/badge/engine-SwiftUI-orange" alt="engine">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="license">
</p>


---

<p align="center">
  <a href="https://github.com/hwl513782273/SpaceMover/releases/latest">下载最新版 / Download</a>
  ·
  <a href="https://github.com/hwl513782273/SpaceMover/issues">问题反馈 / Issues</a>
</p>

> macOS 原生空间迁移工具：把工作空间（目录）迁到目标磁盘并在原处留软链，平台引用不断；支持探查排序、引用安全闸、单空间与批量反迁移（迁回）。
> A native macOS tool that relocates workspaces to another disk while leaving a symlink in place, keeping references intact — with space exploration, a reference-safety gate, and single/batch unmigrate (move-back).

> **作者 Author：banqiu** **许可证 License：MIT**（详见 LICENSE）。可自由使用、修改与再分发，须保留版权与许可声明。


## 中文

### 主要功能

- **探查空间列表**：扫描各空间的体积与项目数，支持按大小 / 未迁移降序排序，列表可滚动浏览。
- **安全迁移**：迁移前可选对 git 仓库自动 commit 存档；「扫描引用」安全闸检测源内自引用 / 外部绝对引用 / 相对跨目录引用，红黄灯预警。
- **软链保持引用**：真实文件移到目标目录，原位置留软链（symlink），平台与工程的相对/绝对引用无缝衔接。
- **反迁移（迁回）**：单空间或批量（多选 + 全选已迁移）一键迁回 —— 删软链并真实文件移回原处。
- **安全机制**：反迁移类操作强制二次确认；所选含已迁移空间时自动禁用「扫描引用」防误触。
- **会话续聊**：浏览 WorkBuddy 历史对话，跨账号「迁移并继续」；跨电脑可用 `.wbsession` 存档导出/导入。
- **账号中心**：枚举本机全部 WorkBuddy 账号历史快照，跨账号切换视角；底部「签到 / 旅行日志」记录真实提交（30 天 / 500 条）。
- **一键签到 · 派猫猫**：逐账号查签到状态、未签自动提交；旅行「派发 / 领奖」按状态机自动推进（idle→depart、arrived→claim）。
- **Token 用量**：扫描全部转录 jsonl（含 subagents 子代理），mmap + 逐文件增量缓存，秒级出 Token 总量 / 按天趋势 / 按项目分布。
- **积分用量**：与 Token 用量同源扫描，统计逐请求积分消耗，可与官方 `session_usage` 逐会话对账。
- **原生离线**：SwiftUI 原生实现，零遥测、零外部依赖（福利签到 / 派猫猫 / 积分查询按需联网调用官方接口）。

> **平台说明 Platform Note：本工具为 macOS 原生应用（SwiftUI + AppKit，打包为 `.app` / `.dmg`），暂无 Windows / Linux 版本。**

### 会话续聊（WorkBuddy）

左侧「对话」页会读取本机 `~/.workbuddy/workbuddy.db`，列出历史对话（可按标题 / 目录搜索，可按账号筛选）：

- **同机跨账号续聊**：选中对话 → 「迁移并继续」，把该对话迁移到当前登录账号后续聊，**不切换登录账号**。
- **安全机制**：写库前自动停止 WorkBuddy、checkpoint WAL、创建数据库备份（`~/.workbuddy/migrate_backups`，权限 `0600`，保留最近 5 份）；事务内只改所选对话，失败自动回滚。
- **跨电脑续聊**：任意对话可「导出存档」为 `.wbsession`（会话记录 + 对话正文 + 校验和）；在另一台电脑用「导入存档」还原到当前账号。冲突时**保留本机版本、不覆盖**。
- **终端续聊**：一键用 WorkBuddy 自带 CLI `codebuddy --resume` 在终端继续该对话。

> 本功能只读写本机数据，不联网、不上传对话内容。

### 快速开始

1. 在 [Releases](https://github.com/hwl513782273/SpaceMover/releases/latest) 下载对应系统的 DMG（见下方「macOS 版本选择」）。
2. 打开 DMG，把 `SpaceMover.app` 拖入「应用程序」。
3. 首次打开：右键 → 打开（或终端执行 `xattr -dr com.apple.quarantine /Applications/SpaceMover.app`）。
4. 打开 App → 探查空间 → 勾选目标空间 → 点「开始迁移」（或选已迁移空间点「批量迁回」）。

从源码构建（需 macOS 12+ 与 Swift 工具链）：

```
bash build.sh
```

打包 DMG（需 macOS 自带 `hdiutil`）：

```
bash make_dmg.sh
# 产物名遵循命名格式：12-SpaceMover-1.3.0-universal.dmg
```

### macOS 版本选择

- **Apple Silicon（M1 及更新）— 推荐**：下载 `12-SpaceMover-1.3.0-universal.dmg`（universal 双架构，同时支持 Intel）。
- **Intel Mac（含老系统）**：同样下载 `12-SpaceMover-1.3.0-universal.dmg`（universal 已含 x86_64）。

> 各档 DMG 均为 ad-hoc 签名、**未公证（notarized）**，首次打开请右键「打开」放行 Gatekeeper；源码零改动，同一套代码构建。

> 仓库「发行版 / Releases」的命名格式为：`支持最低版本-{软件英文名}-版本-架构`（如 `12-SpaceMover-1.3.0-universal.dmg`）。第一段数字为该包实际支持的最低 macOS 版本号。

### 支持的功能

| 类别 | 项目 | 说明 |
|------|------|------|
| 迁移 | 目录整体迁移 | 真实文件移至目标目录，原位置留软链，引用不断 |
| 迁移 | git 自动存档 | 迁移前对 git 仓库自动 commit 快照（可关），作后悔药 |
| 安全 | 引用扫描闸 | 检测源内自引用 / 外部绝对引用 / 相对跨目录引用，红黄灯预警 |
| 反迁移 | 单空间迁回 | 删软链 + 真实文件移回原处，恢复至迁移前状态 |
| 反迁移 | 批量迁回 | 多选 + 全选已迁移空间，批量迁回，单条失败不中断其余 |
| 浏览 | 空间探查 | 按大小 / 未迁移降序排序，列表可滚动 |
| 会话 | 历史对话浏览 | 读取本地 workbuddy.db，按标题 / 目录搜索、按账号筛选 |
| 会话 | 跨账号迁移续聊 | 只改元数据、事务保护、失败回滚、备份保留 5 份 |
| 福利 | 一键签到 / 派猫猫 | 逐账号自动推进状态机，真实提交写本地日志 |
| 统计 | Token / 积分用量 | 全量转录 jsonl 扫描（含子代理），增量缓存秒级重扫 |

### 差异化亮点

- 🔗 **软链保引用**：迁移后原路径变成软链，平台/工程引用无缝，不破坏任何相对或绝对路径。
- 🛡️ **引用安全闸**：迁移前先扫一遍引用风险，红黄灯预警，避免迁完才发现断链。
- ↩️ **一键迁回**：反迁移是迁移的精确逆操作，点一下就回到「从没迁移过」的状态。
- 📦 **批量省心**：多选 + 全选已迁移，批量迁回一次搞定，且自动禁用无关的安全闸扫描。
- ✅ **二次确认**：任何不可逆的文件移动都强制弹窗确认，防手滑。
- 🍎 **原生离线**：SwiftUI 原生，无后台上传、无遥测，纯本地运行。

### 已知限制

- **未公证**：DMG 为 ad-hoc 签名，未走 Apple 公证，首次打开需右键「打开」放行 Gatekeeper。
- **跨卷移动元数据**：极端情况下跨卷移动会让个别文件的创建时间有微小变化，内容结构不变。

## English

### Highlights

- **Symlink keeps references**: after moving, the original path becomes a symlink so platform/project references stay intact.
- **Reference-safety gate**: scans reference risks (self / absolute / relative cross-dir) before migrating, with red/yellow warnings.
- **One-click unmigrate**: the exact inverse of migration — restore a space to its pre-migration state.
- **Batch with peace of mind**: multi-select + "select all migrated", unmigrate in bulk; the unrelated safety gate is auto-disabled.
- **Confirmation required**: every irreversible file move is guarded by a confirmation dialog.
- **Session resume**: browse WorkBuddy history and "migrate & continue" across accounts; move sessions between Macs with `.wbsession` archives.
- **Account center**: enumerate all local WorkBuddy account snapshots; check-in / travel logs record real submissions (30 days / 500 entries).
- **Check-in & buddy travel**: per-account daily check-in and travel depart/claim driven by a state machine.
- **Token usage**: scans all transcript jsonl files (subagents included) with mmap + per-file incremental caching — seconds even on 1 GB+.
- **Credit usage**: same scan pipeline, per-request credit consumption, reconcilable with the official `session_usage` table.
- **Native & offline**: SwiftUI native, no background upload, no telemetry (benefits features call official APIs on demand).

> **Platform Note: this is a native macOS app (SwiftUI + AppKit, packaged as `.app` / `.dmg`). There is no Windows / Linux build.**

### Session resume (WorkBuddy)

The **对话 / Sessions** tab reads your local `~/.workbuddy/workbuddy.db` and lists history (searchable by title or directory, filterable by account):

- **Same-Mac, cross-account resume**: pick a conversation → "迁移并继续" migrates that single conversation to the currently signed-in account and continues it — **without switching the signed-in account**.
- **Safety**: stops WorkBuddy, checkpoints the WAL, and creates a full DB backup (`~/.workbuddy/migrate_backups`, mode `0600`, keeps the latest 5) before writing; the update runs in a transaction and rolls back on failure.
- **Cross-Mac resume**: export any conversation to a `.wbsession` archive (row + messages + checksum) and import it on the other Mac into the current account. Conflicts keep the local copy — **nothing is overwritten**.
- **Terminal resume**: continue a conversation in Terminal via WorkBuddy's own CLI `codebuddy --resume`.

> Local-only: no network access, no conversation content is uploaded.

### Quick start

1. Download the DMG for your system from [Releases](https://github.com/hwl513782273/SpaceMover/releases/latest) (see "Choose a macOS build" below).
2. Open the DMG and drag `SpaceMover.app` into "Applications".
3. First launch: right-click → Open (or run `xattr -dr com.apple.quarantine /Applications/SpaceMover.app`).
4. Open the app → explore spaces → select target spaces → click "开始迁移 / Migrate" (or select migrated spaces → "批量迁回 / Batch unmigrate").

Build from source (requires macOS 12+ and the Swift toolchain):

```
bash build.sh
```

Package the DMG (requires the built-in `hdiutil`):

```
bash make_dmg.sh
# output follows the naming format: 12-SpaceMover-1.3.0-universal.dmg
```

### Choose a macOS build

- **Apple Silicon (M1 and newer) — Recommended**: download `12-SpaceMover-1.3.0-universal.dmg` (universal, also supports Intel).
- **Intel Mac (including older systems)**: download `12-SpaceMover-1.3.0-universal.dmg` (universal already includes x86_64).

> All DMGs are ad-hoc signed and **not notarized**. Right-click → Open on first launch to pass Gatekeeper. Built from the same source with zero modification.

> Release naming format: `minimum-macOS-version-{软件英文名}-version-arch` (e.g. `12-SpaceMover-1.3.0-universal.dmg`).

### Supported features

| Category | Item | Description |
|----------|------|-------------|
| Migrate | Whole-directory move | Real files go to target dir, symlink left in place, references intact |
| Migrate | Auto git snapshot | Optional commit before migrating a git repo, as a safety net |
| Safety | Reference gate | Detects self / absolute / relative cross-dir references, red/yellow warnings |
| Unmigrate | Single space | Remove symlink + move files back, restoring pre-migration state |
| Unmigrate | Batch | Multi-select + select-all-migrated, fails on one don't block others |
| Browse | Space explorer | Sort by size / unmigrated, scrollable list |

### Why this tool

- 🔗 **Symlink keeps references**: the original path becomes a symlink, so nothing breaks.
- 🛡️ **Reference-safety gate**: scan risks before migrating, warn early.
- ↩️ **One-click unmigrate**: exact inverse of migration.
- 📦 **Batch made easy**: multi-select + select-all-migrated, auto-disables the unrelated gate.
- ✅ **Confirmation required**: irreversible moves are always confirmed.
- 🍎 **Native & offline**: SwiftUI, no upload, no telemetry.

### Known limitations

- **Not notarized**: ad-hoc signed DMGs need a right-click → Open on first launch.
- **Cross-volume metadata**: edge cases may shift a file's creation time slightly; content is unchanged.

## 隐私与安全 / Privacy and security

- 本工具**完全本地运行**，不会上传任何空间内容、路径或文件到外部服务器 / Local-only, no workspace content, paths, or files are ever uploaded.
- 迁移 / 反迁移仅操作你本机文件系统，过程在界面日志中完全透明可见 / Operations touch only your local disk and are fully visible in the on-screen log.
- 应用未公证（notarized），请仅从你信任的来源获取，并在首次打开时右键放行 / Not notarized — get it only from a trusted source and right-click → Open on first launch.

## 许可证 / License

> **MIT License** — 版权归 **banqiu** 所有（2026）。
>
> - 允许个人与商业免费使用、修改、再分发，须保留版权与许可声明。
> - 完整条款见 [LICENSE](https://github.com/hwl513782273/SpaceMover/blob/main/LICENSE)。

## 支持 / Support

SpaceMover 是一款免费开源工具，基于 MIT 许可发布，离线、无广告。如果你觉得好用，欢迎在 GitHub 上点个 Star，或反馈问题 / 提交 PR 帮它变得更好 —— 纯自愿。 SpaceMover is free, open-source, and ad-free. If it helps you, a GitHub Star or an issue/PR is warmly welcome — entirely optional.
