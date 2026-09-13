package main

// transfer.go — 会话转移（.wbsession v1）：导出 / 预检 / cwd 映射自动猜 / 冲突裁决 / 执行。
// 与 Mac 版 SessionArchive.swift 完全对称；包格式两端通用（ditto zip ↔ archive/zip）。
// 拍板规则（2026-09-14）：user_id 一律改写为本机当前账号；冲突不静默，逐条裁决；
// 覆盖前本机旧正文改名 .bak-<ts> 保留；执行前 WorkBuddy 运行中则拒绝；写库前先备份。

import (
	"archive/zip"
	"database/sql"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	wruntime "github.com/wailsapp/wails/v2/pkg/runtime"
)

const archiveFormatTag = "SpaceMoverSession"

// ---------- 包格式（与 Mac 端 Swift Codable 输出逐字段对齐） ----------

// RowValue 对应 Swift enum RowValue: {"integer":{"_0":N}} / {"text":{"_0":"s"}} /
// {"real":{"_0":1.5}} / {"blob":{"_0":"base64"}} / {"null":{}}
type RowValue struct {
	Null    *nullPayload `json:"null,omitempty"`
	Integer *intPayload  `json:"integer,omitempty"`
	Real    *realPayload `json:"real,omitempty"`
	Text    *textPayload `json:"text,omitempty"`
	Blob    *blobPayload `json:"blob,omitempty"`
}

type nullPayload struct{}
type intPayload struct {
	V int64 `json:"_0"`
}
type realPayload struct {
	V float64 `json:"_0"`
}
type textPayload struct {
	V string `json:"_0"`
}
type blobPayload struct {
	V string `json:"_0"`
}

func rowNull() RowValue   { return RowValue{Null: &nullPayload{}} }
func rowInt(v int64) RowValue {
	return RowValue{Integer: &intPayload{V: v}}
}
func rowReal(v float64) RowValue { return RowValue{Real: &realPayload{V: v}} }
func rowText(v string) RowValue {
	return RowValue{Text: &textPayload{V: v}}
}
func rowBlob(b64 string) RowValue { return RowValue{Blob: &blobPayload{V: b64}} }

func (rv RowValue) isNull() bool {
	return rv.Null != nil && rv.Integer == nil && rv.Real == nil && rv.Text == nil && rv.Blob == nil
}

func (rv RowValue) textString() string {
	if rv.Text != nil {
		return rv.Text.V
	}
	return ""
}

func (rv RowValue) intMillis() int64 {
	if rv.Integer != nil {
		return rv.Integer.V
	}
	return 0
}

// toSQL 把 RowValue 转回 sqlite 绑定值
func (rv RowValue) toSQL() interface{} {
	switch {
	case rv.Integer != nil:
		return rv.Integer.V
	case rv.Real != nil:
		return rv.Real.V
	case rv.Text != nil:
		return rv.Text.V
	case rv.Blob != nil:
		if b, err := base64.StdEncoding.DecodeString(rv.Blob.V); err == nil {
			return b
		}
		return []byte{}
	case rv.Null != nil:
		return nil
	}
	return nil
}

// fromSQL 把 sqlite 扫描值转成 RowValue
func fromSQL(v interface{}) RowValue {
	switch t := v.(type) {
	case nil:
		return rowNull()
	case int64:
		return rowInt(t)
	case float64:
		return rowReal(t)
	case []byte:
		// modernc 对 BLOB 列返回 []byte；TEXT 列返回 string
		return rowBlob(base64.StdEncoding.EncodeToString(t))
	case string:
		return rowText(t)
	}
	return rowNull()
}

type ArchiveEntry struct {
	SessionID            string  `json:"sessionID"`
	Title                string  `json:"title"`
	WorkingDirectory     string  `json:"workingDirectory"`
	SourceUserID         string  `json:"sourceUserID"`
	MessagesRelativePath *string `json:"messagesRelativePath"`
	MessagesSHA256       *string `json:"messagesSHA256"`
	MessagesBytes        *int64  `json:"messagesBytes"`
}

type ArchiveIndex struct {
	Format       string            `json:"format"`
	Version      int               `json:"version"`
	ExportedAt   string            `json:"exportedAt"`
	AppVersion   string            `json:"appVersion"`
	Platform     *string           `json:"platform"`
	CwdPrefixMap map[string]string `json:"cwdPrefixMap"`
	Entries      []ArchiveEntry    `json:"entries"`
}

