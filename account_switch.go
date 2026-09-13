package main

// account_switch.go — 账号登录身份切换（与 Mac 端 AccountSwitcher.swift + switchAccount 同规格）
//
// 背景：WorkBuddy 本地不维护多账号列表 —— 身份文件里恒为当前账号一项，
// 每次登录都会整份覆盖 workbuddy-desktop.info，旧文件改名成时间戳快照留在 auth 目录。
// 「切换账号」的唯一实现路径 = 用目标账号的一份完整身份文件替换当前身份文件。
//
// 安全约定（对齐 Mac 端）：
//  1. 替换前先把当前身份备份到 ~/.workbuddy/SpaceMover/auth_backups，可随时换回。
//  2. 替换前强校验目标身份文件 account.uid 必须等于目标账号、且含 accessToken。
//  3. 只用复制，不动原快照，保证可逆。
//  4. 切换前先停 WorkBuddy（taskkill），否则会被它覆盖回去。
//  5. 勾选的对话先做 user_id 迁移（备份 migrate_backups → 事务 UPDATE → 校验）。
//  6. 任意一步失败：身份已切则立刻恢复备份。

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const identityBackupDirName = "auth_backups"
const identityBackupKeep = 10

type SwitchIdentityInfo struct {
	UserID       string `json:"userID"`
	Nickname     string `json:"nickname"`
	SourceLabel  string `json:"sourceLabel"` // 「历史快照」/「SpaceMover 备份」
	FilePath     string `json:"filePath"`
	ModifiedAt   string `json:"modifiedAt"`
	TokenExpiry  string `json:"tokenExpiry"` // "2006年1月2日"，空 = 未知
	ModifiedMS   int64  `json:"modifiedMS"`
	HasToken     bool   `json:"hasToken"`
}

type SwitchResult struct {
	SwitchedTo     string   `json:"switchedTo"`
	Migrated       int      `json:"migrated"`
	AuthBackupPath string   `json:"authBackupPath"`
	DbBackupPath   string   `json:"dbBackupPath"`
	Relaunched     bool     `json:"relaunched"`
	Warnings       []string `json:"warnings"`
}

// authDirectory 登录身份文件所在目录（取第一个存在的候选文件的目录；都不存在时退回第一个候选的目录）
func authDirectory() string {
	candidates := authCandidates()
	for _, c := range candidates {
		if _, err := os.Stat(c); err == nil {
			return filepath.Dir(c)
		}
	}
	if len(candidates) > 0 {
		return filepath.Dir(candidates[0])
	}
	return ""
}

func currentAuthFile() string {
	for _, c := range authCandidates() {
		if _, err := os.Stat(c); err == nil {
			return c
		}
	}
	if len(authCandidates()) > 0 {
		return authCandidates()[0]
	}
	return ""
}

// readIdentityFile 读一份身份文件：uid / nickname / token 有效期
func readIdentityFile(path string) (uid, nickname string, expiryMS int64, hasToken bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return
	}
	var m map[string]interface{}
	if json.Unmarshal(data, &m) != nil {
		return
	}
	acc, _ := m["account"].(map[string]interface{})
	if acc == nil {
		return
	}
	uid, _ = acc["uid"].(string)
	nickname, _ = acc["nickname"].(string)
	if auth, ok := m["auth"].(map[string]interface{}); ok {
		if ms, ok := auth["expiresAt"].(float64); ok && ms > 0 {
			expiryMS = int64(ms)
		}
		if t, ok := auth["accessToken"].(string); ok && t != "" {
			hasToken = true
		}
	}
	return
}

