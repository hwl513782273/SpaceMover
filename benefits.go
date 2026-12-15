package main

// benefits.go — 福利模块（积分 / 签到 / 旅行）Windows 端，与 Mac 端 Benefits* 五件套同规格。
// 接口契约逐字见 Mac 工程 Sources/文档/福利功能接口契约.md，改动前先回归。
//
// 与 Mac 端的对应关系：
//   BenefitAPI.swift        → benefitAPI / tokenRefresher
//   BenefitModels.swift     → jPath 取值容错 + CreditResource / AccountCredit / CreditSummary 等
//   BenefitsService.swift   → creditService / checkinService / travelService / buildCreditSummary
//   BenefitStore.swift      → benefitStore（JSON 持久化，路径与 Mac 同名）
//   BenefitsViewModel.swift → App 上的 GetBenefitState / RefreshCredits / CheckInAll / RunTravelAll
//                             + startBenefitsScheduler（每天 dailyHour 点 + 5 分钟巡检 + 积分定时刷新）
//
// 安全约定（对齐 Mac 端）：
//   - 刷新得到的 token 只写进 SpaceMover 自己的 token_cache.json，不回写 WorkBuddy 身份文件。
//   - 福利数据全部落在 ~/.workbuddy/SpaceMover/ 下，不碰 WorkBuddy 的数据。

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/wailsapp/wails/v2/pkg/runtime"
)

// ============================================================
// 模型（对齐 BenefitModels.swift）
// ============================================================

type CreditResource struct {
	ID          string  `json:"id"`
	PackageCode string  `json:"packageCode"`
	PackageName string  `json:"packageName"`
	Total       float64 `json:"total"`
	Remaining   float64 `json:"remaining"`
	Used        float64 `json:"used"`
	ExpireAtMS  int64   `json:"expireAtMS"` // 0 = 无
	SummaryOnly bool    `json:"summaryOnly"`
}

func (r CreditResource) expireAt() time.Time {
	return time.UnixMilli(r.ExpireAtMS)
}

func (r CreditResource) isExpired() bool {
	return r.ExpireAtMS > 0 && !r.expireAt().After(time.Now())
}

func (r CreditResource) isExpiringSoon() bool {
	if r.ExpireAtMS <= 0 || r.Remaining <= 0 {
		return false
	}
	d := r.expireAt().Sub(time.Now())
	return d > 0 && d <= time.Duration(benefitExpiringSoonDays)*24*time.Hour
}

const benefitExpiringSoonDays = 7

type AccountCredit struct {
	UserID                string           `json:"userID"`
	Nickname              string           `json:"nickname"`
	TotalCapacity         float64          `json:"totalCapacity"`
	TotalRemaining        float64          `json:"totalRemaining"`
	ExpiringSoonRemaining float64          `json:"expiringSoonRemaining"`
	ExpiredRemaining      float64          `json:"expiredRemaining"`
	SooonestExpireAtMS    int64            `json:"soonestExpireAtMS"`
	Resources             []CreditResource `json:"resources"`
	Error                 string           `json:"error"`
	UpdatedAtMS           int64            `json:"updatedAtMS"`
}

func (c AccountCredit) isOK() bool { return c.Error == "" }

// urgentExpireAtMS 紧迫到期：先看 7 天内到期的剩余资源，再回退全部资源最早到期
func (c AccountCredit) urgentExpireAtMS() int64 {
	var soon int64
	for _, r := range c.Resources {
		if r.Remaining > 0 && r.isExpiringSoon() && (soon == 0 || r.ExpireAtMS < soon) {
			soon = r.ExpireAtMS
		}
	}
	if soon > 0 {
		return soon
	}
	return c.SooonestExpireAtMS
}

// visibleResources 排除已过期、剩余为 0 的包，按到期升序（对齐 Mac 端 UI 列表）
func (c AccountCredit) visibleResources() []CreditResource {
	var out []CreditResource
	for _, r := range c.Resources {
		if r.Remaining > 0 {
			out = append(out, r)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ExpireAtMS < out[j].ExpireAtMS })
	return out
}

type CreditSummary struct {
	TotalRemaining     float64 `json:"totalRemaining"`
	AccountCount       int     `json:"accountCount"`
	MissingCount       int     `json:"missingCount"`
	FailedCount        int     `json:"failedCount"`
	SoonestAccountID   string  `json:"soonestAccountID"`
	SoonestAccountName string  `json:"soonestAccountName"`
	SoonestExpireAtMS  int64   `json:"soonestExpireAtMS"`
	SoonestRemaining   float64 `json:"soonestRemaining"`
	SoonestPackName    string  `json:"soonestPackName"`
}

// CheckinOutcome 签到结果。
//
// JSON 键名以 Mac 版为准（accountId / ts）：Mac 端用 JSONSerialization 做字典查找，
// 是大小写敏感且不认别名的，写成 accountID / atMS 会让 Mac 一条都读不出来
// （2026-09-14 发现时 checkin_logs.json 里 25 条记录在 Mac 上全部不可见）。
// 读侧用 UnmarshalJSON 兜住旧键名，写出统一走新键名。
type CheckinOutcome struct {
	AccountID   string `json:"accountId"`
	AccountName string `json:"accountName"`
	Result      string `json:"result"` // success | already | error | skipped
	Message     string `json:"message"`
	AtMS        int64  `json:"ts"`
}

// UnmarshalJSON 兼容旧键名（Windows 早期版本写下的 accountID / atMS）。
func (o *CheckinOutcome) UnmarshalJSON(data []byte) error {
	type plain CheckinOutcome
	var raw struct {
		*plain
		LegacyAccountID string `json:"accountID"`
		LegacyAtMS      int64  `json:"atMS"`
	}
	raw.plain = (*plain)(o)
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	if o.AccountID == "" {
		o.AccountID = raw.LegacyAccountID
	}
	if o.AtMS == 0 {
		o.AtMS = raw.LegacyAtMS
	}
	return nil
}

type TravelLocation struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
}

type TravelStatus struct {
	State             string  `json:"state"` // idle | traveling | arrived | unknown
	LocationName      string  `json:"locationName"`
	DepartAtMS        int64   `json:"departAtMS"`
	ArriveAtMS        int64   `json:"arriveAtMS"`
	DailyLimitReached bool    `json:"dailyLimitReached"`
	RecordID          int64   `json:"recordID"`
	RewardCredit      float64 `json:"rewardCredit"`
}

type TravelCycleResult struct {
	AccountID    string  `json:"accountID"`
	AccountName  string  `json:"accountName"`
	Action       string  `json:"action"` // depart | claim | wait | skip
	State        string  `json:"state"`
	RewardCredit float64 `json:"rewardCredit"`
	Claimed      bool    `json:"claimed"`
	Skip         string  `json:"skip"`
	Message      string  `json:"message"`
}

// TravelLogEntry 旅行日志条目。键名同样以 Mac 版为准（accountId / ts / reward）。
type TravelLogEntry struct {
	AccountID    string  `json:"accountId"`
	AccountName  string  `json:"accountName"`
	Action       string  `json:"action"`
	State        string  `json:"state"`
	RewardCredit float64 `json:"reward"`
	Claimed      bool    `json:"claimed"`
	Skip         string  `json:"skip"`
	Message      string  `json:"message"`
	AtMS         int64   `json:"ts"`
}

// UnmarshalJSON 兼容旧键名（accountID / rewardCredit / atMS）。
func (e *TravelLogEntry) UnmarshalJSON(data []byte) error {
	type plain TravelLogEntry
	var raw struct {
		*plain
		LegacyAccountID    string  `json:"accountID"`
		LegacyRewardCredit float64 `json:"rewardCredit"`
		LegacyAtMS         int64   `json:"atMS"`
	}
	raw.plain = (*plain)(e)
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	if e.AccountID == "" {
		e.AccountID = raw.LegacyAccountID
	}
	if e.RewardCredit == 0 {
		e.RewardCredit = raw.LegacyRewardCredit
	}
	if e.AtMS == 0 {
		e.AtMS = raw.LegacyAtMS
	}
	return nil
}