type ExportedRows struct {
	CapturedAt string                       `json:"capturedAt"`
	Sessions   map[string]map[string]RowValue `json:"sessions"`
}

// ---------- 前端可见类型 ----------

type TransferPreviewItem struct {
	ID                 string `json:"id"`
	Title              string `json:"title"`
	Cwd                string `json:"cwd"`
	Kind               string `json:"kind"` // "new" | "conflict"
	IncomingUpdatedAt  string `json:"incomingUpdatedAt"`
	LocalUpdatedAt     string `json:"localUpdatedAt"`
	LocalTitle         string `json:"localTitle"`
	SuggestUseIncoming bool   `json:"suggestUseIncoming"`
	HasMessages        bool   `json:"hasMessages"`
	MessagesBytes      int64  `json:"messagesBytes"`
}

type TransferPreviewResult struct {
	Items            []TransferPreviewItem `json:"items"`
	SourceCwds       []string              `json:"sourceCwds"`
	SuggestedMapping map[string]string     `json:"suggestedMapping"`
	NewCount         int                   `json:"newCount"`
	ConflictCount    int                   `json:"conflictCount"`
	AutoGuessed      int                   `json:"autoGuessed"`
	ExportedAt       string                `json:"exportedAt"`
	Platform         string                `json:"platform"`
	AppVersion       string                `json:"appVersion"`
}

type TransferExecuteResult struct {
	InsertedRows       int      `json:"insertedRows"`
	ReplacedRows       int      `json:"replacedRows"`
	KeptLocalRows      int      `json:"keptLocalRows"`
	MessagesCopied     int      `json:"messagesCopied"`
	MessagesKeptLocal  int      `json:"messagesKeptLocal"`
	MessagesBackedUp   int      `json:"messagesBackedUp"`
	UnmappedCount      int      `json:"unmappedCount"`
	SkippedByUser      int      `json:"skippedByUser"`
	BackupPath         string   `json:"backupPath"`
	Warnings           []string `json:"warnings"`
}

type TransferExportResult struct {
	Path  string `json:"path"`
	Count int    `json:"count"`
}

// ---------- 统一 slug / cwd 映射（与 Mac 端同一实现） ----------

// SlugName：\ 和 / 都当分隔符，去掉开头分隔符后把其余 / 换成 -。
// 例：/Users/x/项目 → Users-x-项目；C:\Users\x\项目 → C:-Users-x-项目
func SlugName(from string) string {
	s := strings.ReplaceAll(from, "\\", "/")
	for strings.HasPrefix(s, "/") {
		s = strings.TrimPrefix(s, "/")
	}
	return strings.ReplaceAll(s, "/", "-")
}

// MappedCwd：先整 cwd 精确命中，再最长前缀命中（值 + 剩余后缀）；都没有返回原值。
func MappedCwd(cwd string, mapping map[string]string) string {
	if v, ok := mapping[cwd]; ok && v != "" {
		return v
	}
	bestK, bestV := "", ""
	for k, v := range mapping {
		if k == "" || k == cwd || v == "" {
			continue
		}
		if strings.HasPrefix(cwd, k) && len(k) > len(bestK) {
			bestK, bestV = k, v
		}
	}
	if bestK != "" {
		return bestV + strings.TrimPrefix(cwd, bestK)
	}
	return cwd
}

// autoGuessMapping：取源 cwd 最后一段项目名（空格换 -），在本机 projects 目录里找同后缀的 slug。
func autoGuessMapping(sourceCwds []string) map[string]string {
	localSlugs := []string{}
	if entries, err := os.ReadDir(projectsPath()); err == nil {
		for _, e := range entries {
			if e.IsDir() {
				localSlugs = append(localSlugs, e.Name())
			}
		}
	}
	out := map[string]string{}
	for _, cwd := range sourceCwds {
		parts := strings.FieldsFunc(cwd, func(r rune) bool { return r == '/' || r == '\\' })
		if len(parts) == 0 {
			continue
		}
		key := strings.ReplaceAll(parts[len(parts)-1], " ", "-")
		key = strings.ToLower(key)
		if key == "" {
			continue
		}
		for _, slug := range localSlugs {
			if strings.HasSuffix(strings.ToLower(slug), key) {
				out[cwd] = slug
				break
			}
		}
	}
	return out
}