// listSwitchIdentities 本机所有可用身份：uid → 最新一份（auth 快照优先于我们自己的备份取新）
func listSwitchIdentities() []SwitchIdentityInfo {
	type entry struct {
		info SwitchIdentityInfo
		ms   int64
	}
	result := map[string]entry{}

	consider := func(path, label string) {
		st, err := os.Stat(path)
		if err != nil || st.IsDir() {
			return
		}
		uid, nickname, expiryMS, hasToken := readIdentityFile(path)
		if uid == "" {
			return
		}
		info := SwitchIdentityInfo{
			UserID:      uid,
			Nickname:    nickname,
			SourceLabel: label,
			FilePath:    path,
			ModifiedMS:  st.ModTime().UnixMilli(),
			ModifiedAt:  fmtTime(st.ModTime().UnixMilli()),
			HasToken:    hasToken,
		}
		if expiryMS > 0 {
			info.TokenExpiry = time.UnixMilli(expiryMS).Format("2006年1月2日")
		}
		if old, ok := result[uid]; !ok || old.ms <= st.ModTime().UnixMilli() {
			result[uid] = entry{info: info, ms: st.ModTime().UnixMilli()}
		}
	}

	// 1) auth 目录里 WorkBuddy 自己留的历史快照（排除 AI 版，产品线不同）
	if dir := authDirectory(); dir != "" {
		if items, err := os.ReadDir(dir); err == nil {
			for _, it := range items {
				name := it.Name()
				if it.IsDir() || !strings.HasSuffix(name, ".info") ||
					!strings.HasPrefix(name, "workbuddy-desktop") || strings.Contains(name, "-ai") {
					continue
				}
				consider(filepath.Join(dir, name), "历史快照")
			}
		}
	}
	// 2) SpaceMover 自己的身份备份
	backupDir := filepath.Join(workBuddyRoot(), "SpaceMover", identityBackupDirName)
	if items, err := os.ReadDir(backupDir); err == nil {
		for _, it := range items {
			if !it.IsDir() && strings.HasSuffix(it.Name(), ".info") {
				consider(filepath.Join(backupDir, it.Name()), "SpaceMover 备份")
			}
		}
	}

	out := make([]SwitchIdentityInfo, 0, len(result))
	for _, e := range result {
		out = append(out, e.info)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].UserID < out[j].UserID })
	return out
}

// ListSwitchIdentities 暴露给前端：可用身份列表（账号页判断「切换」按钮是否可用）
func (a *App) ListSwitchIdentities() []SwitchIdentityInfo { return listSwitchIdentities() }

// workBuddyInstallPath 探测 WorkBuddy 安装路径（重启用）；找不到返回 ""
func workBuddyInstallPath() string {
	home, _ := os.UserHomeDir()
	local := os.Getenv("LOCALAPPDATA")
	if local == "" {
		local = filepath.Join(home, "AppData", "Local")
	}
	programFiles := os.Getenv("ProgramFiles")
	programFilesX86 := os.Getenv("ProgramFiles(x86)")
	candidates := []string{
		filepath.Join(local, "Programs", "WorkBuddy", "WorkBuddy.exe"),
		filepath.Join(local, "Programs", "workbuddy", "WorkBuddy.exe"),
		filepath.Join(programFiles, "WorkBuddy", "WorkBuddy.exe"),
		filepath.Join(programFilesX86, "WorkBuddy", "WorkBuddy.exe"),
	}
	for _, c := range candidates {
		if c == "" {
			continue
		}
		if _, err := os.Stat(c); err == nil {
			return c
		}
	}
	return ""
}

// stopWorkBuddy 先尝试正常关闭，3 秒后仍在则强杀
func stopWorkBuddy() error {
	if !workBuddyRunning() {
		return nil
	}
	_ = exec.Command("taskkill", "/IM", "WorkBuddy.exe").Run()
	for i := 0; i < 6; i++ {
		time.Sleep(500 * time.Millisecond)
		if !workBuddyRunning() {
			return nil
		}
	}
	_ = exec.Command("taskkill", "/F", "/IM", "WorkBuddy.exe").Run()
	time.Sleep(500 * time.Millisecond)
	if workBuddyRunning() {
		return fmt.Errorf("无法停止 WorkBuddy（可能有未保存内容弹窗），请手动退出后重试。")
	}
	return nil
}