// title 短标签（对齐 Mac 端 TravelLogEntry.title）
func (e TravelLogEntry) title() string {
	switch e.Action {
	case "depart":
		return "已派发"
	case "claim":
		return "已领奖"
	case "wait":
		return "行进中"
	case "skip":
		switch e.Skip {
		case "daily-limit":
			return "今日已派"
		case "no-buddy":
			return "无猫猫可派"
		case "no-location":
			return "无可用地点"
		case "config-error":
			return "配置获取失败"
		case "location-unavailable":
			return "地点不可用"
		case "status-error":
			return "状态查询失败"
		case "error":
			return "请求失败"
		}
		return "跳过"
	}
	return "跳过"
}

// isProblem 该关注的问题（UI 橙色标出；今日已派 / 无猫猫 属正常态）
func (e TravelLogEntry) isProblem() bool {
	if e.Action != "skip" {
		return false
	}
	return e.Skip != "daily-limit" && e.Skip != "no-buddy"
}

// ============================================================
// JSON 取值容错（对齐 BenefitModels.swift 的 JSONPath）
// 官方响应字段名不稳定，同一语义有多个候选，按序取第一个有效值。
// ============================================================

func jValue(root interface{}, path ...string) interface{} {
	cur := root
	for _, key := range path {
		m, ok := cur.(map[string]interface{})
		if !ok {
			return nil
		}
		cur = m[key]
	}
	return cur
}

// jFirst 在同一层从多个候选键取第一个非 nil
func jFirst(root interface{}, keys ...string) interface{} {
	m, ok := root.(map[string]interface{})
	if !ok {
		return nil
	}
	for _, k := range keys {
		if v := m[k]; v != nil {
			return v
		}
	}
	return nil
}

func jString(v interface{}) string {
	switch t := v.(type) {
	case string:
		return t
	case float64:
		return trimFloatJSON(t)
	}
	return ""
}

func trimFloatJSON(f float64) string {
	if f == float64(int64(f)) {
		return fmt.Sprintf("%d", int64(f))
	}
	return fmt.Sprintf("%g", f)
}

func jDouble(v interface{}) float64 {
	switch t := v.(type) {
	case float64:
		return t
	case string:
		var f float64
		if _, err := fmt.Sscanf(t, "%g", &f); err == nil {
			return f
		}
	}
	return 0
}

func jInt64(v interface{}) int64 { return int64(jDouble(v)) }

func jBool(v interface{}) bool {
	switch t := v.(type) {
	case bool:
		return t
	case float64:
		return t != 0
	case string:
		return t == "true" || t == "1" || t == "yes" || t == "YES"
	}
	return false
}

func jArray(v interface{}) []interface{} {
	a, _ := v.([]interface{})
	return a
}

func jDict(v interface{}) map[string]interface{} {
	m, _ := v.(map[string]interface{})
	return m
}

// jDate 时间字段解析：兼容 秒/毫秒时间戳、RFC3339、若干日期字符串
func jDate(v interface{}) time.Time {
	if v == nil {
		return time.Time{}
	}
	switch t := v.(type) {
	case float64:
		if t <= 0 {
			return time.Time{}
		}
		if t < 1e10 {
			return time.Unix(int64(t), 0)
		}
		return time.UnixMilli(int64(t))
	case string:
		s := t
		for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02 15:04:05", "2006-01-02T15:04:05", "2006-01-02"} {
			if d, err := time.Parse(layout, s); err == nil {
				return d
			}
		}
	}
	return time.Time{}
}

func msToTime(ms int64) time.Time {
	if ms <= 0 {
		return time.Time{}
	}
	return time.UnixMilli(ms)
}

// ============================================================
// 凭据（对齐 BenefitAPI.swift APICredentials / CredentialBook / TokenCache）
// ============================================================

type apiCredentials struct {
	UserID       string
	Nickname     string
	AccessToken  string
	RefreshToken string
	Domain       string
	EnterpriseID string
	ExpiringAtMS int64
	SourceFile   string
}

func (c apiCredentials) origin() string { return "https://" + c.Domain }

// benefitBaseURLOverride / benefitTokenRefreshURL 仅供单测注入（httptest），生产代码不改
var benefitBaseURLOverride string
var benefitTokenRefreshURL = "https://www.codebuddy.cn/v2/plugin/auth/token/refresh"

// baseURL Base 域名必须跟着账号自己的 domain 走
func (c apiCredentials) baseURL() string {
	if benefitBaseURLOverride != "" {
		return benefitBaseURLOverride
	}
	d := strings.ToLower(c.Domain)
	if strings.Contains(d, "workbuddy.cn") {
		return "https://www.workbuddy.cn"
	}
	return "https://www.codebuddy.cn"
}

// loadCredentialsFromFile 读一份身份文件为完整凭据（uid/accessToken 必须存在）
func loadCredentialsFromFile(path string) *apiCredentials {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var m map[string]interface{}
	if json.Unmarshal(data, &m) != nil {
		return nil
	}
	acc := jDict(m["account"])
	auth := jDict(m["auth"])
	if acc == nil || auth == nil {
		return nil
	}
	uid := jString(acc["uid"])
	token := jString(auth["accessToken"])
	if uid == "" || token == "" {
		return nil
	}
	domain := strings.TrimSpace(jString(auth["domain"]))
	if domain == "" {
		domain = "www.codebuddy.cn"
	}
	nickname := jString(acc["nickname"])
	if nickname == "" {
		if len(uid) > 12 {
			nickname = uid[:12]
		} else {
			nickname = uid
		}
	}
	return &apiCredentials{
		UserID:       uid,
		Nickname:     nickname,
		AccessToken:  token,
		RefreshToken: jString(auth["refreshToken"]),
		Domain:       domain,
		EnterpriseID: firstNonEmpty(jString(acc["enterpriseId"]), jString(acc["enterprise_id"])),
		ExpiringAtMS: jInt64(auth["expiresAt"]),
		SourceFile:   path,
	}
}

func firstNonEmpty(ss ...string) string {
	for _, s := range ss {
		if s != "" {
			return s
		}
	}
	return ""
}

// credentialBook 本机所有可用凭据：身份快照（listSwitchIdentities 已按 uid 取最新）
// + token_cache.json 里我们刷新过的 token 覆盖。
func credentialBook() map[string]apiCredentials {
	out := map[string]apiCredentials{}
	overrides := tokenCacheOverrides()
	for _, it := range listSwitchIdentities() {
		c := loadCredentialsFromFile(it.FilePath)
		if c == nil {
			continue
		}
		if row, ok := overrides[it.UserID]; ok {
			if row.AccessToken != "" {
				c.AccessToken = row.AccessToken
			}
			if row.RefreshToken != "" {
				c.RefreshToken = row.RefreshToken
			}
			if row.ExpiresAtMS > 0 {
				c.ExpiringAtMS = row.ExpiresAtMS
			}
		}
		out[it.UserID] = *c
	}
	return out
}

// ============================================================
// 持久化（对齐 BenefitStore.swift；文件名与 Mac 端一致）
// ============================================================

type tokenCacheRow struct {
	AccessToken  string `json:"accessToken"`
	RefreshToken string `json:"refreshToken"`
	ExpiresAtMS  int64  `json:"expiresAtMS"`
	RefreshedAt  int64  `json:"refreshedAt"`
}

var benefitDirOverride string // 仅供单测注入，生产代码不改

func benefitDir() string {
	if benefitDirOverride != "" {
		return benefitDirOverride
	}
	return spaceMoverDataDir()
}

func dir0(s string) string { return s }

func benefitFile(name string) string { return filepath.Join(benefitDir(), name) }

func benefitEnsureDir() {
	_ = os.MkdirAll(benefitDir(), 0o700)
}

func readJSONFile(path string, out interface{}) bool {
	data, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	return json.Unmarshal(data, out) == nil
}

func writeJSONFile(path string, v interface{}) bool {
	benefitEnsureDir()
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return false
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return false
	}
	return os.Rename(tmp, path) == nil
}

