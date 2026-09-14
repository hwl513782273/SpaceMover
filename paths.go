package main

// paths.go — WorkBuddy Windows 端路径探测（%USERPROFILE%\.workbuddy 为主，auth 文件多候选探测）

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
)

type Environment struct {
	Platform       string   `json:"platform"`
	WorkBuddyRoot  string   `json:"workBuddyRoot"`
	DatabasePath   string   `json:"databasePath"`
	ProjectsPath   string   `json:"projectsPath"`
	DatabaseExists bool     `json:"databaseExists"`
	AuthFile       string   `json:"authFile"`
	CurrentUID     string   `json:"currentUID"`
	CurrentName    string   `json:"currentName"`
	AuthTried      []string `json:"authTried"`
}

func workBuddyRoot() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".workbuddy")
}

// spaceMoverDataDir 返回 SpaceMover 自己的数据目录（缓存 / 福利日志 / 身份备份都落在这里），
// 不碰 WorkBuddy 的数据。
//
// ⚠️ 平台隔离：workBuddyRoot() 只认 $HOME，不区分平台，所以 Windows 版被拿到 macOS/Linux 上
// 原生化运行（go run / go test / wails dev）时会落到 Mac 原生版同一个 ~/.workbuddy/SpaceMover/，
// 造成两端数据文件互相覆盖。因此：
//   - Windows 上保持 "SpaceMover" 不变 —— 与既有数据完全兼容，零迁移；
//   - 非 Windows 上追加 "-<GOOS>" 后缀（如 SpaceMover-darwin）—— 开发机自动隔离。
func spaceMoverDataDir() string {
	name := "SpaceMover"
	if runtime.GOOS != "windows" {
		name += "-" + runtime.GOOS
	}
	return filepath.Join(workBuddyRoot(), name)
}

func databasePath() string { return filepath.Join(workBuddyRoot(), "workbuddy.db") }

func projectsPath() string { return filepath.Join(workBuddyRoot(), "projects") }

// auth 探测顺序：UserConfigDir（Windows = %APPDATA%）为主，再加几个常见候选
func authCandidates() []string {
	var out []string
	if cfg, err := os.UserConfigDir(); err == nil {
		out = append(out, filepath.Join(cfg, "CodeBuddyExtension", "Data", "Public", "auth", "workbuddy-desktop.info"))
	}
	home, _ := os.UserHomeDir()
	out = append(out,
		filepath.Join(home, "AppData", "Roaming", "CodeBuddyExtension", "Data", "Public", "auth", "workbuddy-desktop.info"),
		filepath.Join(home, ".workbuddy", "auth", "workbuddy-desktop.info"),
		filepath.Join(home, ".codebuddy", "auth", "workbuddy-desktop.info"),
	)
	return out
}

// readAuth 逐候选探测 auth 文件，取 account.uid / account.nickname
func readAuth() (uid, name, file string, tried []string) {
	for _, c := range authCandidates() {
		tried = append(tried, c)
		data, err := os.ReadFile(c)
		if err != nil {
			continue
		}
		var m map[string]interface{}
		if json.Unmarshal(data, &m) != nil {
			continue
		}
		acc, _ := m["account"].(map[string]interface{})
		if acc == nil {
			continue
		}
		u, _ := acc["uid"].(string)
		n, _ := acc["nickname"].(string)
		if u != "" {
			return u, n, c, tried
		}
	}
	return "", "", "", tried
}

func (a *App) DetectEnvironment() Environment {
	uid, name, file, tried := readAuth()
	db := databasePath()
	_, err := os.Stat(db)
	return Environment{
		Platform:       runtime.GOOS + "/" + runtime.GOARCH,
		WorkBuddyRoot:  workBuddyRoot(),
		DatabasePath:   db,
		ProjectsPath:   projectsPath(),
		DatabaseExists: err == nil,
		AuthFile:       file,
		CurrentUID:     uid,
		CurrentName:    name,
		AuthTried:      tried,
	}
}

// MaskID 前 5 + ***** + 后 5（与 Mac 版同规则）
func MaskID(id string) string {
	if len(id) <= 10 {
		return id
	}
	r := []rune(id)
	if len(r) <= 10 {
		return id
	}
	return string(r[:5]) + "*****" + string(r[len(r)-5:])
}
