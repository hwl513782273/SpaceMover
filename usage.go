package main

// usage.go — 用量扫描（转录 jsonl）：口径与 Mac 版一致
// token = message.usage（snake_case），缺了退 providerData.usage（camelCase），二选一不叠加
// credit = providerData.rawUsage.credit；model = providerData.model → requestModelName → message.model
// 缓存 = <SpaceMover 数据目录>/token_usage.json（目录见 paths.go 的 spaceMoverDataDir），
//        按 (size, mtime) 增量复用

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
)

type UsageDay struct {
	Key       string  `json:"key"` // 2026-09-14
	Requests  int64   `json:"requests"`
	Input     float64 `json:"input"`
	Output    float64 `json:"output"`
	CacheRead float64 `json:"cacheRead"`
	Total     float64 `json:"total"`
	Credit    float64 `json:"credit"`
}

type UsageModelRow struct {
	Name     string  `json:"name"`
	Requests int64   `json:"requests"`
	Tokens   float64 `json:"tokens"`
	Credit   float64 `json:"credit"`
	Fraction float64 `json:"fraction"`
}

type UsageModelDay struct {
	Model string               `json:"model"`
	Days  map[string][]float64 `json:"days"` // dayKey -> [requests, tokens, credit]
}

type UsageResult struct {
	GeneratedAt   string          `json:"generatedAt"`
	Platform      string          `json:"platform"`
	FileCount     int             `json:"fileCount"`
	HitCount      int64           `json:"hitCount"`
	ReusedFiles   int             `json:"reusedFiles"`
	Days          []UsageDay      `json:"days"`
	Models        []UsageModelRow `json:"models"`
	ModelDays     []UsageModelDay `json:"modelDays"`
	TotalTokens   float64         `json:"totalTokens"`
	TotalCredit   float64         `json:"totalCredit"`
	TotalRequests int64           `json:"totalRequests"`
	CacheHitRate  float64         `json:"cacheHitRate"`
}

// ---- 缓存结构 ----

type fileCacheEntry struct {
	Size      int64                           `json:"size"`
	Mtime     int64                           `json:"mtime"`
	Days      map[string][]float64            `json:"days"`      // day -> [requests, input, output, cacheRead, total, credit]
	ModelDays map[string]map[string][]float64 `json:"modelDays"` // model -> day -> [requests, tokens, credit]
}

type usageCache struct {
	Version  int                        `json:"version"`
	Platform string                     `json:"platform"` // 写入方的 runtime.GOOS，防跨平台误读
	Files    map[string]*fileCacheEntry `json:"files"`
}

const usageCacheVersion = 4

// usageCachePathOverride 仅供单测注入，避免测试写真实数据目录（生产代码不改）。
var usageCachePathOverride string

func cachePath() string {
	if usageCachePathOverride != "" {
		return usageCachePathOverride
	}
	return filepath.Join(spaceMoverDataDir(), "token_usage.json")
}

func loadCache() *usageCache {
	c := &usageCache{Version: usageCacheVersion, Platform: runtime.GOOS, Files: map[string]*fileCacheEntry{}}
	data, err := os.ReadFile(cachePath())
	if err != nil {
		return c
	}
	var raw usageCache
	// 双闸门：版本不匹配（格式变了）或 platform 不匹配（被别的平台的实现写过）→ 整包作废，全部重扫
	if json.Unmarshal(data, &raw) != nil || raw.Version != usageCacheVersion || raw.Platform != runtime.GOOS {
		return c
	}
	return &raw
}

func saveCache(c *usageCache) {
	os.MkdirAll(filepath.Dir(cachePath()), 0o755)
	c.Version = usageCacheVersion
	c.Platform = runtime.GOOS
	data, err := json.Marshal(c)
	if err != nil {
		return
	}
	os.WriteFile(cachePath(), data, 0o644)
}

// ---- 单行解析 ----

func num(m map[string]interface{}, keys ...string) float64 {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			switch t := v.(type) {
			case float64:
				return t
			case int64:
				return float64(t)
			}
		}
	}
	return 0
}

func str(m map[string]interface{}, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k].(string); ok && v != "" {
			return v
		}
	}
	return ""
}

