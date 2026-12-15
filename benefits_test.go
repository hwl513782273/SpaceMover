package main

// benefits_test.go — 福利模块契约测试。
// 接口行为用 httptest 模拟，逐条对照 Mac 工程文档/福利功能接口契约.md：
//   1. JSON 取值容错（多候选字段 / 容器路径 / 时间格式）
//   2. 积分四接口合并去重 + 汇总 + expiringSoon
//   3. 签到 already 判定（状态查询 / 文案含「已签到」/ repeat）
//   4. 旅行状态机（idle→depart / arrived→claim / traveling→wait / daily-limit / no-buddy / 429）
//   5. 401 → refreshToken 刷新一次 → 重试；code 10085 WAF 硬失败
//   6. 每日调度 dueForDaily（同日防重 / 错过补跑）

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestJDateFormats(t *testing.T) {
	cases := []struct {
		in   interface{}
		want int64 // unix 秒；-1 = 期望零值
	}{
		{float64(1700000000), 1700000000},    // 秒
		{float64(1700000000000), 1700000000}, // 毫秒
		{"2026-09-14T08:00:00Z", -2},         // RFC3339（只验非零）
		{"2026-09-14 08:00:00", -2},          // 空格格式
		{"2026-09-14", -2},                   // 纯日期
		{"", -1}, {float64(0), -1}, {nil, -1},
	}
	for _, c := range cases {
		d := jDate(c.in)
		got := d.Unix()
		if c.want == -1 {
			if !d.IsZero() {
				t.Errorf("jDate(%v) = %v, want zero", c.in, d)
			}
			continue
		}
		if d.IsZero() {
			t.Errorf("jDate(%v) = zero, want valid", c.in)
			continue
		}
		if c.want >= 0 && got != c.want {
			t.Errorf("jDate(%v) = %d, want %d", c.in, got, c.want)
		}
	}
}

func TestJFirstCandidates(t *testing.T) {
	m := map[string]interface{}{"b": "found", "a": float64(1)}
	if got := jFirst(m, "x", "b"); got != "found" {
		t.Errorf("jFirst fallback = %v", got)
	}
	if got := jFirst(m, "a"); got != float64(1) {
		t.Errorf("jFirst first = %v", got)
	}
	if jFirst(m, "zzz") != nil {
		t.Error("jFirst missing should be nil")
	}
	if jDouble("3.5") != 3.5 || jInt64("42") != 42 {
		t.Error("jDouble/jInt64 string coercion")
	}
}

func TestCreditRowsContainerPaths(t *testing.T) {
	row := map[string]interface{}{"PackageCode": "TCACA_x", "CycleCapacityRemain": float64(10)}
	for _, path := range [][]string{
		{"Accounts"},
		{"data", "Accounts"},
		{"data", "data", "Accounts"},
		{"Response", "Data", "Accounts"},
		{"data", "data", "Response", "Data", "Accounts"},
		{"data", "packages"},
	} {
		env := benefitEnvelope{raw: map[string]interface{}{"code": float64(0)}}
		cur := interface{}(env.raw)
		// 构造嵌套：按 path 从 raw 开始逐层包
		root := map[string]interface{}{}
		node := root
		for i, k := range path {
			if i == len(path)-1 {
				node[k] = []interface{}{row}
			} else {
				next := map[string]interface{}{}
				node[k] = next
				node = next
			}
		}
		env2 := benefitEnvelope{raw: root}
		rows := creditRows(env2)
		if len(rows) != 1 || rows[0]["PackageCode"] != "TCACA_x" {
			t.Errorf("creditRows path %v: got %d rows", path, len(rows))
		}
		_ = cur
	}
}

// newBenefitTestServer 起一个按路径分发 JSON 的假官网
type routeMap map[string]func(r *http.Request) (int, string)

func newBenefitTestServer(t *testing.T, routes routeMap) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handler, ok := routes[r.URL.Path]
		if !ok {
			w.WriteHeader(404)
			return
		}
		code, body := handler(r)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_, _ = w.Write([]byte(body))
	}))
	benefitBaseURLOverride = srv.URL
	t.Cleanup(func() {
		benefitBaseURLOverride = ""
		srv.Close()
	})
	return srv
}