func tokenCacheOverrides() map[string]tokenCacheRow {
	var raw map[string]tokenCacheRow
	if !readJSONFile(benefitFile("token_cache.json"), &raw) {
		return map[string]tokenCacheRow{}
	}
	return raw
}

func tokenCacheSave(userID, accessToken, refreshToken string, expiresAtMS int64) {
	all := tokenCacheOverrides()
	row := tokenCacheRow{AccessToken: accessToken, RefreshToken: refreshToken, ExpiresAtMS: expiresAtMS, RefreshedAt: time.Now().UnixMilli()}
	all[userID] = row
	writeJSONFile(benefitFile("token_cache.json"), all)
}

// ---- 积分快照（credit_snapshots.json：uid → AccountCredit，仅成功结果） ----

func creditSnapshots() map[string]AccountCredit {
	raw := map[string]AccountCredit{}
	readJSONFile(benefitFile("credit_snapshots.json"), &raw)
	return raw
}

func saveCreditSnapshots(credits map[string]AccountCredit) {
	out := map[string]AccountCredit{}
	for uid, c := range credits {
		if c.isOK() {
			out[uid] = c
		}
	}
	writeJSONFile(benefitFile("credit_snapshots.json"), out)
}

// ---- 签到 / 旅行日志（30 天 / 最多 500 条） ----

const benefitLogKeepDays = 30
const benefitLogMaxRecords = 500

func checkinLogs() []CheckinOutcome {
	var rows []CheckinOutcome
	readJSONFile(benefitFile("checkin_logs.json"), &rows)
	sort.Slice(rows, func(i, j int) bool { return rows[i].AtMS > rows[j].AtMS })
	return rows
}

func appendCheckinLog(o CheckinOutcome) {
	var rows []CheckinOutcome
	readJSONFile(benefitFile("checkin_logs.json"), &rows)
	rows = append(rows, o)
	rows = trimBenefitLogs(rows)
	writeJSONFile(benefitFile("checkin_logs.json"), rows)
}

func travelLogs() []TravelLogEntry {
	var rows []TravelLogEntry
	readJSONFile(benefitFile("travel_logs.json"), &rows)
	sort.Slice(rows, func(i, j int) bool { return rows[i].AtMS > rows[j].AtMS })
	return rows
}

func appendTravelLog(e TravelLogEntry) {
	var rows []TravelLogEntry
	readJSONFile(benefitFile("travel_logs.json"), &rows)
	rows = append(rows, e)
	rows = trimBenefitLogs(rows)
	writeJSONFile(benefitFile("travel_logs.json"), rows)
}

// trimBenefitLogs 先按天数丢弃过期条目，再截断到最大条数
func trimBenefitLogs[T any](rows []T) []T {
	at := func(v T) int64 {
		switch t := any(v).(type) {
		case CheckinOutcome:
			return t.AtMS
		case TravelLogEntry:
			return t.AtMS
		}
		return 0
	}
	cutoff := time.Now().Add(-time.Duration(benefitLogKeepDays) * 24 * time.Hour).UnixMilli()
	kept := make([]T, 0, len(rows))
	for _, r := range rows {
		if at(r) >= cutoff {
			kept = append(kept, r)
		}
	}
	if len(kept) > benefitLogMaxRecords {
		kept = kept[len(kept)-benefitLogMaxRecords:]
	}
	return kept
}

// ---- 旅行缓存（仅当天） ----

type travelCacheDay struct {
	Date    string                            `json:"date"`
	Results map[string]map[string]interface{} `json:"results"`
}

func loadTravelCache() travelCacheDay {
	var c travelCacheDay
	readJSONFile(benefitFile("travel_cache.json"), &c)
	if c.Results == nil {
		c.Results = map[string]map[string]interface{}{}
	}
	return c
}

func (c travelCacheDay) save() { writeJSONFile(benefitFile("travel_cache.json"), c) }

func travelCacheTodayKey() string { return time.Now().Format("2006-01-02") }

// ---- 自动开关（auto_benefits.json） ----

type BenefitAutoConfig struct {
	AutoCheckin        bool   `json:"autoCheckin"`
	AutoTravel         bool   `json:"autoTravel"`
	AutoRefreshCredits bool   `json:"autoRefreshCredits"`
	RefreshIntervalMin int    `json:"refreshIntervalMinutes"`
	DailyHour          int    `json:"dailyHour"`
	LastCheckinDay     string `json:"lastCheckinDay"`
	LastTravelDay      string `json:"lastTravelDay"`
}

func defaultBenefitAutoConfig() BenefitAutoConfig {
	return BenefitAutoConfig{AutoRefreshCredits: true, RefreshIntervalMin: 10, DailyHour: 9}
}

func loadBenefitAutoConfig() BenefitAutoConfig {
	cfg := defaultBenefitAutoConfig()
	raw := map[string]interface{}{}
	if !readJSONFile(benefitFile("auto_benefits.json"), &raw) {
		return cfg
	}
	if v, ok := raw["autoCheckin"]; ok {
		cfg.AutoCheckin = jBool(v)
	}
	if v, ok := raw["autoTravel"]; ok {
		cfg.AutoTravel = jBool(v)
	}
	if v, ok := raw["autoRefreshCredits"]; ok {
		cfg.AutoRefreshCredits = jBool(v)
	}
	if n := jInt64(raw["refreshIntervalMinutes"]); n >= 1 && n <= 1440 {
		cfg.RefreshIntervalMin = int(n)
	}
	if n := jInt64(raw["dailyHour"]); n >= 0 && n <= 23 {
		cfg.DailyHour = int(n)
	}
	cfg.LastCheckinDay, _ = raw["lastCheckinDay"].(string)
	cfg.LastTravelDay, _ = raw["lastTravelDay"].(string)
	return cfg
}

func (c BenefitAutoConfig) save() { writeJSONFile(benefitFile("auto_benefits.json"), c) }

func benefitTodayKey(t time.Time) string { return t.Format("2006-01-02") }

// dueForDaily 今天是否该跑每日任务（已到设定小时且今天没跑过）
func (c BenefitAutoConfig) dueForDaily(lastDay string, now time.Time) bool {
	if lastDay == benefitTodayKey(now) {
		return false
	}
	return now.Hour() >= c.DailyHour
}

// ============================================================
// HTTP 层（对齐 BenefitAPI.swift）
// ============================================================

const benefitUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"

type benefitEnvelope struct {
	raw map[string]interface{}
}

func (e benefitEnvelope) code() int64        { return jInt64(jFirst(e.raw, "code", "Code", "ret", "errcode")) }
func (e benefitEnvelope) isSuccess() bool    { c := e.code(); return c == 0 || c == 200 }
func (e benefitEnvelope) isWAFBlocked() bool { return e.code() == 10085 } // WAF 指纹拦截：硬失败，不触发刷新

func (e benefitEnvelope) data() interface{} {
	if v := e.raw["data"]; v != nil {
		return v
	}
	return e.raw["Data"]
}

func (e benefitEnvelope) message() string {
	if s := jString(jFirst(e.raw, "message", "msg", "Message", "Msg", "error")); s != "" {
		return s
	}
	if d := jDict(e.raw["data"]); d != nil {
		if s := jString(jFirst(d, "message", "msg")); s != "" {
			return s
		}
	}
	return ""
}

// errorText 展示用失败原因，截断 160 字
func (e benefitEnvelope) errorText() string {
	text := e.message()
	if text == "" {
		c := e.code()
		if c == 0 {
			text = "code=?"
		} else {
			text = fmt.Sprintf("code=%d", c)
		}
	}
	r := []rune(text)
	if len(r) > 160 {
		return string(r[:160]) + "…"
	}
	return text
}

type benefitRequest struct {
	path        string
	method      string
	body        interface{} // nil = 不带 body（GET）；map/slice = JSON
	rawBody     string      // 非空则直接作为 body（如 "{}"）
	fingerprint string      // plain | credits | travel
}