// ---------- 导出 ----------

const archiveAppVersion = "1.3.0"

func safeFileName(name string) string {
	invalid := "\\/:*?\"<>|\n\r\t"
	cleaned := name
	for _, c := range invalid {
		cleaned = strings.ReplaceAll(cleaned, string(c), "_")
	}
	cleaned = strings.TrimSpace(cleaned)
	if cleaned == "" {
		return "session"
	}
	r := []rune(cleaned)
	if len(r) > 60 {
		r = r[:60]
	}
	return string(r)
}

// TransferDefaultExportName 导出默认文件名：<昵称>-<时间戳>.wbsession
func (a *App) TransferDefaultExportName() string {
	_, name, _, _ := readAuth()
	if name == "" {
		name = "账号"
	}
	return safeFileName(name) + "-" + time.Now().Format("20060102-150405") + ".wbsession"
}

// TransferPickExportFile 弹出保存对话框
func (a *App) TransferPickExportFile(defaultName string) (string, error) {
	path, err := wruntime.SaveFileDialog(a.ctx, wruntime.SaveDialogOptions{
		DefaultFilename: defaultName,
		Filters: []wruntime.FileFilter{
			{DisplayName: "WorkBuddy 会话存档 (*.wbsession)", Pattern: "*.wbsession"},
		},
	})
	if err != nil {
		return "", err
	}
	return path, nil // 用户取消时返回 ""
}

// TransferExport 把指定会话导出为 .wbsession 存档
func (a *App) TransferExport(sessionIDs []string, outputPath string) (*TransferExportResult, error) {
	if len(sessionIDs) == 0 {
		return nil, fmt.Errorf("没有选中任何会话。")
	}
	if strings.TrimSpace(outputPath) == "" {
		return nil, fmt.Errorf("没有指定导出路径。")
	}

	db, err := openDB()
	if err != nil {
		return nil, err
	}
	defer db.Close()

	staging, err := os.MkdirTemp("", "spacemover-export-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(staging)
	if err := os.MkdirAll(filepath.Join(staging, "messages"), 0o755); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(staging, "rows"), 0o755); err != nil {
		return nil, err
	}

	exportedRows := map[string]map[string]RowValue{}
	entries := []ArchiveEntry{}

	for _, id := range sessionIDs {
		row, err := readRawRow(db, id)
		if err != nil {
			return nil, err
		}
		if row == nil {
			return nil, fmt.Errorf("找不到会话 %s。", id)
		}
		exportedRows[id] = row

		title := "未命名对话"
		if t := row["title"].textString(); t != "" {
			title = t
		}
		if t := row["custom_title"].textString(); t != "" {
			title = t
		}
		cwd := row["cwd"].textString()
		entry := ArchiveEntry{
			SessionID:        id,
			Title:            title,
			WorkingDirectory: cwd,
			SourceUserID:     row["user_id"].textString(),
		}

		// 正文：在 projects 下递归找 <id>.jsonl
		if src := locateMessagesFile(id); src != "" {
			dst := filepath.Join(staging, "messages", id+".jsonl")
			if err := copyFile(src, dst); err != nil {
				return nil, fmt.Errorf("复制正文失败：%w", err)
			}
			if sum, size, err := fileSHA256(dst); err == nil {
				hex := fmt.Sprintf("%x", sum)
				sz := size
				entry.MessagesSHA256 = &hex
				entry.MessagesBytes = &sz
			}
			rel := relativeToWorkBuddy(src)
			entry.MessagesRelativePath = &rel
		}
		entries = append(entries, entry)
	}

	// rows/sessions.json
	rowsWrapper := ExportedRows{
		CapturedAt: time.Now().UTC().Format("2006-01-02T15:04:05Z"),
		Sessions:   exportedRows,
	}
	if err := writePrettyJSON(filepath.Join(staging, "rows", "sessions.json"), rowsWrapper); err != nil {
		return nil, err
	}

	// manifest.json
	plat := "Windows"
	idx := ArchiveIndex{
		Format:     archiveFormatTag,
		Version:    1,
		ExportedAt: time.Now().UTC().Format("2006-01-02T15:04:05Z"),
		AppVersion: archiveAppVersion,
		Platform:   &plat,
		Entries:    entries,
	}
	if err := writePrettyJSON(filepath.Join(staging, "manifest.json"), idx); err != nil {
		return nil, err
	}

	// 打包成 zip（Mac 端 ditto -x -k 可直接解开）
	if err := zipDirectory(staging, outputPath); err != nil {
		return nil, err
	}
	return &TransferExportResult{Path: outputPath, Count: len(sessionIDs)}, nil
}