func testCredentials() apiCredentials {
	return apiCredentials{
		UserID: "uid-1", Nickname: "测试账号", AccessToken: "at-1",
		RefreshToken: "rt-1", Domain: "www.codebuddy.cn",
	}
}

func TestFetchAccountCreditMerge(t *testing.T) {
	summaryJSON := `{"code":0,"data":{"Accounts":[
		{"PackageCode":"TCACA_A","PackageName":"体验包","CycleCapacitySize":100,"CycleCapacityRemain":30.5,
		 "DeductionEndTime":1789600000},
		{"PackageCode":"TCACA_B","PackageName":"免费包","CycleCapacitySize":50,"CycleCapacityRemain":50,
		 "DeductionEndTime":"2026-09-20 00:00:00"}]}}`
	paidJSON := `{"code":0,"data":{"Accounts":[
		{"PackageCode":"TCACA_A","PackageName":"体验包","CycleCapacitySize":100,"CycleCapacityRemain":30.5,
		 "DeductionEndTime":1789600000}]}}`
	freeJSON := `{"code":0,"data":{"packages":[]}}`
	oldJSON := `{"code":0,"data":{"data":{"Response":{"Data":{"Accounts":[]}}}}}`
	newBenefitTestServer(t, routeMap{
		"/billing/meter/get-user-resource-summary":       func(*http.Request) (int, string) { return 200, summaryJSON },
		"/billing/meter/get-user-resource-paid-packages": func(*http.Request) (int, string) { return 200, paidJSON },
		"/billing/meter/get-user-resource-free-packages": func(*http.Request) (int, string) { return 200, freeJSON },
		"/v2/billing/meter/get-user-resource":            func(*http.Request) (int, string) { return 200, oldJSON },
	})

	credit := fetchAccountCredit(testCredentials())
	if credit.Error != "" {
		t.Fatalf("unexpected error: %s", credit.Error)
	}
	// TCACA_A 在 summary 与 paid 各出现一次、同 code 同到期 → 去重为 1 条；TCACA_B 1 条
	if len(credit.Resources) != 2 {
		t.Fatalf("resources = %d, want 2 (merge+dedupe)", len(credit.Resources))
	}
	if credit.TotalRemaining != 80.5 {
		t.Errorf("TotalRemaining = %v, want 80.5", credit.TotalRemaining)
	}
	if credit.TotalCapacity != 150 {
		t.Errorf("TotalCapacity = %v, want 150", credit.TotalCapacity)
	}
	// TCACA_B 到期 2026-09-20，7 天内 → expiringSoon
	if credit.ExpiringSoonRemaining <= 0 {
		t.Errorf("ExpiringSoonRemaining = %v, want > 0", credit.ExpiringSoonRemaining)
	}
	if credit.SooonestExpireAtMS == 0 {
		t.Error("soonestExpireAt should be set")
	}
}

func TestFetchAccountCreditAllFailThenPartial(t *testing.T) {
	var calls int32
	newBenefitTestServer(t, routeMap{
		"/billing/meter/get-user-resource-summary": func(*http.Request) (int, string) {
			if atomic.AddInt32(&calls, 1) <= 1 {
				return 500, `{}`
			}
			return 200, `{"code":0,"data":{"Accounts":[{"PackageCode":"X","CycleCapacityRemain":5}]}}`
		},
		"/billing/meter/get-user-resource-paid-packages": func(*http.Request) (int, string) { return 500, `{}` },
		"/billing/meter/get-user-resource-free-packages": func(*http.Request) (int, string) { return 500, `{}` },
		"/v2/billing/meter/get-user-resource":            func(*http.Request) (int, string) { return 500, `{}` },
	})
	// 第一轮 4 个全挂 → 退避 1.5s 重试一轮 → summary 成功
	credit := fetchAccountCredit(testCredentials())
	if credit.Error != "" {
		t.Fatalf("expected retry to succeed, got error: %s", credit.Error)
	}
	if len(credit.Resources) != 1 || credit.TotalRemaining != 5 {
		t.Errorf("credit = %+v", credit)
	}
}