func benefitHeaders(c apiCredentials, fingerprint string) map[string]string {
	h := map[string]string{
		"Authorization": "Bearer " + c.AccessToken,
		"Accept":        "application/json",
		"Content-Type":  "application/json",
		"X-User-Id":     c.UserID,
		"X-Domain":      c.Domain,
		"User-Agent":    benefitUserAgent,
	}
	if c.EnterpriseID != "" {
		h["X-Enterprise-Id"] = c.EnterpriseID
		h["X-Tenant-Id"] = c.EnterpriseID
	}
	switch fingerprint {
	case "credits":
		// 积分接口必须带官网那组指纹头，否则被 WAF 挡
		h["X-Client-Platform"] = "web"
		h["Accept"] = "application/json, text/plain, */*"
		h["Origin"] = c.origin()
		h["Referer"] = c.origin() + "/profile/plans-usage"
	case "travel":
		h["X-Client-Platform"] = "web"
		h["Origin"] = c.origin()
		h["Referer"] = c.origin() + "/profile/growth-center"
	}
	return h
}

var benefitHTTPClient = &http.Client{Timeout: 20 * time.Second}

var benefitRefreshMu sync.Mutex // token 刷新并发防重（对齐 Mac 端 RefreshCoordinator）

// benefitSend 发一次请求；401/403 时用 refreshToken 刷新一次再重试
func benefitSend(req benefitRequest, c apiCredentials) (benefitEnvelope, error) {
	env, status, err := benefitRawSend(req, c)
	if err != nil {
		return env, err
	}
	if status == 401 || status == 403 {
		refreshed, ok := refreshBenefitToken(c)
		if !ok {
			return env, fmt.Errorf("登录凭据已失效（%s），请先在 WorkBuddy 重新登录该账号。", env.errorText())
		}
		env2, status2, err2 := benefitRawSend(req, refreshed)
		if err2 != nil {
			return env2, err2
		}
		if status2 == 401 || status2 == 403 {
			return env2, fmt.Errorf("登录凭据已失效（%s），请先在 WorkBuddy 重新登录该账号。", env2.errorText())
		}
		if env2.isWAFBlocked() {
			return env2, fmt.Errorf("被官网 WAF 拦截（code 10085），稍后重试即可。")
		}
		if status2 < 200 || status2 >= 300 {
			return env2, fmt.Errorf("接口返回 HTTP %d。", status2)
		}
		return env2, nil
	}
	if env.isWAFBlocked() {
		return env, fmt.Errorf("被官网 WAF 拦截（code 10085），稍后重试即可。")
	}
	if status < 200 || status >= 300 {
		return env, fmt.Errorf("接口返回 HTTP %d。", status)
	}
	return env, nil
}