// switchIdentityFile 用目标身份文件替换当前登录身份。返回备份路径。
func switchIdentityFile(targetPath, targetUID string) (string, error) {
	authFile := currentAuthFile()
	if authFile == "" {
		return "", fmt.Errorf("找不到当前登录身份文件。")
	}
	// 1) 校验目标身份：uid 匹配 + 有登录凭据
	uid, _, _, hasToken := readIdentityFile(targetPath)
	if uid != targetUID {
		return "", fmt.Errorf("目标账号的身份文件无效或与所选账号不匹配，已中止切换。")
	}
	if !hasToken {
		return "", fmt.Errorf("目标账号的身份文件里没有登录凭据，已中止切换。")
	}
	// 2) 备份当前身份
	backupDir := filepath.Join(workBuddyRoot(), "SpaceMover", identityBackupDirName)
	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		return "", fmt.Errorf("无法创建身份备份目录：%w", err)
	}
	var backupPath string
	if _, err := os.Stat(authFile); err == nil {
		curUID, _, _, _ := readIdentityFile(authFile)
		if curUID == "" {
			curUID = "unknown"
		}
		backupPath = filepath.Join(backupDir, fmt.Sprintf("identity-%s-%d.info", curUID, time.Now().UnixMilli()))
		if err := copyFile(authFile, backupPath); err != nil {
			return "", fmt.Errorf("无法备份当前登录身份：%w", err)
		}
	}
	// 3) 替换（写入同目录临时文件后改名；Windows 上先移走旧文件，已有备份可回滚）
	dir := filepath.Dir(authFile)
	tmp := filepath.Join(dir, ".spacemover-identity-"+fmt.Sprint(time.Now().UnixNano())+".info")
	cleanup := func() { os.Remove(tmp) }
	if err := copyFile(targetPath, tmp); err != nil {
		cleanup()
		return backupPath, fmt.Errorf("替换登录身份失败：%w", err)
	}
	if _, err := os.Stat(authFile); err == nil {
		if err := os.Remove(authFile); err != nil {
			cleanup()
			return backupPath, fmt.Errorf("替换登录身份失败：%w", err)
		}
	}
	if err := os.Rename(tmp, authFile); err != nil {
		cleanup()
		return backupPath, fmt.Errorf("替换登录身份失败：%w", err)
	}
	// 4) 复核
	checkUID, _, _, _ := readIdentityFile(authFile)
	if checkUID != targetUID {
		if backupPath != "" {
			if err := restoreIdentityFile(backupPath); err == nil {
				return backupPath, fmt.Errorf("切换后复核失败：登录身份不是目标账号，已自动恢复原身份。")
			}
			return backupPath, fmt.Errorf("切换后复核失败，且自动恢复失败，备份在：%s", backupPath)
		}
		return "", fmt.Errorf("切换后复核失败：登录身份不是目标账号。")
	}
	pruneIdentityBackups()
	return backupPath, nil
}

// restoreIdentityFile 用备份恢复登录身份（回滚用）
func restoreIdentityFile(backupPath string) error {
	if _, err := os.Stat(backupPath); err != nil {
		return fmt.Errorf("找不到身份备份：%s", backupPath)
	}
	authFile := currentAuthFile()
	if authFile == "" {
		return fmt.Errorf("找不到当前登录身份文件。")
	}
	dir := filepath.Dir(authFile)
	tmp := filepath.Join(dir, ".spacemover-restore-"+fmt.Sprint(time.Now().UnixNano())+".info")
	if err := copyFile(backupPath, tmp); err != nil {
		return err
	}
	defer os.Remove(tmp)
	if _, err := os.Stat(authFile); err == nil {
		if err := os.Remove(authFile); err != nil {
			return err
		}
	}
	return os.Rename(tmp, authFile)
}

func pruneIdentityBackups() {
	backupDir := filepath.Join(workBuddyRoot(), "SpaceMover", identityBackupDirName)
	entries, err := os.ReadDir(backupDir)
	if err != nil {
		return
	}
	type bi struct {
		name string
		ms   int64
	}
	var files []bi
	for _, it := range entries {
		if it.IsDir() || !strings.HasSuffix(it.Name(), ".info") {
			continue
		}
		if st, err := it.Info(); err == nil {
			files = append(files, bi{it.Name(), st.ModTime().UnixMilli()})
		}
	}
	if len(files) <= identityBackupKeep {
		return
	}
	sort.Slice(files, func(i, j int) bool { return files[i].ms > files[j].ms })
	for _, f := range files[identityBackupKeep:] {
		os.Remove(filepath.Join(backupDir, f.name))
	}
}

