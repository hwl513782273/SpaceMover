package main

// db.go — 会话数据库只读访问（modernc.org/sqlite 纯 Go 驱动，交叉编译零 CGO）

import (
	"database/sql"
	"fmt"
	"os"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

type Account struct {
	ID           string `json:"id"`
	MaskedID     string `json:"maskedID"`
	Nickname     string `json:"nickname"`
	SessionCount int64  `json:"sessionCount"`
	LastActivity string `json:"lastActivity"`
	IsCurrent    bool   `json:"isCurrent"`
}

type Session struct {
	ID        string `json:"id"`
	Title     string `json:"title"`
	UserID    string `json:"userID"`
	Cwd       string `json:"cwd"`
	Status    string `json:"status"`
	Model     string `json:"model"`
	CreatedAt string `json:"createdAt"`
	UpdatedAt string `json:"updatedAt"`
	Deleted   bool   `json:"deleted"`
}

func openDB() (*sql.DB, error) {
	p := databasePath()
	if _, err := os.Stat(p); err != nil {
		return nil, fmt.Errorf("找不到会话数据库：%s", p)
	}
	// 只读打开，绝不在这版里写 WorkBuddy 的库（迁移/导入等写操作在后续版本放开）
	db, err := sql.Open("sqlite", "file:"+p+"?mode=ro&_pragma=query_only(1)")
	if err != nil {
		return nil, err
	}
	return db, nil
}

func fmtTime(ms interface{}) string {
	switch v := ms.(type) {
	case int64:
		if v == 0 {
			return ""
		}
		return time.UnixMilli(v).Format("2006/1/2 15:04")
	case float64:
		return fmtTime(int64(v))
	case []byte:
		return string(v)
	case string:
		return v
	}
	return ""
}

func (a *App) GetAccounts() ([]Account, error) {
	db, err := openDB()
	if err != nil {
		return nil, err
	}
	defer db.Close()

	// 先确认列结构，缺列时降级
	cols := map[string]bool{}
	rows, err := db.Query("PRAGMA table_info(sessions)")
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var cid int64
		var name, ctype string
		var notnull int64
		var dflt interface{}
		var pk int64
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err == nil {
			cols[name] = true
		}
	}
	rows.Close()

	lastExpr := "COALESCE(updated_at, created_at)"
	if cols["last_activity_at"] {
		lastExpr = "COALESCE(last_activity_at, updated_at, created_at)"
	}
	q := fmt.Sprintf(`SELECT user_id, COUNT(*), MAX(%s) FROM sessions GROUP BY user_id ORDER BY 3 DESC`, lastExpr)
	rows, err = db.Query(q)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	uid, curName, _, _ := readAuth()
	// 昵称来源：当前账号用 auth 昵称；其他账号用身份快照/备份里的昵称；都没有才脱敏兜底
	identNick := map[string]string{}
	for _, it := range listSwitchIdentities() {
		if it.Nickname != "" {
			identNick[it.UserID] = it.Nickname
		}
	}
	var out []Account
	for rows.Next() {
		var id string
		var count int64
		var last interface{}
		if err := rows.Scan(&id, &count, &last); err != nil {
			continue
		}
		nickname := MaskID(id)
		if id == uid && curName != "" {
			nickname = curName
		} else if n, ok := identNick[id]; ok {
			nickname = n
		}
		out = append(out, Account{
			ID:           id,
			MaskedID:     MaskID(id),
			Nickname:     nickname,
			SessionCount: count,
			LastActivity: fmtTime(last),
			IsCurrent:    id == uid,
		})
	}
	return out, nil
}

func (a *App) GetSessions(accountID string, query string, includeDeleted bool) ([]Session, error) {
	db, err := openDB()
	if err != nil {
		return nil, err
	}
	defer db.Close()

	cols := map[string]bool{}
	rows, err := db.Query("PRAGMA table_info(sessions)")
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var cid int64
		var name, ctype string
		var notnull int64
		var dflt interface{}
		var pk int64
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err == nil {
			cols[name] = true
		}
	}
	rows.Close()

	titleExpr := "COALESCE(custom_title, title, '未命名对话')"
	if !cols["custom_title"] {
		titleExpr = "COALESCE(title, '未命名对话')"
	}
	lastExpr := "COALESCE(last_activity_at, updated_at, created_at)"
	modelExpr := "''"
	if cols["model"] {
		modelExpr = "COALESCE(model, '')"
	}
	deletedExpr := "NULL"
	if cols["deleted_at"] {
		deletedExpr = "deleted_at"
	}

	where := []string{"1=1"}
	args := []interface{}{}
	if accountID != "" {
		where = append(where, "user_id = ?")
		args = append(args, accountID)
	}
	if !includeDeleted && cols["deleted_at"] {
		where = append(where, "deleted_at IS NULL")
	}
	if t := strings.TrimSpace(query); t != "" {
		where = append(where, "(COALESCE(custom_title, title, '') LIKE ? OR cwd LIKE ?)")
		args = append(args, "%"+t+"%", "%"+t+"%")
	}

	q := fmt.Sprintf(`SELECT id, %s AS display_title, user_id, COALESCE(cwd,''), COALESCE(status,''), %s AS model,
		COALESCE(created_at,0), %s AS updated_at, %s AS deleted_at
		FROM sessions WHERE %s ORDER BY %s DESC LIMIT 500`,
		titleExpr, modelExpr, lastExpr, deletedExpr,
		strings.Join(where, " AND "), lastExpr)
	rows, err = db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []Session
	for rows.Next() {
		var s Session
		var created, updated interface{}
		var deleted interface{}
		if err := rows.Scan(&s.ID, &s.Title, &s.UserID, &s.Cwd, &s.Status, &s.Model, &created, &updated, &deleted); err != nil {
			continue
		}
		s.CreatedAt = fmtTime(created)
		s.UpdatedAt = fmtTime(updated)
		if deleted != nil {
			s.Deleted = true
		}
		out = append(out, s)
	}
	return out, nil
}