func benefitRawSend(req benefitRequest, c apiCredentials) (benefitEnvelope, int, error) {
	full := req.path
	if !strings.HasPrefix(full, "http") {
		full = c.baseURL() + req.path
	}
	var bodyReader io.Reader
	switch {
	case req.rawBody != "":
		bodyReader = bytes.NewBufferString(req.rawBody)
	case req.body != nil:
		data, err := json.Marshal(req.body)
		if err != nil {
			return benefitEnvelope{}, 0, fmt.Errorf("请求体序列化失败：%w", err)
		}
		bodyReader = bytes.NewBuffer(data)
	case !strings.EqualFold(req.method, "GET"):
		bodyReader = bytes.NewBufferString("{}")
	}
	httpReq, err := http.NewRequest(strings.ToUpper(firstNonEmpty(req.method, "POST")), full, bodyReader)
	if err != nil {
		return benefitEnvelope{}, 0, fmt.Errorf("接口地址无效：%s", full)
	}
	for k, v := range benefitHeaders(c, req.fingerprint) {
		httpReq.Header.Set(k, v)
	}
	resp, err := benefitHTTPClient.Do(httpReq)
	if err != nil {
		return benefitEnvelope{}, 0, fmt.Errorf("网络请求失败：%v", err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return benefitEnvelope{}, resp.StatusCode, fmt.Errorf("读取响应失败：%v", err)
	}
	var obj map[string]interface{}
	_ = json.Unmarshal(data, &obj)
	if obj == nil {
		obj = map[string]interface{}{}
	}
	return benefitEnvelope{raw: obj}, resp.StatusCode, nil
}

// refreshBenefitToken 用 refreshToken 换新 token。
// 结果只写入 SpaceMover 的缓存，不回写 WorkBuddy 身份文件（对齐 Mac 端取舍）。
// 契约：一次查询最多刷新一次 —— 10 秒内刚刷新过就直接取缓存，不再发刷新请求。
func refreshBenefitToken(c apiCredentials) (apiCredentials, bool) {
	if row, ok := tokenCacheOverrides()[c.UserID]; ok && row.AccessToken != "" &&
		time.Since(time.UnixMilli(row.RefreshedAt)) < 10*time.Second {
		c.AccessToken = row.AccessToken
		if row.RefreshToken != "" {
			c.RefreshToken = row.RefreshToken
		}
		if row.ExpiresAtMS > 0 {
			c.ExpiringAtMS = row.ExpiresAtMS
		}
		return c, true
	}
	if c.RefreshToken == "" {
		return c, false
	}
	benefitRefreshMu.Lock()
	defer benefitRefreshMu.Unlock()

	httpReq, err := http.NewRequest("POST", benefitTokenRefreshURL, bytes.NewBufferString("{}"))
	if err != nil {
		return c, false
	}
	httpReq.Header.Set("X-Refresh-Token", c.RefreshToken)
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("User-Agent", benefitUserAgent)
	resp, err := benefitHTTPClient.Do(httpReq)
	if err != nil {
		return c, false
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	var obj map[string]interface{}
	if json.Unmarshal(data, &obj) != nil {
		return c, false
	}
	env := benefitEnvelope{raw: obj}
	if !env.isSuccess() {
		return c, false
	}
	node := env.data()
	token := jString(jFirst(node, "accessToken", "access_token"))
	if token == "" {
		return c, false
	}
	newRefresh := c.RefreshToken
	if s := jString(jFirst(node, "refreshToken", "refresh_token")); s != "" {
		newRefresh = s
	}
	var expiresMS int64
	if raw := jFirst(node, "expiresAt", "expires_at"); raw != nil {
		if n := jDouble(raw); n > 1e9 {
			if n < 1e10 {
				expiresMS = int64(n * 1000)
			} else {
				expiresMS = int64(n)
			}
		}
	}
	if expiresMS == 0 {
		if n := jDouble(jFirst(node, "expiresIn", "expires_in")); n > 0 {
			expiresMS = time.Now().Add(time.Duration(n) * time.Second).UnixMilli()
		}
	}
	tokenCacheSave(c.UserID, token, newRefresh, expiresMS)
	c.AccessToken = token
	c.RefreshToken = newRefresh
	c.ExpiringAtMS = expiresMS
	return c, true
}

// ============================================================
// 积分服务（对齐 BenefitsService.swift CreditService）
// ============================================================

// 候选字段：官方同一语义有多个名字，按序取第一个存在的
var creditTotalKeys = []string{"CycleCapacitySizePrecise", "CycleCapacitySize", "CycleTotalCapacity", "CapacitySizePrecise", "CapacitySize", "SlicePeriodCapacitySizePrecise", "SlicePeriodCapacitySize"}
var creditRemainKeys = []string{"CycleCapacityRemainPrecise", "CycleCapacityRemain", "CycleRemainCapacity", "CapacityRemainPrecise", "CapacityRemain", "SlicePeriodCapacityRemainPrecise", "SlicePeriodCapacityRemain"}
var creditUsedKeys = []string{"CycleCapacityUsedPrecise", "CycleCapacityUsed", "CycleUsedCapacity", "CapacityUsedPrecise", "CapacityUsed", "SlicePeriodCapacityUsedPrecise", "SlicePeriodCapacityUsed"}
var creditExpireKeys = []string{"DeductionEndTime", "ExpiredTime", "CycleEndTime", "PackageEndTime"}
var creditNameKeys = []string{"PackageName", "packageName", "Name", "PackageCode", "packageCode"}
var creditCodeKeys = []string{"PackageCode", "packageCode", "Code"}

// 资源列表容器（按序尝试）
var creditContainerPaths = [][]string{
	{"Accounts"}, {"accounts"}, {"Packages"}, {"packages"},
	{"data", "Accounts"}, {"data", "accounts"},
	{"data", "Packages"}, {"data", "packages"},
	{"data", "data", "Accounts"}, {"data", "data", "accounts"},
	{"data", "data", "Packages"}, {"data", "data", "packages"},
	{"Response", "Data", "Accounts"}, {"Response", "Data", "Packages"},
	{"data", "Response", "Data", "Accounts"}, {"data", "Response", "Data", "Packages"},
	{"data", "data", "Response", "Data", "Accounts"},
	{"data", "data", "Response", "Data", "Packages"},
}

func creditField(d map[string]interface{}, keys []string) interface{} {
	for _, k := range keys {
		if v, ok := d[k]; ok && v != nil {
			return v
		}
	}
	return nil
}

func creditRows(env benefitEnvelope) []map[string]interface{} {
	for _, root := range []interface{}{env.data(), env.raw} {
		for _, path := range creditContainerPaths {
			if a := jArray(jValue(root, path...)); a != nil {
				var out []map[string]interface{}
				for _, item := range a {
					if m := jDict(item); m != nil {
						out = append(out, m)
					}
				}
				if out != nil {
					return out
				}
			}
		}
		if a := jArray(root); a != nil {
			var out []map[string]interface{}
			for _, item := range a {
				if m := jDict(item); m != nil {
					out = append(out, m)
				}
			}
			return out
		}
		if d := jDict(root); d != nil && jDouble(creditField(d, creditRemainKeys)) != 0 {
			return []map[string]interface{}{d}
		}
	}
	return nil
}

func creditRequests() []benefitRequest {
	now := time.Now()
	todayStart := now.Format("2006-01-02") + " 00:00:00"
	todayEnd := now.Format("2006-01-02") + " 23:59:59"
	iso := func(t time.Time) string { return t.Format(time.RFC3339) }
	return []benefitRequest{
		{path: "/billing/meter/get-user-resource-summary", body: map[string]interface{}{}, fingerprint: "credits"},
		{path: "/billing/meter/get-user-resource-paid-packages",
			body:        map[string]interface{}{"PageNumber": 1, "PageSize": 200, "Status": []int{0, 3}, "NeedRenewInfo": true},
			fingerprint: "credits"},
		{path: "/billing/meter/get-user-resource-free-packages",
			body: map[string]interface{}{"PageNumber": 1, "PageSize": 200, "Status": []int{0, 3},
				"SlicePeriodStartTime": todayStart, "SlicePeriodEndTime": todayEnd},
			fingerprint: "credits"},
		{path: "/v2/billing/meter/get-user-resource",
			body: map[string]interface{}{"PageNumber": 1, "PageSize": 100, "ProductCode": "p_tcaca", "Status": []int{0, 3},
				"PackageEndTimeRangeBegin": iso(now),
				"PackageEndTimeRangeEnd":   iso(now.Add(365 * 101 * 24 * time.Hour))},
			fingerprint: "credits"},
	}
}

// creditCollect 一揽子上所有候选接口（含旧回退接口）
func creditCollect(c apiCredentials) ([]benefitEnvelope, []string) {
	var envelopes []benefitEnvelope
	var errs []string
	for _, req := range creditRequests() {
		env, err := benefitSend(req, c)
		if err != nil {
			errs = append(errs, err.Error())
			continue
		}
		envelopes = append(envelopes, env)
	}
	return envelopes, errs
}

// fetchAccountCredit 查询单账号积分（4 接口 → 容错解析 → 合并去重 → 汇总）
func fetchAccountCredit(c apiCredentials) AccountCredit {
	credit := AccountCredit{UserID: c.UserID, Nickname: c.Nickname, UpdatedAtMS: time.Now().UnixMilli()}

	envelopes, errs := creditCollect(c)
	if len(envelopes) == 0 {
		// 官网会偶发限流/超时，短退避重试一次（对齐 Mac 端）
		time.Sleep(1500 * time.Millisecond)
		envelopes, errs = creditCollect(c)
	}
	if len(envelopes) == 0 {
		msg := "积分查询失败。"
		if len(errs) > 0 {
			msg = errs[0]
		}
		credit.Error = msg
		return credit
	}

	type byCode struct {
		details []CreditResource
		summary *CreditResource
	}
	detailByCode := map[string]*byCode{}

	for _, env := range envelopes {
		for _, d := range creditRows(env) {
			code := jString(creditField(d, creditCodeKeys))
			remainRaw := creditField(d, creditRemainKeys)
			if code == "" && remainRaw == nil {
				continue
			}
			total := jDouble(creditField(d, creditTotalKeys))
			remaining := jDouble(remainRaw)
			used := jDouble(creditField(d, creditUsedKeys))
			if used == 0 && total-remaining > 0 {
				used = total - remaining
			}
			expireAt := jDate(creditField(d, creditExpireKeys))
			name := jString(creditField(d, creditNameKeys))
			if name == "" {
				name = code
			}
			stamp := "summary"
			if !expireAt.IsZero() {
				stamp = fmt.Sprintf("%d", expireAt.Unix())
			}
			res := CreditResource{
				ID:          code + "|" + stamp,
				PackageCode: code,
				PackageName: name,
				Total:       total,
				Remaining:   remaining,
				Used:        used,
				SummaryOnly: expireAt.IsZero(),
			}
			if !expireAt.IsZero() {
				res.ExpireAtMS = expireAt.UnixMilli()
			}
			slot := detailByCode[code]
			if slot == nil {
				slot = &byCode{}
				detailByCode[code] = slot
			}
			if res.ExpireAtMS > 0 {
				slot.details = append(slot.details, res)
			} else if slot.summary == nil || remaining > slot.summary.Remaining {
				slot.summary = &res
			}
		}
	}

	var merged []CreditResource
	for _, slot := range detailByCode {
		merged = append(merged, slot.details...)
		if slot.summary != nil && len(slot.details) == 0 {
			merged = append(merged, *slot.summary)
		}
	}
	// 同一 code + 同一到期时间可能来自多个接口，去重
	seen := map[string]bool{}
	dedup := merged[:0]
	for _, r := range merged {
		if !seen[r.ID] {
			seen[r.ID] = true
			dedup = append(dedup, r)
		}
	}
	merged = dedup

	if len(merged) == 0 {
		msg := "接口没有返回任何积分资源。"
		if len(errs) > 0 {
			msg = errs[0]
		}
		credit.Error = msg
		return credit
	}

	credit.Resources = merged
	for _, r := range merged {
		credit.TotalCapacity += r.Total
		credit.TotalRemaining += r.Remaining
		if r.isExpired() {
			credit.ExpiredRemaining += r.Remaining
		}
		if r.isExpiringSoon() {
			credit.ExpiringSoonRemaining += r.Remaining
		}
		if r.Remaining > 0 && r.ExpireAtMS > 0 {
			if credit.SooonestExpireAtMS == 0 || r.ExpireAtMS < credit.SooonestExpireAtMS {
				credit.SooonestExpireAtMS = r.ExpireAtMS
			}
		}
	}
	return credit
}

// buildCreditSummary 跨账号汇总（对齐 CreditSummaryBuilder.make）
func buildCreditSummary(credits map[string]AccountCredit, expectedAccountIDs []string, nicknameOf func(string) string) CreditSummary {
	var summary CreditSummary
	for _, uid := range expectedAccountIDs {
		credit, ok := credits[uid]
		if !ok {
			summary.MissingCount++
			continue
		}
		if !credit.isOK() {
			summary.FailedCount++
			continue
		}
		summary.AccountCount++
		summary.TotalRemaining += credit.TotalRemaining

		urgent := credit.urgentExpireAtMS()
		if urgent == 0 {
			continue
		}
		if summary.SoonestExpireAtMS == 0 || urgent < summary.SoonestExpireAtMS {
			summary.SoonestExpireAtMS = urgent
			summary.SoonestAccountID = uid
			summary.SoonestAccountName = credit.Nickname
			if summary.SoonestAccountName == "" && nicknameOf != nil {
				summary.SoonestAccountName = nicknameOf(uid)
			}
			// 最先到期的那（几）个积分包：取同一批，剩余求和，记下包名
			var packs []CreditResource
			for _, r := range credit.Resources {
				if r.Remaining > 0 && r.ExpireAtMS >= urgent {
					packs = append(packs, r)
				}
			}
			sort.Slice(packs, func(i, j int) bool { return packs[i].ExpireAtMS < packs[j].ExpireAtMS })
			for _, p := range packs {
				summary.SoonestRemaining += p.Remaining
			}
			if len(packs) > 0 {
				summary.SoonestPackName = packs[0].PackageName
			}
		}
	}
	return summary
}

// ============================================================
// 签到服务（对齐 CheckinService）
// ============================================================

var checkinStatusPaths = []string{
	"/v2/billing/meter/checkin-activity-status",
	"/v2/billing/meter/checkin-status",
}

func alreadyCheckedIn(c apiCredentials) bool {
	for _, path := range checkinStatusPaths {
		env, err := benefitSend(benefitRequest{path: path, body: map[string]interface{}{}}, c)
		if err != nil || !env.isSuccess() {
			continue
		}
		v := jFirst(env.data(), "today_checked_in", "todayCheckedIn")
		if v != nil {
			return jBool(v)
		}
	}
	return false
}

// runCheckin 完整跑一次签到：先查状态，未签才提交。
// 只有真正提交过请求的结果才落日志。
func runCheckin(c apiCredentials) CheckinOutcome {
	outcome := func(result, message string) CheckinOutcome {
		return CheckinOutcome{AccountID: c.UserID, AccountName: c.Nickname, Result: result, Message: message, AtMS: time.Now().UnixMilli()}
	}

	if alreadyCheckedIn(c) {
		o := outcome("already", "今日已签到")
		appendCheckinLog(o)
		return o
	}

	env, err := benefitSend(benefitRequest{path: "/v2/billing/meter/daily-checkin", body: map[string]interface{}{}}, c)
	if err != nil {
		o := outcome("error", err.Error())
		appendCheckinLog(o)
		return o
	}
	if env.isSuccess() {
		o := outcome("success", "")
		appendCheckinLog(o)
		return o
	}
	text := env.errorText()
	lower := strings.ToLower(text)
	if strings.Contains(text, "已签到") || strings.Contains(lower, "repeat") || strings.Contains(lower, "already") {
		o := outcome("already", text)
		appendCheckinLog(o)
		return o
	}
	o := outcome("error", text)
	appendCheckinLog(o)
	return o
}

// ============================================================
// 旅行服务（对齐 TravelService；状态机 idle→depart / arrived→claim）
// ============================================================

const travelPrefix = "/activity/growth/buddy/travel"

func travelStatus(c apiCredentials) (TravelStatus, error) {
	env, err := benefitSend(benefitRequest{path: travelPrefix + "/status", method: "GET", fingerprint: "travel"}, c)
	if err != nil {
		return TravelStatus{}, err
	}
	data := env.data()
	st := TravelStatus{
		State:             strings.ToLower(jString(jFirst(data, "state", "State"))),
		LocationName:      jString(jValue(jDict(jFirst(data, "location", "Location")), "name")),
		DailyLimitReached: jBool(jFirst(data, "daily_limit_reached", "dailyLimitReached")),
		RecordID:          jInt64(jFirst(data, "record_id", "recordId")),
		RewardCredit:      jDouble(jFirst(data, "reward_credit", "rewardCredit")),
	}
	if st.DepartAtMS = 0; !jDate(jFirst(data, "depart_at", "departAt")).IsZero() {
		st.DepartAtMS = jDate(jFirst(data, "depart_at", "departAt")).UnixMilli()
	}
	if !jDate(jFirst(data, "arrive_at", "arriveAt")).IsZero() {
		st.ArriveAtMS = jDate(jFirst(data, "arrive_at", "arriveAt")).UnixMilli()
	}
	if st.State == "" {
		st.State = "unknown"
	}
	return st, nil
}

func travelConfig(c apiCredentials) ([]TravelLocation, error) {
	env, err := benefitSend(benefitRequest{path: travelPrefix + "/config", method: "GET", fingerprint: "travel"}, c)
	if err != nil {
		return nil, err
	}
	list := jArray(jValue(env.data(), "locations"))
	var out []TravelLocation
	for _, item := range list {
		d := jDict(item)
		if d == nil {
			continue
		}
		id := jInt64(d["id"])
		if id == 0 {
			continue
		}
		name := jString(d["name"])
		if name == "" {
			name = fmt.Sprintf("地点 %d", id)
		}
		out = append(out, TravelLocation{ID: id, Name: name})
	}
	return out, nil
}

func travelDepart(c apiCredentials, locationID int64) (benefitEnvelope, error) {
	return benefitSend(benefitRequest{
		path: travelPrefix + "/depart", method: "POST", fingerprint: "travel",
		body: map[string]interface{}{"location_id": locationID},
	}, c)
}

func travelClaim(c apiCredentials, recordID int64) (benefitEnvelope, error) {
	body := map[string]interface{}{}
	if recordID > 0 {
		body["record_id"] = recordID
	}
	return benefitSend(benefitRequest{path: travelPrefix + "/claim", method: "POST", fingerprint: "travel", body: body}, c)
}

// runTravelCycle 跑一轮：判断该派发 / 该领奖 / 该等待。
// 可重试跳过（error/config-error/no-location/location-unavailable/status-error/no-buddy）
// 当日不标记完成，后续轮次继续重试；429 限流不能当成 daily_limit_reached。
func runTravelCycle(c apiCredentials) TravelCycleResult {
	res := func(action, state, skip, message string, reward float64, claimed bool) TravelCycleResult {
		return TravelCycleResult{
			AccountID: c.UserID, AccountName: c.Nickname, Action: action, State: state,
			RewardCredit: reward, Claimed: claimed, Skip: skip, Message: message,
		}
	}

	status, err := travelStatus(c)
	if err != nil {
		return res("skip", "unknown", "error", err.Error(), 0, false)
	}

	switch status.State {
	case "arrived":
		env, err := travelClaim(c, status.RecordID)
		reward := status.RewardCredit
		if err == nil {
			if r := jDouble(jFirst(env.data(), "reward_credit", "rewardCredit")); r > 0 {
				reward = r
			}
		}
		return res("claim", status.State, "", "", reward, true)

	case "traveling":
		return res("wait", status.State, "", status.LocationName, 0, false)

	case "idle":
		if status.DailyLimitReached {
			return res("skip", status.State, "daily-limit", "今日已派发", 0, true)
		}
		locations, err := travelConfig(c)
		if err != nil {
			return res("skip", status.State, "config-error", err.Error(), 0, false)
		}
		if len(locations) == 0 {
			return res("skip", status.State, "no-location", "没有可用的旅行地点", 0, false)
		}
		env, err := travelDepart(c, locations[0].ID)
		if err != nil {
			if strings.Contains(err.Error(), "HTTP 429") {
				// 限流不能当成「今日已派」
				return res("skip", status.State, "error", "请求过于频繁（429），稍后重试", 0, false)
			}
			return res("skip", status.State, "error", err.Error(), 0, false)
		}
		if env.isSuccess() {
			return res("depart", "traveling", "", locations[0].Name, 0, false)
		}
		text := env.errorText()
		if strings.Contains(strings.ToLower(text), "no active buddy") {
			return res("skip", status.State, "no-buddy", text, 0, false)
		}
		return res("skip", status.State, "error", text, 0, false)

	default:
		return res("skip", "unknown", "status-error", "拿不到旅行状态", 0, false)
	}
}

// shouldLogTravel 稳态不入日志（行进中 / 今日已派），否则自动轮询会把日志刷满
func shouldLogTravel(r TravelCycleResult) bool {
	switch r.Action {
	case "depart", "claim":
		return true
	case "wait":
		return false
	case "skip":
		return r.Skip != "daily-limit"
	}
	return false
}

// ============================================================
// App 绑定（对齐 BenefitsViewModel）
// ============================================================

type BenefitState struct {
	Config         BenefitAutoConfig        `json:"config"`
	Credits        map[string]AccountCredit `json:"credits"`
	Summary        CreditSummary            `json:"summary"`
	CheckinLogs    []CheckinOutcome         `json:"checkinLogs"`
	TravelLogs     []TravelLogEntry         `json:"travelLogs"`
	LastRefreshMS  int64                    `json:"lastRefreshMS"`
	CredentialUIDs []string                 `json:"credentialUIDs"` // 本机有凭据、可查询的账号
	AccountUIDs    []string                 `json:"accountUIDs"`    // 数据库里的全部账号（缺凭据的要显式说明）
	AccountNames   map[string]string        `json:"accountNames"`
	Busy           bool                     `json:"busy"`
	BusyText       string                   `json:"busyText"`
}

type BenefitRunResult struct {
	Note    string   `json:"note"`
	Problem string   `json:"problem"`
	Details []string `json:"details"`
}

var benefitMutex sync.Mutex
var benefitBusy atomicBool

// atomicBool 简单的忙标志
type atomicBool struct {
	mu sync.Mutex
	v  bool
}

func (b *atomicBool) trySet() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.v {
		return false
	}
	b.v = true
	return true
}

func (b *atomicBool) clear() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.v = false
}

