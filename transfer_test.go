package main

// transfer_test.go — 会话转移回环自检（只读不写库，等价 Mac 端 SM_TRANSFER_ROUNDTRIP）：
// 1) 从本机数据库导出当前账号会话 → 临时 .wbsession
// 2) 对导出包执行预检（解包+与本机比对）
// 3) 校验 Mac 端打的真实包（SM_TRANSFER_SAMPLE 指定路径时）能否正确解码
// 运行：go test -run TestTransferRoundtrip -v

import (
	"os"
	"path/filepath"
	"testing"
)

func currentAccountSessionIDs(t *testing.T) []string {
	t.Helper()
	uid, _, _, _ := readAuth()
	if uid == "" {
		t.Skip("本机读不到 WorkBuddy 账号，跳过")
	}
	db, err := openDB()
	if err != nil {
		t.Skipf("打不开会话数据库：%v", err)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT id FROM sessions WHERE user_id = ? AND (deleted_at IS NULL)`, uid)
	if err != nil {
		// 旧 schema 没有 deleted_at
		rows, err = db.Query(`SELECT id FROM sessions WHERE user_id = ?`, uid)
		if err != nil {
			t.Fatalf("查询会话失败：%v", err)
		}
	}
	defer rows.Close()
	var ids []string
	for rows.Next() {
		var id string
		if rows.Scan(&id) == nil {
			ids = append(ids, id)
		}
	}
	return ids
}

func TestTransferRoundtrip(t *testing.T) {
	a := NewApp()
	ids := currentAccountSessionIDs(t)
	if len(ids) == 0 {
		t.Skip("当前账号没有会话")
	}

	dir := t.TempDir()
	out := filepath.Join(dir, "roundtrip-test.wbsession")
	res, err := a.TransferExport(ids, out)
	if err != nil {
		t.Fatalf("导出失败：%v", err)
	}
	if res.Count != len(ids) {
		t.Errorf("导出条数不符：want %d got %d", len(ids), res.Count)
	}
	if _, err := os.Stat(out); err != nil {
		t.Fatalf("导出文件不存在：%v", err)
	}

	p, err := a.TransferPreview(out)
	if err != nil {
		t.Fatalf("预检失败：%v", err)
	}
	defer a.TransferCancelPreview()
	newCount := 0
	for _, it := range p.Items {
		if it.Kind == "new" {
			newCount++
		}
	}
	t.Logf("[TRANSFER-ROUNDTRIP] exported=%d previewed=%d new=%d conflict=%d cwds=%d autoGuessed=%d",
		len(ids), len(p.Items), newCount, p.ConflictCount, len(p.SourceCwds), p.AutoGuessed)
	if len(p.Items) != len(ids) {
		t.Errorf("预检条数不符：want %d got %d", len(ids), len(p.Items))
	}
}

// TestDecodeMacArchive 用 Mac 版真实导出的包验证解码兼容性（设置 SM_TRANSFER_SAMPLE=<路径> 启用）
func TestDecodeMacArchive(t *testing.T) {
	sample := os.Getenv("SM_TRANSFER_SAMPLE")
	if sample == "" {
		t.Skip("未设置 SM_TRANSFER_SAMPLE，跳过")
	}
	a := NewApp()
	p, err := a.TransferPreview(sample)
	if err != nil {
		t.Fatalf("解析 Mac 端包失败：%v", err)
	}
	defer a.TransferCancelPreview()
	if len(p.Items) == 0 {
		t.Fatal("Mac 端包解析出 0 条会话")
	}
	if p.Platform != "" && p.Platform != "macOS" {
		t.Errorf("平台字段异常：%s", p.Platform)
	}
	newCount := 0
	for _, it := range p.Items {
		if it.Kind == "new" {
			newCount++
		}
	}
	t.Logf("[MAC-SAMPLE] entries=%d new=%d conflict=%d cwds=%d autoGuessed=%d platform=%s exportedAt=%s",
		len(p.Items), newCount, p.ConflictCount, len(p.SourceCwds), p.AutoGuessed, p.Platform, p.ExportedAt)
}

// TestListIdentities 只读验证身份枚举（Mac 上跑 = 枚举本机 auth 快照）
func TestListIdentities(t *testing.T) {
	a := NewApp()
	ids := a.ListSwitchIdentities()
	if len(ids) == 0 {
		t.Log("本机没有可用身份（也可能正常）")
		return
	}
	for _, it := range ids {
		t.Logf("[IDENTITY] uid=%s nickname=%q source=%s modified=%s expiry=%s hasToken=%v",
			it.UserID[:5]+"…", it.Nickname, it.SourceLabel, it.ModifiedAt, it.TokenExpiry, it.HasToken)
	}
}
