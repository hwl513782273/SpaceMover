package main

// usage_test.go — 本机（darwin）验证 ScanUsage 与 Mac 版口径一致；Windows 构建不受影响
//
// ⚠️ 所有用例都必须先 isolateUsageCache(t)：ScanUsage 末尾会无条件 saveCache()，
// 不隔离就会把真实 ~/.workbuddy 下的缓存覆盖掉（历史上就是这么被污染的）。

import (
	"path/filepath"
	"testing"
)

// isolateUsageCache 把用量缓存的读写重定向到临时目录，测试绝不触碰真实数据目录。
func isolateUsageCache(t *testing.T) {
	t.Helper()
	old := usageCachePathOverride
	usageCachePathOverride = filepath.Join(t.TempDir(), "token_usage.json")
	t.Cleanup(func() { usageCachePathOverride = old })
}

func TestScanUsageAgainstLocalData(t *testing.T) {
	isolateUsageCache(t)
	res, err := (&App{}).ScanUsage(false)
	if err != nil {
		t.Skipf("本机无转录数据或路径不同：%v", err)
	}
	t.Logf("fileCount=%d hitCount=%d days=%d models=%d", res.FileCount, res.HitCount, len(res.Days), len(res.Models))
	t.Logf("totalTokens=%.0f (%.2fB) totalCredit=%.2f cacheHitRate=%.1f%%",
		res.TotalTokens, res.TotalTokens/1e9, res.TotalCredit, res.CacheHitRate*100)
	if len(res.Days) > 0 {
		last := res.Days[len(res.Days)-1]
		t.Logf("最新一天 %s: total=%.1fM credit=%.2f requests=%d", last.Key, last.Total/1e6, last.Credit, last.Requests)
	}
}

// TestScanUsageIncrementalReuse 锁住「扫描后必须回填 Size/Mtime」这条不变量：
// 第一跑 force 全量落缓存，第二跑必须命中增量复用，否则每次启动都是全量重扫。
func TestScanUsageIncrementalReuse(t *testing.T) {
	isolateUsageCache(t)
	app := &App{}

	first, err := app.ScanUsage(true)
	if err != nil {
		t.Skipf("本机无转录数据或路径不同：%v", err)
	}
	if first.FileCount == 0 {
		t.Skip("本机没有转录文件，无法验证增量复用")
	}

	second, err := app.ScanUsage(false)
	if err != nil {
		t.Fatalf("第二跑失败：%v", err)
	}
	t.Logf("第一跑(force=true)  fileCount=%d reusedFiles=%d", first.FileCount, first.ReusedFiles)
	t.Logf("第二跑(增量)        fileCount=%d reusedFiles=%d", second.FileCount, second.ReusedFiles)

	if second.ReusedFiles == 0 {
		t.Fatalf("增量复用完全失效：%d 个文件全部重扫（缓存未回填 Size/Mtime）", second.FileCount)
	}
	if second.ReusedFiles < second.FileCount {
		// 两次扫描之间真有文件被追加时属正常，只记录不失败
		t.Logf("⚠️ 有 %d/%d 个文件在两次扫描之间发生变化，属正常",
			second.FileCount-second.ReusedFiles, second.FileCount)
	}
}