func TestCheckinAlreadyByStatus(t *testing.T) {
	var departCalled int32
	newBenefitTestServer(t, routeMap{
		"/v2/billing/meter/checkin-activity-status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"today_checked_in":true}}`
		},
		"/v2/billing/meter/daily-checkin": func(*http.Request) (int, string) {
			atomic.AddInt32(&departCalled, 1)
			return 200, `{"code":0}`
		},
	})
	o := runCheckin(testCredentials())
	if o.Result != "already" {
		t.Errorf("result = %s, want already", o.Result)
	}
	if departCalled != 0 {
		t.Error("daily-checkin should not be called when status says checked in")
	}
}

func TestCheckinAlreadyByText(t *testing.T) {
	newBenefitTestServer(t, routeMap{
		"/v2/billing/meter/checkin-activity-status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"today_checked_in":false}}`
		},
		"/v2/billing/meter/daily-checkin": func(*http.Request) (int, string) {
			// 契约：失败文案含「已签到」或小写含 repeat → already
			return 200, `{"code":500,"message":"repeat checkin, already signed today"}`
		},
	})
	o := runCheckin(testCredentials())
	if o.Result != "already" {
		t.Errorf("result = %s, want already (text contains repeat)", o.Result)
	}
}

func TestCheckinSuccessAndError(t *testing.T) {
	newBenefitTestServer(t, routeMap{
		"/v2/billing/meter/checkin-activity-status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"today_checked_in":false}}`
		},
		"/v2/billing/meter/daily-checkin": func(*http.Request) (int, string) {
			return 200, `{"code":0}`
		},
	})
	if o := runCheckin(testCredentials()); o.Result != "success" {
		t.Errorf("result = %s, want success", o.Result)
	}

	newBenefitTestServer(t, routeMap{
		"/v2/billing/meter/checkin-activity-status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{}}`
		},
		"/v2/billing/meter/daily-checkin": func(*http.Request) (int, string) {
			return 200, `{"code":500,"message":"余额不足"}`
		},
	})
	if o := runCheckin(testCredentials()); o.Result != "error" || o.Message != "余额不足" {
		t.Errorf("result = %s message = %s, want error/余额不足", o.Result, o.Message)
	}
}

func TestTravelStateMachine(t *testing.T) {
	run := func(routes routeMap) TravelCycleResult {
		newBenefitTestServer(t, routes)
		return runTravelCycle(testCredentials())
	}

	// idle → depart（取第一个地点）
	r := run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"idle","daily_limit_reached":false}}`
		},
		"/activity/growth/buddy/travel/config": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"enabled":true,"locations":[{"id":3,"name":"雪山"}]}}`
		},
		"/activity/growth/buddy/travel/depart": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"traveling"}}`
		},
	})
	if r.Action != "depart" || r.State != "traveling" {
		t.Errorf("idle → %s/%s, want depart/traveling", r.Action, r.State)
	}

	// arrived → claim，奖励取 claim 响应
	r = run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"arrived","record_id":77,"reward_credit":2}}`
		},
		"/activity/growth/buddy/travel/claim": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"reward_credit":3.5}}`
		},
	})
	if r.Action != "claim" || !r.Claimed || r.RewardCredit != 3.5 {
		t.Errorf("arrived → %+v, want claim 3.5", r)
	}

	// traveling → wait
	r = run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"traveling","location":{"name":"海边"}}}`
		},
	})
	if r.Action != "wait" || r.Message != "海边" {
		t.Errorf("traveling → %+v, want wait", r)
	}

	// idle + daily_limit → skip daily-limit（claimed=true，不入日志）
	r = run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"idle","daily_limit_reached":true}}`
		},
	})
	if r.Action != "skip" || r.Skip != "daily-limit" || !r.Claimed {
		t.Errorf("daily-limit → %+v", r)
	}
	if shouldLogTravel(r) {
		t.Error("daily-limit should not be logged")
	}

	// no active buddy → skip no-buddy，可重试、不入「已完成」
	r = run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"idle"}}`
		},
		"/activity/growth/buddy/travel/config": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"locations":[{"id":1,"name":"草原"}]}}`
		},
		"/activity/growth/buddy/travel/depart": func(*http.Request) (int, string) {
			return 200, `{"code":500,"message":"no active buddy"}`
		},
	})
	if r.Action != "skip" || r.Skip != "no-buddy" {
		t.Errorf("no-buddy → %+v", r)
	}

	// 429 限流 → skip error（不能当成 daily-limit）
	r = run(routeMap{
		"/activity/growth/buddy/travel/status": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"state":"idle"}}`
		},
		"/activity/growth/buddy/travel/config": func(*http.Request) (int, string) {
			return 200, `{"code":0,"data":{"locations":[{"id":1,"name":"草原"}]}}`
		},
		"/activity/growth/buddy/travel/depart": func(*http.Request) (int, string) {
			return 429, `{}`
		},
	})
	if r.Skip != "error" || !shouldLogTravel(r) {
		t.Errorf("429 → %+v, want retryable skip=error", r)
	}
}