// ---------- 预检 ----------

// TransferPickArchive 弹出选择对话框
func (a *App) TransferPickArchive() (string, error) {
	path, err := wruntime.OpenFileDialog(a.ctx, wruntime.OpenDialogOptions{
		Filters: []wruntime.FileFilter{
			{DisplayName: "WorkBuddy 会话存档 (*.wbsession)", Pattern: "*.wbsession"},
		},
	})
	if err != nil {
		return "", err
	}
	return path, nil
}

// TransferPreview 解包 + 与本机比对，产出预检报告（不写库、不改 projects 正文）
func (a *App) TransferPreview(archivePath string) (*TransferPreviewResult, error) {
	if a.transferStaging != "" {
		os.RemoveAll(a.transferStaging)
		a.transferStaging = ""
	}
	staging, err := os.MkdirTemp("", "spacemover-transfer-*")
	if err != nil {
		return nil, err
	}
	if err := unzipArchive(archivePath, staging); err != nil {
		os.RemoveAll(staging)
		return nil, err
	}

	indexBytes, err := os.ReadFile(filepath.Join(staging, "manifest.json"))
	if err != nil {
		os.RemoveAll(staging)
		return nil, fmt.Errorf("缺少或无法解析 manifest.json。")
	}
	var index ArchiveIndex
	if err := json.Unmarshal(indexBytes, &index); err != nil {
		os.RemoveAll(staging)
		return nil, fmt.Errorf("缺少或无法解析 manifest.json。")
	}
	if index.Format != archiveFormatTag {
		os.RemoveAll(staging)
		return nil, fmt.Errorf("存档格式不匹配（%s）。", index.Format)
	}

	rowsByID := map[string]map[string]RowValue{}
	if rb, err := os.ReadFile(filepath.Join(staging, "rows", "sessions.json")); err == nil {
		var wrapper ExportedRows
		if json.Unmarshal(rb, &wrapper) == nil {
			rowsByID = wrapper.Sessions
		}
	}

	// 本机会话（含回收站），比对用
	localByID := map[string]localSessionInfo{}
	if db, err := openDB(); err == nil {
		loadLocalSessions(db, localByID)
		db.Close()
	}

	sourceCwds := []string{}
	seen := map[string]bool{}
	for _, entry := range index.Entries {
		if entry.WorkingDirectory != "" && !seen[entry.WorkingDirectory] {
			seen[entry.WorkingDirectory] = true
			sourceCwds = append(sourceCwds, entry.WorkingDirectory)
		}
	}

	items := []TransferPreviewItem{}
	newCount, conflictCount := 0, 0
	for _, entry := range index.Entries {
		incomingMs := int64(0)
		if row, ok := rowsByID[entry.SessionID]; ok {
			incomingMs = row["updated_at"].intMillis()
		}
		item := TransferPreviewItem{
			ID:            entry.SessionID,
			Title:         entry.Title,
			Cwd:           entry.WorkingDirectory,
			IncomingUpdatedAt: fmtTime(incomingMs),
			HasMessages:   entry.MessagesRelativePath != nil,
		}
		if entry.MessagesBytes != nil {
			item.MessagesBytes = *entry.MessagesBytes
		}
		if local, ok := localByID[entry.SessionID]; ok {
			item.Kind = "conflict"
			item.LocalUpdatedAt = local.updatedAtDisplay
			item.LocalTitle = local.title
			if incomingMs == 0 {
				item.SuggestUseIncoming = false
			} else {
				item.SuggestUseIncoming = incomingMs > local.updatedAtMs
			}
			conflictCount++
		} else {
			item.Kind = "new"
			item.SuggestUseIncoming = incomingMs != 0
			newCount++
		}
		items = append(items, item)
	}

	suggested := autoGuessMapping(sourceCwds)
	a.transferStaging = staging
	a.transferIndex = &index
	a.transferRows = rowsByID

	platform := ""
	if index.Platform != nil {
		platform = *index.Platform
	}
	return &TransferPreviewResult{
		Items:            items,
		SourceCwds:       sourceCwds,
		SuggestedMapping: suggested,
		NewCount:         newCount,
		ConflictCount:    conflictCount,
		AutoGuessed:      len(suggested),
		ExportedAt:       index.ExportedAt,
		Platform:         platform,
		AppVersion:       index.AppVersion,
	}, nil
}

