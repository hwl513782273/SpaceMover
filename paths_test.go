package main

// paths_test.go — 锁住数据目录的平台隔离不变量。

import (
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestSpaceMoverDataDirIsPlatformIsolated
// workBuddyRoot() 只认 $HOME、不区分平台，所以 Windows 版被拿到 macOS/Linux 上原生化运行
// （go run / go test / wails dev）时会落到 Mac 原生版同一个 ~/.workbuddy/SpaceMover/，
// 两端数据文件互相覆盖。本用例锁住：非 Windows 上数据目录必须带 "-<GOOS>" 后缀。
func TestSpaceMoverDataDirIsPlatformIsolated(t *testing.T) {
	dir := spaceMoverDataDir()
	base := filepath.Base(dir)

	if runtime.GOOS == "windows" {
		// Windows 上必须保持原名 —— 与既有线上数据完全兼容，零迁移
		if base != "SpaceMover" {
			t.Errorf("Windows 上数据目录名应为 %q，实际 %q", "SpaceMover", base)
		}
		return
	}

	want := "SpaceMover-" + runtime.GOOS
	if base != want {
		t.Errorf("非 Windows 上数据目录名应为 %q（避免污染原生版），实际 %q", want, base)
	}
	if !strings.HasPrefix(dir, workBuddyRoot()) {
		t.Errorf("数据目录应位于 %q 之下，实际 %q", workBuddyRoot(), dir)
	}
	t.Logf("GOOS=%s → 数据目录 %s", runtime.GOOS, dir)
}
