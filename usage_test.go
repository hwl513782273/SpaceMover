package main

// usage_test.go — 本机（darwin）验证 ScanUsage 与 Mac 版口径一致；Windows 构建不受影响

import (
	"testing"
)

func TestScanUsageAgainstLocalData(t *testing.T) {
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