// reassignSessions 把勾选的对话从当前账号迁移到目标账号（备份 → 事务 → 校验）
func reassignSessions(sessionIDs []string, fromUID, toUID string) (int, string, error) {
	if len(sessionIDs) == 0 {
		return 0, "", nil
	}
	backupPath, err := backupDatabase()
	if err != nil {
		return 0, "", fmt.Errorf("迁移对话前备份失败，已中止：%w", err)
	}
	db, err := openDBWritable()
	if err != nil {
		return 0, backupPath, err
	}
	defer db.Close()
	tx, err := db.Begin()
	if err != nil {
		return 0, backupPath, err
	}
	defer tx.Rollback()
	moved := 0
	for _, id := range sessionIDs {
		res, err := tx.Exec("UPDATE sessions SET user_id = ? WHERE id = ? AND user_id = ?", toUID, id, fromUID)
		if err != nil {
			return moved, backupPath, fmt.Errorf("迁移对话失败（备份在 %s）：%w", backupPath, err)
		}
		n, _ := res.RowsAffected()
		moved += int(n)
	}
	if err := tx.Commit(); err != nil {
		return moved, backupPath, err
	}
	if err := checkpointWAL(db); err != nil {
		return moved, backupPath, err
	}
	return moved, backupPath, nil
}

// SwitchAccount 切换登录身份（+ 可选带走勾选对话）。与 Mac 端 switchAccount 同序：
// 校验 → 停 WorkBuddy → 迁移对话 → 切身份 → 重开 WorkBuddy；身份已切则失败自动回滚。
func (a *App) SwitchAccount(targetUID string, migrateIDs []string) (*SwitchResult, error) {
	sourceUID, sourceName, _, _ := readAuth()
	if sourceUID == "" {
		return nil, fmt.Errorf("读不到当前登录账号，无法切换。")
	}
	if targetUID == "" || targetUID == sourceUID {
		return nil, fmt.Errorf("目标账号无效。")
	}

	result := &SwitchResult{SwitchedTo: targetUID, Warnings: []string{}}

	// 0) 先确认本机有目标身份（避免停完 WorkBuddy 才发现切不了）
	identities := listSwitchIdentities()
	identity, ok := func() (SwitchIdentityInfo, bool) {
		for _, it := range identities {
			if it.UserID == targetUID {
				return it, true
			}
		}
		return SwitchIdentityInfo{}, false
	}()
	if !ok {
		return nil, fmt.Errorf("本机没有该账号的登录身份，无法切换。")
	}
	if !identity.HasToken {
		return nil, fmt.Errorf("该身份文件里没有登录凭据（可能已过期被覆盖），无法切换。")
	}

	// 1) 停 WorkBuddy
	if err := stopWorkBuddy(); err != nil {
		return nil, err
	}

	// 2) 迁移勾选对话（user_id 改写）
	authSwitched := false
	if len(migrateIDs) > 0 {
		moved, dbBackup, err := reassignSessions(migrateIDs, sourceUID, targetUID)
		result.DbBackupPath = dbBackup
		result.Migrated = moved
		if err != nil {
			return nil, err
		}
		if moved < len(migrateIDs) {
			result.Warnings = append(result.Warnings,
				fmt.Sprintf("有 %d 个对话未找到或不属于当前账号，未迁移。", len(migrateIDs)-moved))
		}
	}

	// 3) 切换登录身份
	backupPath, err := switchIdentityFile(identity.FilePath, targetUID)
	result.AuthBackupPath = backupPath
	if err != nil {
		if authSwitched {
			if restoreErr := restoreIdentityFile(backupPath); restoreErr == nil {
				return result, fmt.Errorf("%w（登录身份已恢复为原账号。）", err)
			}
		}
		return result, err
	}
	authSwitched = true
	_ = sourceName

	// 4) 重新打开 WorkBuddy
	if exe := workBuddyInstallPath(); exe != "" {
		if err := exec.Command("cmd", "/C", "start", "", exe).Start(); err != nil {
			result.Warnings = append(result.Warnings, "已切换，但自动打开 WorkBuddy 失败，请手动启动。")
		} else {
			result.Relaunched = true
		}
	} else {
		result.Warnings = append(result.Warnings, "未找到 WorkBuddy 安装路径，请手动打开 WorkBuddy 完成登录刷新。")
	}

	return result, nil
}