// dayKeyFrom 兼容毫秒整数与 ISO 字符串两种 timestamp
func dayKeyFrom(ts string) string {
	if ts == "" {
		return ""
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02T15:04:05.000Z", "2006-01-02 15:04:05"} {
		if tt, err := time.Parse(layout, ts); err == nil {
			return tt.Local().Format("2006-01-02")
		}
	}
	if len(ts) >= 10 && ts[4] == '-' && ts[7] == '-' {
		return ts[:10]
	}
	return ""
}

func dayKeyFromAny(v interface{}) string {
	switch t := v.(type) {
	case float64:
		ms := int64(t)
		if ms > 1e18 { // 微秒/纳秒兜底
			ms /= 1000
		}
		return time.UnixMilli(ms).Local().Format("2006-01-02")
	case string:
		return dayKeyFrom(t)
	}
	return ""
}

// parseLine 解析一条转录记录，返回是否有用量数据
func parseLine(line []byte, day *string, req *int64, input, output, cacheRead, credit *float64, model *string) bool {
	var m map[string]interface{}
	if json.Unmarshal(line, &m) != nil {
		return false
	}
	if d := dayKeyFromAny(m["timestamp"]); d != "" {
		*day = d
	}

	msg, _ := m["message"].(map[string]interface{})
	pd, _ := m["providerData"].(map[string]interface{})

	// 积分
	if pd != nil {
		if ru, ok := pd["rawUsage"].(map[string]interface{}); ok {
			*credit += num(ru, "credit")
		}
	}

	// token：message.usage（snake_case）优先，缺了退 providerData.usage（camelCase）
	taken := false
	if msg != nil {
		if u, ok := msg["usage"].(map[string]interface{}); ok {
			i := num(u, "input_tokens")
			o := num(u, "output_tokens")
			c := num(u, "cache_read_input_tokens")
			if i > 0 || o > 0 || c > 0 {
				*input += i
				*output += o
				*cacheRead += c
				*req++
				taken = true
			}
		}
	}
	if !taken && pd != nil {
		if u, ok := pd["usage"].(map[string]interface{}); ok {
			i := num(u, "inputTokens", "input_tokens")
			o := num(u, "outputTokens", "output_tokens")
			c := num(u, "cacheReadTokens", "cacheReadInputTokens", "cache_read_tokens")
			if i > 0 || o > 0 || c > 0 {
				*input += i
				*output += o
				*cacheRead += c
				*req++
			}
		}
	}
	if !taken {
		if *credit != 0 {
			// 只有积分没有 token 的请求也算一条
			*req++
		}
		return *credit != 0 || *input > 0 || *output > 0
	}

	// 模型
	mm := ""
	if pd != nil {
		mm = str(pd, "model")
		if mm == "" {
			mm = str(pd, "requestModelName")
		}
	}
	if mm == "" && msg != nil {
		mm = str(msg, "model")
	}
	if mm == "" {
		mm = "未知模型"
	}
	*model = mm
	return true
}

// scanFile 扫描单个 jsonl，产出该文件的聚合
func scanFile(path string) (*fileCacheEntry, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	entry := &fileCacheEntry{
		Days:      map[string][]float64{},
		ModelDays: map[string]map[string][]float64{},
	}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 1024*1024), 64*1024*1024)
	for sc.Scan() {
		line := sc.Bytes()
		if len(line) == 0 {
			continue
		}
		var day string
		var req int64
		var input, output, cacheRead, credit float64
		var model string
		if parseLine(line, &day, &req, &input, &output, &cacheRead, &credit, &model) {
			if day == "" {
				day = "未知日期"
			}
			d := entry.Days[day]
			if d == nil {
				d = make([]float64, 6)
			}
			d[0] += float64(req)
			d[1] += input
			d[2] += output
			d[3] += cacheRead
			d[4] += input + output
			d[5] += credit
			entry.Days[day] = d

			if model != "" {
				md := entry.ModelDays[model]
				if md == nil {
					md = map[string][]float64{}
				}
				m := md[day]
				if m == nil {
					m = make([]float64, 3)
				}
				m[0] += float64(req)
				m[1] += input + output
				m[2] += credit
				md[day] = m
				entry.ModelDays[model] = md
			}
		}
	}
	return entry, sc.Err()
}