func (a *App) TransferCancelPreview() {
	if a.transferStaging != "" {
		os.RemoveAll(a.transferStaging)
	}
	a.transferStaging = ""
	a.transferIndex = nil
	a.transferRows = nil
}

// ---------- 执行 ----------

func (a *App) TransferExecute(mapping map[string]string, choices map[string]bool) (*TransferExecuteResult, error) {
	if a.transferIndex == nil || a.transferStaging == "" {
		return nil, fmt.Errorf("请先选择 .wbsession 包完成预检。")
	}
	if workBuddyRunning() {
		return nil, fmt.Errorf("检测到 WorkBuddy 正在运行 —— 请先退出 WorkBuddy 再执行导入（避免数据库写入冲突）。")
	}
	targetUID, _, _, _ := readAuth()
	if targetUID == "" {
		return nil, fmt.Errorf("读不到当前登录的 WorkBuddy 账号，无法确定 user_id。")
	}

	index := a.transferIndex
	rowsByID := a.transferRows
	warnings := []string{}

	// 0) 备份数据库
	backupPath, err := backupDatabase()
	if err != nil {
		return nil, fmt.Errorf("导入前备份失败，已中止：%w", err)
	}

	// 1) 正文：映射后 cwd → slug → projects/<slug>/<id>.jsonl
	messagesCopied, messagesKeptLocal, messagesBackedUp, unmappedCount, skippedByUser := 0, 0, 0, 0, 0
	for _, entry := range index.Entries {
		if choices[entry.SessionID] == false {
			skippedByUser++
			continue
		}
		mapped := MappedCwd(entry.WorkingDirectory, mapping)
		if _, ok := mapping[entry.WorkingDirectory]; mapped == entry.WorkingDirectory && !ok {
			unmappedCount++
		}
		slug := SlugName(mapped)
		src := filepath.Join(a.transferStaging, "messages", entry.SessionID+".jsonl")
		if _, err := os.Stat(src); err != nil {
			warnings = append(warnings, fmt.Sprintf("「%s」包内没有对话正文，只导入会话条目。", entry.Title))
			continue
		}
		if entry.MessagesSHA256 != nil {
			if sum, _, err := fileSHA256(src); err == nil && fmt.Sprintf("%x", sum) != *entry.MessagesSHA256 {
				warnings = append(warnings, fmt.Sprintf("「%s」正文校验和不一致（可能被修改）。", entry.Title))
			}
		}
		destDir := filepath.Join(projectsPath(), slug)
		if err := os.MkdirAll(destDir, 0o755); err != nil {
			return nil, fmt.Errorf("创建目录失败：%w", err)
		}
		dest := filepath.Join(destDir, entry.SessionID+".jsonl")
		if _, err := os.Stat(dest); err == nil {
			if choices[entry.SessionID] {
				// 覆盖前把本机旧正文改名保留，绝不直接删
				bak := dest + ".bak-" + fmt.Sprint(time.Now().Unix())
				if err := os.Rename(dest, bak); err == nil {
					messagesBackedUp++
				}
				if err := copyFile(src, dest); err != nil {
					return nil, fmt.Errorf("写入正文失败：%w", err)
				}
				messagesCopied++
			} else {
				messagesKeptLocal++
			}
		} else {
			if err := copyFile(src, dest); err != nil {
				return nil, fmt.Errorf("写入正文失败：%w", err)
			}
			messagesCopied++
		}
	}

	// 2) 会话行：新增插入；冲突按裁决 upsert / 保留本机。user_id 一律改写为目标账号。
	db, err := openDBWritable()
	if err != nil {
		return nil, err
	}
	defer db.Close()

	columns, err := columnNames(db)
	if err != nil {
		return nil, err
	}
	colSet := map[string]bool{}
	for _, c := range columns {
		colSet[c] = true
	}

	var toInsert, toReplace []map[string]RowValue
	keptLocalRows := 0
	// 以本机实时状态判定冲突（预检后本机可能变化）：本机已有 = 冲突，走裁决
	existingIDs := map[string]bool{}
	if rows, err := db.Query("SELECT id FROM sessions"); err == nil {
		for rows.Next() {
			var id string
			if rows.Scan(&id) == nil {
				existingIDs[id] = true
			}
		}
		rows.Close()
	}

	for _, entry := range index.Entries {
		row, ok := rowsByID[entry.SessionID]
		if !ok {
			warnings = append(warnings, fmt.Sprintf("「%s」缺少会话行，已跳过。", entry.Title))
			continue
		}
		full := map[string]RowValue{}
		for _, c := range columns {
			if v, ok := row[c]; ok {
				full[c] = v
			} else {
				full[c] = rowNull()
			}
		}
		if colSet["user_id"] {
			full["user_id"] = rowText(targetUID)
		}
		if existingIDs[entry.SessionID] {
			if choices[entry.SessionID] {
				toReplace = append(toReplace, full)
			} else {
				keptLocalRows++
			}
		} else {
			toInsert = append(toInsert, full)
		}
	}

	inserted, err := insertRows(db, toInsert, columns)
	if err != nil {
		return nil, fmt.Errorf("写入会话行失败（备份在 %s）：%w", backupPath, err)
	}
	replaced, err := upsertRows(db, toReplace, columns)
	if err != nil {
		return nil, fmt.Errorf("覆盖会话行失败（备份在 %s）：%w", backupPath, err)
	}
	if inserted < len(toInsert) {
		warnings = append(warnings, fmt.Sprintf("有 %d 条在执行途中新出现，未重复插入。", len(toInsert)-inserted))
	}

	if err := checkpointWAL(db); err != nil {
		warnings = append(warnings, "WAL checkpoint 失败："+err.Error())
	}

	a.TransferCancelPreview()
	return &TransferExecuteResult{
		InsertedRows:      inserted,
		ReplacedRows:      replaced,
		KeptLocalRows:     keptLocalRows,
		MessagesCopied:    messagesCopied,
		MessagesKeptLocal: messagesKeptLocal,
		MessagesBackedUp:  messagesBackedUp,
		UnmappedCount:     unmappedCount,
		SkippedByUser:     skippedByUser,
		BackupPath:        backupPath,
		Warnings:          warnings,
	}, nil
}

