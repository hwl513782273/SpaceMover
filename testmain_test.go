package main

// testmain_test.go — 包级测试隔离兜底。
//
// 为什么需要：本包有若干函数会**无条件落盘**到 SpaceMover 的真实数据目录：
//   - ScanUsage() 末尾必定 saveCache()；
//   - 签到链路 appendCheckinLog() → checkin_logs.json；
//   - 401 刷新 writeTokenCache() → token_cache.json。
// 直接在开发机上跑 go test，就会把这些真实数据覆盖成测试数据（历史上确实发生过）。
// testmain_test.go 把福利目录与用量缓存统一重定向到临时目录，确保测试零副作用。

import (
	"os"
	"path/filepath"
	"testing"
)

func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "spacemover-test-")
	if err == nil {
		benefitDirOverride = dir
		usageCachePathOverride = filepath.Join(dir, "token_usage.json")
	}
	code := m.Run()
	if err == nil {
		_ = os.RemoveAll(dir)
	}
	os.Exit(code)
}