func (b *atomicBool) get() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.v
}

var benefitBusyText struct {
	mu   sync.Mutex
	text string
}

func setBusyText(s string) {
	benefitBusyText.mu.Lock()
	benefitBusyText.text = s
	benefitBusyText.mu.Unlock()
}

func getBusyText() string {
	benefitBusyText.mu.Lock()
	defer benefitBusyText.mu.Unlock()
	return benefitBusyText.text
}

// benefitAccountContext 取账号上下文：数据库账号 + 昵称（与账号页同源）
func (a *App) benefitAccountContext() (uids []string, names map[string]string) {
	names = map[string]string{}
	accounts, err := a.GetAccounts()
	if err == nil {
		for _, acc := range accounts {
			uids = append(uids, acc.ID)
			names[acc.ID] = acc.Nickname
		}
	}
	return uids, names
}

func benefitNicknameOf(uid string, names map[string]string) string {
	if n, ok := names[uid]; ok && n != "" {
		return n
	}
	if len(uid) > 12 {
		return uid[:12]
	}
	return uid
}

// GetBenefitState 前端一次性拉取福利页全部数据
func (a *App) GetBenefitState() BenefitState {
	book := credentialBook()
	uids, names := a.benefitAccountContext()
	accountUIDs := uids
	if len(accountUIDs) == 0 {
		for uid := range book {
			accountUIDs = append(accountUIDs, uid)
		}
		sort.Strings(accountUIDs)
	}
	snapshots := creditSnapshots()
	// 补上数据库里没有、但本机有凭据的账号（凭据是积分查询的来源）
	allUIDs := append([]string{}, accountUIDs...)
	for uid := range book {
		found := false
		for _, u := range allUIDs {
			if u == uid {
				found = true
				break
			}
		}
		if !found {
			allUIDs = append(allUIDs, uid)
		}
	}
	credUIDs := make([]string, 0, len(book))
	for uid := range book {
		credUIDs = append(credUIDs, uid)
	}
	sort.Strings(credUIDs)

	return BenefitState{
		Config:         loadBenefitAutoConfig(),
		Credits:        snapshots,
		Summary:        buildCreditSummary(snapshots, allUIDs, func(u string) string { return benefitNicknameOf(u, names) }),
		CheckinLogs:    checkinLogs(),
		TravelLogs:     travelLogs(),
		LastRefreshMS:  benefitsLastRefresh.Load(),
		CredentialUIDs: credUIDs,
		AccountUIDs:    allUIDs,
		AccountNames:   names,
		Busy:           benefitBusy.get(),
		BusyText:       getBusyText(),
	}
}