// IsWorkBuddyRunning 暴露给前端做执行前提醒
func (a *App) IsWorkBuddyRunning() bool { return workBuddyRunning() }

// ---------- 内部工具 ----------

type localSessionInfo struct {
	updatedAtMs      int64
	updatedAtDisplay string
	title            string
}

func loadLocalSessions(db *sql.DB, out map[string]localSessionInfo) {
	q := `SELECT id, COALESCE(custom_title, title, '未命名对话'),
		COALESCE(last_activity_at, updated_at, created_at, 0) FROM sessions`
	rows, err := db.Query(q)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var title string
		var last interface{}
		if err := rows.Scan(&id, &title, &last); err != nil {
			continue
		}
		ms := toMillis(last)
		out[id] = localSessionInfo{
			updatedAtMs:      ms,
			updatedAtDisplay: fmtTime(ms),
			title:            title,
		}
	}
}

func toMillis(v interface{}) int64 {
	switch t := v.(type) {
	case int64:
		return t
	case float64:
		return int64(t)
	}
	return 0
}

// readRawRow 读一条会话的完整原始行（全部列）
func readRawRow(db *sql.DB, sessionID string) (map[string]RowValue, error) {
	cols, err := columnNames(db)
	if err != nil {
		return nil, err
	}
	quoted := make([]string, len(cols))
	for i, c := range cols {
		quoted[i] = "\"" + c + "\""
	}
	rows, err := db.Query("SELECT "+strings.Join(quoted, ", ")+" FROM sessions WHERE id = ?", sessionID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	if !rows.Next() {
		return nil, nil
	}
	vals := make([]interface{}, len(cols))
	ptrs := make([]interface{}, len(cols))
	for i := range vals {
		ptrs[i] = &vals[i]
	}
	if err := rows.Scan(ptrs...); err != nil {
		return nil, err
	}
	out := map[string]RowValue{}
	for i, c := range cols {
		out[c] = fromSQL(vals[i])
	}
	return out, nil
}

func columnNames(db *sql.DB) ([]string, error) {
	rows, err := db.Query("PRAGMA table_info(sessions)")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var cid int64
		var name, ctype string
		var notnull int64
		var dflt interface{}
		var pk int64
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err == nil {
			out = append(out, name)
		}
	}
	return out, nil
}