// ScanUsage 全量增量扫描（force=true 忽略缓存）
func (a *App) ScanUsage(force bool) (UsageResult, error) {
	res := UsageResult{Platform: runtime.GOOS, GeneratedAt: time.Now().Format("2006/1/2 15:04:05")}
	projects := projectsPath()
	if _, err := os.Stat(projects); err != nil {
		return res, fmt.Errorf("找不到转录目录：%s", projects)
	}

	cache := loadCache()
	if force {
		cache = &usageCache{Version: usageCacheVersion, Platform: runtime.GOOS, Files: map[string]*fileCacheEntry{}}
	}

	var files []string
	filepath.Walk(projects, func(path string, info os.FileInfo, err error) error {
		if err != nil || info == nil || info.IsDir() {
			return nil
		}
		if strings.HasSuffix(strings.ToLower(path), ".jsonl") {
			files = append(files, path)
		}
		return nil
	})
	res.FileCount = len(files)

	// 汇总容器
	dayAgg := map[string][]float64{}              // day -> [requests, input, output, cacheRead, total, credit]
	modelAgg := map[string]map[string][]float64{} // model -> day -> [requests, tokens, credit]

	for _, path := range files {
		info, err := os.Stat(path)
		if err != nil {
			continue
		}
		entry := cache.Files[path]
		if entry != nil && entry.Size == info.Size() && entry.Mtime == info.ModTime().UnixNano() {
			res.ReusedFiles++
		} else {
			entry, err = scanFile(path)
			if err != nil {
				continue
			}
			// ⚠️ 必须回填指纹：scanFile 只产出聚合，不写 Size/Mtime。
			// 漏了这一步缓存里恒为 0，下次比对永远不命中 → 每次启动都全量重扫。
			entry.Size = info.Size()
			entry.Mtime = info.ModTime().UnixNano()
			cache.Files[path] = entry
		}
		for day, d := range entry.Days {
			agg := dayAgg[day]
			if agg == nil {
				agg = make([]float64, 6)
			}
			for i := 0; i < 6; i++ {
				agg[i] += d[i]
			}
			dayAgg[day] = agg
		}
		for model, md := range entry.ModelDays {
			if modelAgg[model] == nil {
				modelAgg[model] = map[string][]float64{}
			}
			for day, m := range md {
				agg := modelAgg[model][day]
				if agg == nil {
					agg = make([]float64, 3)
				}
				for i := 0; i < 3; i++ {
					agg[i] += m[i]
				}
				modelAgg[model][day] = agg
			}
		}
	}
	saveCache(cache)

	// days 排序输出
	keys := make([]string, 0, len(dayAgg))
	for k := range dayAgg {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var totalTokens, totalCredit float64
	var totalRequests, hits int64
	var totalInput, totalCacheRead float64
	for _, k := range keys {
		d := dayAgg[k]
		res.Days = append(res.Days, UsageDay{
			Key: k, Requests: int64(d[0]), Input: d[1], Output: d[2],
			CacheRead: d[3], Total: d[4], Credit: d[5],
		})
		totalRequests += int64(d[0])
		totalTokens += d[4]
		totalCredit += d[5]
		totalInput += d[1]
		totalCacheRead += d[3]
		hits += int64(d[0])
	}
	res.TotalTokens = totalTokens
	res.TotalCredit = totalCredit
	res.TotalRequests = totalRequests
	res.HitCount = hits
	if totalInput > 0 {
		res.CacheHitRate = totalCacheRead / totalInput
	}

	// 模型聚合（全时段）
	type mrow struct {
		name     string
		requests int64
		tokens   float64
		credit   float64
	}
	var rows []mrow
	modelDayOut := []UsageModelDay{}
	for model, md := range modelAgg {
		r := mrow{name: model}
		out := UsageModelDay{Model: model, Days: map[string][]float64{}}
		for day, m := range md {
			out.Days[day] = m
			r.requests += int64(m[0])
			r.tokens += m[1]
			r.credit += m[2]
		}
		rows = append(rows, r)
		modelDayOut = append(modelDayOut, out)
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].tokens > rows[j].tokens })
	for _, r := range rows {
		frac := 0.0
		if totalTokens > 0 {
			frac = r.tokens / totalTokens
		}
		res.Models = append(res.Models, UsageModelRow{
			Name: r.name, Requests: r.requests, Tokens: r.tokens, Credit: r.credit, Fraction: frac,
		})
	}
	res.ModelDays = modelDayOut
	return res, nil
}