// benefitsLastRefreshMS 最近一次成功刷新积分的时间（内存态，与 Mac 端一致不持久化）
var benefitsLastRefresh atomicInt64

type atomicInt64 struct {
	mu sync.Mutex
	v  int64
}

func (v *atomicInt64) Store(n int64) { v.mu.Lock(); v.v = n; v.mu.Unlock() }
func (v *atomicInt64) Load() int64   { v.mu.Lock(); defer v.mu.Unlock(); return v.v }

// SaveBenefitConfig 保存自动开关。开启自动签到/旅行时即跑一轮并标记今天已跑（对齐 Mac 端）。
func (a *App) SaveBenefitConfig(cfg BenefitAutoConfig) (BenefitRunResult, error) {
	if cfg.DailyHour < 0 || cfg.DailyHour > 23 {
		return BenefitRunResult{}, fmt.Errorf("执行时间必须在 0–23 点之间")
	}
	if cfg.RefreshIntervalMin < 1 || cfg.RefreshIntervalMin > 1440 {
		return BenefitRunResult{}, fmt.Errorf("积分刷新间隔必须在 1–1440 分钟之间")
	}
	old := loadBenefitAutoConfig()
	cfg.LastCheckinDay = old.LastCheckinDay
	cfg.LastTravelDay = old.LastTravelDay

	note := ""
	if cfg.AutoCheckin && !old.AutoCheckin {
		cfg.LastCheckinDay = benefitTodayKey(time.Now())
		note += fmt.Sprintf("已开启自动签到（每天 %d 点，错过时间会在开机后补跑）。", cfg.DailyHour)
		go a.CheckInAll()
	}
	if cfg.AutoTravel && !old.AutoTravel {
		cfg.LastTravelDay = benefitTodayKey(time.Now())
		note += fmt.Sprintf("已开启自动旅行（每天 %d 点，错过时间会在开机后补跑）。", cfg.DailyHour)
		go a.RunTravelAll()
	}
	if cfg.DailyHour != old.DailyHour {
		note += fmt.Sprintf("签到 / 旅行已改为每天 %d 点自动执行。", cfg.DailyHour)
	}
	if cfg.RefreshIntervalMin != old.RefreshIntervalMin {
		note += fmt.Sprintf("积分自动刷新已改为每 %d 分钟。", cfg.RefreshIntervalMin)
	}
	cfg.save()
	return BenefitRunResult{Note: note}, nil
}

// RefreshCredits 查询全部账号积分（失败账号保留旧快照）
func (a *App) RefreshCredits() (BenefitRunResult, error) {
	if !benefitBusy.trySet() {
		return BenefitRunResult{}, fmt.Errorf("上一个福利任务还在执行中，请稍候。")
	}
	defer benefitBusy.clear()
	setBusyText("正在查询积分…")
	a.emitBenefitChanged()

	book := credentialBook()
	if len(book) == 0 {
		return BenefitRunResult{}, fmt.Errorf("本机没有可用于查询的登录凭据。")
	}
	uids, names := a.benefitAccountContext()
	_ = uids

	// 按 uid 排序保证多账号顺序稳定
	keys := make([]string, 0, len(book))
	for uid := range book {
		keys = append(keys, uid)
	}
	sort.Strings(keys)

	var results map[string]AccountCredit
	failures := []string{}
	for i, uid := range keys {
		c := book[uid]
		name := benefitNicknameOf(uid, names)
		setBusyText(fmt.Sprintf("正在查询积分 %d/%d · %s", i+1, len(keys), name))
		a.emitBenefitChanged()
		credit := fetchAccountCredit(c)
		if results == nil {
			results = map[string]AccountCredit{}
		}
		results[uid] = credit
		if credit.Error != "" {
			failures = append(failures, fmt.Sprintf("%s：%s", name, credit.Error))
		}
		// 官网对连续请求较敏感，留一点间隔（对齐 Mac 端 600ms）
		if i < len(keys)-1 {
			time.Sleep(600 * time.Millisecond)
		}
	}

	// 失败的账号保留旧快照，避免把已有数据抹掉
	merged := creditSnapshots()
	for uid, credit := range results {
		if credit.isOK() {
			merged[uid] = credit
		}
	}
	saveCreditSnapshots(merged)
	benefitsLastRefresh.Store(time.Now().UnixMilli())

	res := BenefitRunResult{Details: failures}
	if len(failures) == 0 {
		res.Note = fmt.Sprintf("积分已更新（%d 个账号）。", len(results))
	} else {
		res.Problem = fmt.Sprintf("有 %d 个账号查询失败：%s", len(failures), strings.Join(failures[:min2(len(failures), 2)], "；"))
	}
	a.emitBenefitChanged()
	return res, nil
}