func insertRows(db *sql.DB, rows []map[string]RowValue, columns []string) (int, error) {
	if len(rows) == 0 {
		return 0, nil
	}
	existing := map[string]bool{}
	if r, err := db.Query("SELECT id FROM sessions"); err == nil {
		for r.Next() {
			var id string
			if r.Scan(&id) == nil {
				existing[id] = true
			}
		}
		r.Close()
	}
	tx, err := db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	placeholders := strings.TrimSuffix(strings.Repeat("?, ", len(columns)), ", ")
	colSQL := make([]string, len(columns))
	for i, c := range columns {
		colSQL[i] = "\"" + c + "\""
	}
	stmt, err := tx.Prepare("INSERT INTO sessions (" + strings.Join(colSQL, ", ") + ") VALUES (" + placeholders + ")")
	if err != nil {
		return 0, err
	}
	defer stmt.Close()
	inserted := 0
	for _, row := range rows {
		idv, ok := row["id"]
		if !ok || idv.textString() == "" {
			continue
		}
		if existing[idv.textString()] {
			continue
		}
		args := make([]interface{}, len(columns))
		for i, c := range columns {
			args[i] = row[c].toSQL()
		}
		if _, err := stmt.Exec(args...); err != nil {
			return inserted, err
		}
		inserted++
	}
	return inserted, tx.Commit()
}

func upsertRows(db *sql.DB, rows []map[string]RowValue, columns []string) (int, error) {
	if len(rows) == 0 {
		return 0, nil
	}
	tx, err := db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	placeholders := strings.TrimSuffix(strings.Repeat("?, ", len(columns)), ", ")
	colSQL := make([]string, len(columns))
	for i, c := range columns {
		colSQL[i] = "\"" + c + "\""
	}
	stmt, err := tx.Prepare("INSERT OR REPLACE INTO sessions (" + strings.Join(colSQL, ", ") + ") VALUES (" + placeholders + ")")
	if err != nil {
		return 0, err
	}
	defer stmt.Close()
	count := 0
	for _, row := range rows {
		args := make([]interface{}, len(columns))
		for i, c := range columns {
			args[i] = row[c].toSQL()
		}
		if _, err := stmt.Exec(args...); err != nil {
			return count, err
		}
		count++
	}
	return count, tx.Commit()
}

func openDBWritable() (*sql.DB, error) {
	p := databasePath()
	if _, err := os.Stat(p); err != nil {
		return nil, fmt.Errorf("找不到会话数据库：%s", p)
	}
	db, err := sql.Open("sqlite", "file:"+p+"?_pragma=busy_timeout(5000)&_pragma=journal_mode(wal)")
	if err != nil {
		return nil, err
	}
	return db, nil
}

func checkpointWAL(db *sql.DB) error {
	_, err := db.Exec("PRAGMA wal_checkpoint(TRUNCATE)")
	return err
}