func TestTokenRefreshOn401(t *testing.T) {
	// token 刷新端点固定在 codebuddy.cn —— 测试里注入到本地假服务器
	var refreshCalled int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/token-refresh" {
			atomic.AddInt32(&refreshCalled, 1)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"code":0,"data":{"accessToken":"at-2","refreshToken":"rt-2"}}`))
			return
		}
		// 业务接口：第一次 401，之后要求带上新 token
		if r.Header.Get("Authorization") == "Bearer at-2" {
			w.WriteHeader(200)
			_, _ = w.Write([]byte(`{"code":0,"data":{"today_checked_in":false}}`))
			return
		}
		w.WriteHeader(401)
		_, _ = w.Write([]byte(`{"code":401,"message":"expired"}`))
	}))
	oldBase, oldRefresh := benefitBaseURLOverride, benefitTokenRefreshURL
	benefitBaseURLOverride = srv.URL
	benefitTokenRefreshURL = srv.URL + "/token-refresh"
	t.Cleanup(func() {
		benefitBaseURLOverride, benefitTokenRefreshURL = oldBase, oldRefresh
		srv.Close()
	})

	o := runCheckin(testCredentials())
	if o.Result != "success" {
		t.Errorf("result = %s (%s), want success after refresh+retry", o.Result, o.Message)
	}
	if refreshCalled != 1 {
		t.Errorf("refresh called %d times, want 1", refreshCalled)
	}
}

func TestWAFBlockedIsHardFail(t *testing.T) {
	newBenefitTestServer(t, routeMap{
		"/v2/billing/meter/checkin-activity-status": func(*http.Request) (int, string) {
			return 200, `{"code":10085,"message":"forbidden"}`
		},
	})
	o := runCheckin(testCredentials())
	// 状态接口 10085 → env.isSuccess=false → continue → 提交签到也会 404/无路由 → error
	// 关键断言：不触发 panic，且有明确 error 结果
	if o.Result != "error" {
		t.Errorf("result = %s, want error", o.Result)
	}
}

func TestDueForDaily(t *testing.T) {
	cfg := defaultBenefitAutoConfig() // dailyHour = 9
	at10 := time.Date(2026, 9, 14, 10, 0, 0, 0, time.Local)
	at8 := time.Date(2026, 9, 14, 8, 0, 0, 0, time.Local)

	if !cfg.dueForDaily("", at10) {
		t.Error("10 点且今天没跑过 → 应补跑")
	}
	if cfg.dueForDaily("", at8) {
		t.Error("8 点未到 → 不跑")
	}
	if cfg.dueForDaily("2026-09-14", at10) {
		t.Error("今天已跑 → 不重复")
	}
	// 0 点档：跨日立即可跑
	cfg0 := cfg
	cfg0.DailyHour = 0
	midnight := time.Date(2026, 9, 15, 0, 5, 0, 0, time.Local)
	if !cfg0.dueForDaily("2026-09-14", midnight) {
		t.Error("0 点档跨日 → 应跑")
	}
}

func TestBenefitConfigRoundtrip(t *testing.T) {
	dir := t.TempDir()
	// 临时替换福利目录：写进 benefitDir 是包级函数 —— 用注入变量
	oldDir := benefitDirOverride
	benefitDirOverride = dir
	t.Cleanup(func() { benefitDirOverride = dir0(oldDir) })

	cfg := defaultBenefitAutoConfig()
	cfg.AutoCheckin = true
	cfg.DailyHour = 22
	cfg.save()
	got := loadBenefitAutoConfig()
	if got.DailyHour != 22 || !got.AutoCheckin || !got.AutoRefreshCredits {
		t.Errorf("roundtrip = %+v", got)
	}
	// 非法值钳制走 SaveBenefitConfig 的校验；这里只验 load 边界
	raw := map[string]interface{}{"dailyHour": float64(99), "refreshIntervalMinutes": float64(0)}
	data, _ := json.Marshal(raw)
	writeJSONFile(benefitFile("auto_benefits.json"), raw)
	_ = data
	got2 := loadBenefitAutoConfig()
	if got2.DailyHour != 9 || got2.RefreshIntervalMin != 10 {
		t.Errorf("invalid values should fall back to defaults, got %+v", got2)
	}
}

// TestLogKeyNamesFollowMacContract 守住跨平台日志的键名契约（2026-09-14）。
//
// Mac 端读日志走 JSONSerialization 直接查字典，大小写敏感且不认别名 ——
// 一旦写成 accountID / atMS / rewardCredit，同一份文件在 Mac 版上一条都读不出来
// （当时 checkin_logs.json 的 25 条签到记录在 Mac 上全部不可见）。
// 因此契约是：写出用 Mac 命名，读入必须兼容旧命名。
func TestLogKeyNamesFollowMacContract(t *testing.T) {
	checkin, err := json.Marshal(CheckinOutcome{
		AccountID: "u1", AccountName: "n1", Result: "success", Message: "m", AtMS: 1234,
	})
	if err != nil {
		t.Fatalf("marshal checkin: %v", err)
	}
	for _, want := range []string{`"accountId"`, `"ts"`} {
		if !strings.Contains(string(checkin), want) {
			t.Errorf("checkin 写出缺少 %s：%s", want, checkin)
		}
	}
	for _, banned := range []string{`"accountID"`, `"atMS"`} {
		if strings.Contains(string(checkin), banned) {
			t.Errorf("checkin 仍在写旧键名 %s：%s", banned, checkin)
		}
	}

	travel, err := json.Marshal(TravelLogEntry{
		AccountID: "u1", Action: "depart", State: "traveling", RewardCredit: 1.5, AtMS: 1234,
	})
	if err != nil {
		t.Fatalf("marshal travel: %v", err)
	}
	for _, want := range []string{`"accountId"`, `"ts"`, `"reward"`} {
		if !strings.Contains(string(travel), want) {
			t.Errorf("travel 写出缺少 %s：%s", want, travel)
		}
	}
	for _, banned := range []string{`"accountID"`, `"atMS"`, `"rewardCredit"`} {
		if strings.Contains(string(travel), banned) {
			t.Errorf("travel 仍在写旧键名 %s：%s", banned, travel)
		}
	}

	// 旧键名（Windows 早期版本写入）必须仍能读出来
	var legacyCheckin CheckinOutcome
	legacyCheckinJSON := `{"accountID":"u2","accountName":"n2","result":"already","message":"mm","atMS":5678}`
	if err := json.Unmarshal([]byte(legacyCheckinJSON), &legacyCheckin); err != nil {
		t.Fatalf("unmarshal legacy checkin: %v", err)
	}
	if legacyCheckin.AccountID != "u2" || legacyCheckin.AtMS != 5678 {
		t.Errorf("旧键名 checkin 未兼容：%+v", legacyCheckin)
	}

	var legacyTravel TravelLogEntry
	legacyTravelJSON := `{"accountID":"u2","action":"claim","state":"arrived","rewardCredit":2.5,"atMS":5678}`
	if err := json.Unmarshal([]byte(legacyTravelJSON), &legacyTravel); err != nil {
		t.Fatalf("unmarshal legacy travel: %v", err)
	}
	if legacyTravel.AccountID != "u2" || legacyTravel.AtMS != 5678 || legacyTravel.RewardCredit != 2.5 {
		t.Errorf("旧键名 travel 未兼容：%+v", legacyTravel)
	}

	// Mac 写的新键名同样要能读（两端互读的核心路径）
	var newCheckin CheckinOutcome
	if err := json.Unmarshal([]byte(`{"accountId":"u3","result":"success","ts":999}`), &newCheckin); err != nil {
		t.Fatalf("unmarshal new checkin: %v", err)
	}
	if newCheckin.AccountID != "u3" || newCheckin.AtMS != 999 {
		t.Errorf("新键名 checkin 读取异常：%+v", newCheckin)
	}
}