// CheckInAll 全部账号跑一轮签到
func (a *App) CheckInAll() (BenefitRunResult, error) {
	if !benefitBusy.trySet() {
		return BenefitRunResult{}, fmt.Errorf("上一个福利任务还在执行中，请稍候。")
	}
	defer benefitBusy.clear()
	setBusyText("正在签到…")
	a.emitBenefitChanged()

	book := credentialBook()
	if len(book) == 0 {
		return BenefitRunResult{}, fmt.Errorf("本机没有可用于签到的登录凭据。")
	}
	_, names := a.benefitAccountContext()
	keys := make([]string, 0, len(book))
	for uid := range book {
		keys = append(keys, uid)
	}
	sort.Strings(keys)

	succeeded, already := 0, 0
	var failures []string
	for i, uid := range keys {
		c := book[uid]
		name := benefitNicknameOf(uid, names)
		setBusyText(fmt.Sprintf("正在签到 %d/%d · %s", i+1, len(keys), name))
		a.emitBenefitChanged()
		o := runCheckin(c)
		switch o.Result {
		case "success":
			succeeded++
		case "already":
			already++
		default:
			failures = append(failures, fmt.Sprintf("%s：%s", name, firstNonEmpty(o.Message, "失败")))
		}
		if i < len(keys)-1 {
			time.Sleep(800 * time.Millisecond)
		}
	}

	res := BenefitRunResult{Details: failures}
	if len(failures) == 0 {
		res.Note = fmt.Sprintf("签到完成：新签 %d 个，已签 %d 个。", succeeded, already)
	} else {
		res.Problem = fmt.Sprintf("签到有 %d 个失败：%s", len(failures), strings.Join(failures[:min2(len(failures), 2)], "；"))
	}
	a.emitBenefitChanged()
	return res, nil
}

// RunTravelAll 全部账号跑一轮旅行（派猫猫）
func (a *App) RunTravelAll() (BenefitRunResult, error) {
	if !benefitBusy.trySet() {
		return BenefitRunResult{}, fmt.Errorf("上一个福利任务还在执行中，请稍候。")
	}
	defer benefitBusy.clear()
	setBusyText("正在处理旅行…")
	a.emitBenefitChanged()

	book := credentialBook()
	if len(book) == 0 {
		return BenefitRunResult{}, fmt.Errorf("本机没有可用于旅行的登录凭据。")
	}
	_, names := a.benefitAccountContext()
	keys := make([]string, 0, len(book))
	for uid := range book {
		keys = append(keys, uid)
	}
	sort.Strings(keys)

	cache := loadTravelCache()
	cache.Date = travelCacheTodayKey()

	departed, claimed := 0, 0
	var rewards float64
	var failures []string
	for i, uid := range keys {
		c := book[uid]
		name := benefitNicknameOf(uid, names)
		setBusyText(fmt.Sprintf("正在处理旅行 %d/%d · %s", i+1, len(keys), name))
		a.emitBenefitChanged()
		result := runTravelCycle(c)
		if shouldLogTravel(result) {
			appendTravelLog(TravelLogEntry{
				AccountID: result.AccountID, AccountName: name,
				Action: result.Action, State: result.State,
				RewardCredit: result.RewardCredit, Claimed: result.Claimed,
				Skip: result.Skip, Message: result.Message, AtMS: time.Now().UnixMilli(),
			})
		}
		if result.Action == "depart" {
			departed++
		}
		if result.Claimed && result.RewardCredit > 0 {
			claimed++
			rewards += result.RewardCredit
		}
		if result.Action == "skip" && result.Skip != "daily-limit" && result.Skip != "no-buddy" {
			failures = append(failures, fmt.Sprintf("%s：%s", name, firstNonEmpty(result.Message, result.Skip, "失败")))
		}
		cache.Results[uid] = map[string]interface{}{
			"state": result.State, "action": result.Action, "skip": result.Skip,
			"message": result.Message, "reward": result.RewardCredit,
			"claimed": result.Claimed, "at": time.Now().UnixMilli(),
		}
		if i < len(keys)-1 {
			time.Sleep(800 * time.Millisecond)
		}
	}
	cache.save()

	var parts []string
	if departed > 0 {
		parts = append(parts, fmt.Sprintf("派发 %d 个", departed))
	}
	if claimed > 0 {
		parts = append(parts, fmt.Sprintf("领到奖励 %d 个（%.2f 积分）", claimed, rewards))
	}
	if len(parts) == 0 {
		parts = append(parts, "暂无需要处理的动作")
	}
	res := BenefitRunResult{Details: failures}
	if len(failures) == 0 {
		res.Note = "旅行：" + strings.Join(parts, "，")
	} else {
		res.Problem = fmt.Sprintf("旅行有 %d 个失败：%s", len(failures), strings.Join(failures[:min2(len(failures), 2)], "；"))
	}
	a.emitBenefitChanged()
	return res, nil
}

func min2(a, b int) int {
	if a < b {
		return a
	}
	return b
}

// emitBenefitChanged 通知前端福利数据变化（前端重拉 GetBenefitState）
func (a *App) emitBenefitChanged() {
	if a.ctx != nil {
		runtime.EventsEmit(a.ctx, "benefits:changed")
	}
}

// ============================================================
// 调度器（对齐 BenefitsViewModel.restartTimers / runDailySchedule）
//   - 积分自动刷新：默认开，每 N 分钟一轮（静默）
//   - 签到 / 旅行：每天「dailyHour」点执行一次；巡检器每 5 分钟看一眼，
//     错过设定时间（没开机）则在启动后补跑；当天已跑过不再重复
// ============================================================

func (a *App) startBenefitsScheduler() {
	go func() {
		cfg := loadBenefitAutoConfig()
		// 积分刷新：从启动时刻起算一个完整间隔（对齐 Mac 端 Timer 行为）
		var lastCreditsRefresh time.Time = time.Now()
		for {
			time.Sleep(5 * time.Minute)
			now := time.Now()
			cfg = loadBenefitAutoConfig()

			// 积分自动刷新（静默）；busy 互斥由 RefreshCredits 内部处理
			if cfg.AutoRefreshCredits && now.Sub(lastCreditsRefresh) >= time.Duration(maxInt2(1, cfg.RefreshIntervalMin))*time.Minute {
				lastCreditsRefresh = now
				go func() { _, _ = a.RefreshCredits() }()
			}

			// 签到 / 旅行每日调度
			if cfg.AutoCheckin && cfg.dueForDaily(cfg.LastCheckinDay, now) {
				cfg.LastCheckinDay = benefitTodayKey(now)
				cfg.save()
				go func() { _, _ = a.CheckInAll() }()
			}
			if cfg.AutoTravel && cfg.dueForDaily(cfg.LastTravelDay, now) {
				cfg.LastTravelDay = benefitTodayKey(now)
				cfg.save()
				go func() { _, _ = a.RunTravelAll() }()
			}
		}
	}()
	// 启动立即补跑检查一次（错过设定时间的场景）
	go func() {
		time.Sleep(3 * time.Second) // 等 Wails 就绪
		now := time.Now()
		cfg := loadBenefitAutoConfig()
		if cfg.AutoCheckin && cfg.dueForDaily(cfg.LastCheckinDay, now) {
			cfg.LastCheckinDay = benefitTodayKey(now)
			cfg.save()
			_, _ = a.CheckInAll()
		}
		if cfg.AutoTravel && cfg.dueForDaily(cfg.LastTravelDay, now) {
			cfg.LastTravelDay = benefitTodayKey(now)
			cfg.save()
			_, _ = a.RunTravelAll()
		}
	}()
}

func maxInt2(a, b int) int {
	if a > b {
		return a
	}
	return b
}