// backupDatabase 备份 workbuddy.db（含 -wal/-shm）到 ~/.workbuddy/migrate_backups，保留最近 5 份
func backupDatabase() (string, error) {
	dbPath := databasePath()
	backupDir := filepath.Join(workBuddyRoot(), "migrate_backups")
	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		return "", err
	}
	name := fmt.Sprintf("workbuddy-backup-%d.db", time.Now().Unix())
	dst := filepath.Join(backupDir, name)
	if err := copyFile(dbPath, dst); err != nil {
		return "", err
	}
	os.Chmod(dst, 0o600)
	for _, suffix := range []string{"-wal", "-shm"} {
		if _, err := os.Stat(dbPath + suffix); err == nil {
			copyFile(dbPath+suffix, dst+suffix)
			os.Chmod(dst+suffix, 0o600)
		}
	}
	// 只留 5 份
	entries, _ := os.ReadDir(backupDir)
	var backups []string
	for _, e := range entries {
		if !e.IsDir() && strings.HasPrefix(e.Name(), "workbuddy-backup-") && strings.HasSuffix(e.Name(), ".db") {
			backups = append(backups, e.Name())
		}
	}
	if len(backups) > 5 {
		sort.Strings(backups)
		for _, old := range backups[:len(backups)-5] {
			os.Remove(filepath.Join(backupDir, old))
			os.Remove(filepath.Join(backupDir, old+"-wal"))
			os.Remove(filepath.Join(backupDir, old+"-shm"))
		}
	}
	return dst, nil
}

// locateMessagesFile 在 ~/.workbuddy/projects 下递归找 <sessionID>.jsonl
func locateMessagesFile(sessionID string) string {
	root := projectsPath()
	target := sessionID + ".jsonl"
	found := ""
	filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || found != "" {
			return fs.SkipDir
		}
		if !d.IsDir() && d.Name() == target {
			found = path
			return fs.SkipDir
		}
		return nil
	})
	return found
}

func relativeToWorkBuddy(path string) string {
	root := workBuddyRoot()
	norm := filepath.ToSlash(path)
	rootNorm := filepath.ToSlash(root)
	if strings.HasPrefix(norm, rootNorm+"/") {
		return norm[len(rootNorm)+1:]
	}
	return norm
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	defer out.Close()
	if _, err := io.Copy(out, in); err != nil {
		return err
	}
	return out.Sync()
}

func fileSHA256(path string) ([]byte, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, 0, err
	}
	defer f.Close()
	h := sha256.New()
	size, err := io.Copy(h, f)
	if err != nil {
		return nil, 0, err
	}
	return h.Sum(nil), size, nil
}

func writePrettyJSON(path string, v interface{}) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

// zipDirectory 把 staging 目录打包为 zip（manifest.json / rows/... / messages/...）
func zipDirectory(srcDir, outputPath string) error {
	out, err := os.Create(outputPath)
	if err != nil {
		return err
	}
	defer out.Close()
	w := zip.NewWriter(out)
	err = filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		zf, err := w.Create(filepath.ToSlash(rel))
		if err != nil {
			return err
		}
		in, err := os.Open(path)
		if err != nil {
			return err
		}
		defer in.Close()
		_, err = io.Copy(zf, in)
		return err
	})
	if err != nil {
		return err
	}
	return w.Close()
}

// unzipArchive 解开 .wbsession（标准 zip，Mac 端 ditto 打的包也兼容）
func unzipArchive(archivePath, destDir string) error {
	r, err := zip.OpenReader(archivePath)
	if err != nil {
		return fmt.Errorf("无法读取存档（应为 .wbsession 包）：%w", err)
	}
	defer r.Close()
	for _, zf := range r.File {
		name := strings.TrimPrefix(zf.Name, "./")
		// 防路径穿越
		clean := filepath.Clean(filepath.FromSlash(name))
		if strings.HasPrefix(clean, "..") || filepath.IsAbs(clean) {
			continue
		}
		dst := filepath.Join(destDir, clean)
		if zf.FileInfo().IsDir() {
			os.MkdirAll(dst, 0o755)
			continue
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		rc, err := zf.Open()
		if err != nil {
			return err
		}
		out, err := os.Create(dst)
		if err != nil {
			rc.Close()
			return err
		}
		_, err = io.Copy(out, rc)
		out.Close()
		rc.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

// workBuddyRunning 检测 WorkBuddy 是否正在运行
func workBuddyRunning() bool {
	switch runtime.GOOS {
	case "windows":
		out, err := exec.Command("tasklist", "/FI", "IMAGENAME eq WorkBuddy.exe", "/FO", "CSV", "/NH").Output()
		if err != nil {
			return false
		}
		return strings.Contains(strings.ToLower(string(out)), "workbuddy.exe")
	case "darwin":
		return exec.Command("pgrep", "-x", "WorkBuddy").Run() == nil
	default:
		return exec.Command("pgrep", "-x", "workbuddy").Run() == nil
	}
}
