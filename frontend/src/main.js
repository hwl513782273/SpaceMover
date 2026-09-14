import './app.css';

import { DetectEnvironment, GetAccounts, GetSessions, ScanUsage,
    TransferDefaultExportName, TransferPickExportFile, TransferExport,
    TransferPickArchive, TransferPreview, TransferCancelPreview, TransferExecute,
    IsWorkBuddyRunning, ListSwitchIdentities, SwitchAccount,
    GetBenefitState, SaveBenefitConfig, RefreshCredits, CheckInAll, RunTravelAll } from '../wailsjs/go/main/App';
import { EventsOn } from '../wailsjs/runtime/runtime';

// ---------- 状态 ----------
const state = {
    tab: 'sessions',
    env: null,
    accounts: [],
    sessions: [],
    accountFilter: '',
    search: '',
    usage: null,          // ScanUsage 结果
    usageLoading: false,
    usageMetric: 'token', // token | credit
    usageRange: '近30天',
    modelFilter: '',
    benefits: {
        data: null,          // GetBenefitState 结果
        loading: false,      // 任一福利动作进行中（后端 busy）
        note: '', problem: '',
    },
    transfer: {
        accountFilter: '',
        scopeWhole: false,  // 默认勾选会话（2026-09-14 用户拍板：两端一致）
        sessions: [],       // {id,title,updatedAt,selected}
        sessionsLoading: false,
        exportBusy: false,
        preview: null,      // TransferPreviewResult
        mapping: {},        // 源 cwd → 本机 slug/cwd（可编辑）
        choices: {},        // sessionID → true(用包内/导入) | false(保留本机/跳过)
        importBusy: false,
        result: null,
        note: '',
        problem: '',
    },
};

const NAV = [
    { id: 'space', label: '空间迁移', icon: '<path d="M4 7h13l-3-3M20 17H7l3 3" stroke="currentColor" stroke-width="1.7" fill="none" stroke-linecap="round" stroke-linejoin="round"/>' },
    { id: 'sessions', label: '对话', icon: '<path d="M4 5h16v10H9l-5 4V5z" stroke="currentColor" stroke-width="1.7" fill="none" stroke-linejoin="round"/>' },
    { id: 'accounts', label: '账号', icon: '<circle cx="9" cy="9" r="3.2" stroke="currentColor" stroke-width="1.7" fill="none"/><path d="M3.5 19c.8-3 3-4.5 5.5-4.5s4.7 1.5 5.5 4.5M16 6.5a3 3 0 1 1 0 5M17.5 14.8c1.8.5 2.9 1.8 3.4 3.7" stroke="currentColor" stroke-width="1.7" fill="none" stroke-linecap="round"/>' },
    { id: 'transfer', label: '会话转移', icon: '<path d="M8 7h12m0 0-3.5-3.5M20 7l-3.5 3.5M16 17H4m0 0 3.5-3.5M4 17l3.5 3.5" stroke="currentColor" stroke-width="1.7" fill="none" stroke-linecap="round" stroke-linejoin="round"/>' },
    { id: 'tokenUsage', label: 'Token 用量', icon: '<path d="M4 20V10M10 20V4M16 20v-8M22 20H2" stroke="currentColor" stroke-width="1.7" fill="none" stroke-linecap="round"/>' },
    { id: 'creditUsage', label: '积分用量', icon: '<rect x="3" y="6" width="18" height="13" rx="2.5" stroke="currentColor" stroke-width="1.7" fill="none"/><path d="M3 10.5h18" stroke="currentColor" stroke-width="1.7"/>' },
];

const TITLES = {
    space: ['空间迁移', 'Windows 语义的磁盘空间整理（下一版）'],
    sessions: ['对话', '读写 %USERPROFILE%\\.workbuddy\\workbuddy.db · 只读模式'],
    accounts: ['账号', '本机所有 WorkBuddy 账号'],
    transfer: ['会话转移', 'Mac ↔ Windows 双向互传 · .wbsession v1 包格式两端通用'],
    tokenUsage: ['Token 用量', '统计转录 jsonl · 与 Mac 版同口径'],
    creditUsage: ['积分用量', 'providerData.rawUsage.credit · 逐条请求实际消耗'],
};

const $ = (id) => document.getElementById(id);
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// ---------- 数值格式（与 Mac 版同口径） ----------
function fmtToken(n) {
    if (n >= 1e9) return (n / 1e9).toFixed(2) + 'B';
    if (n >= 1e6) return (n / 1e6).toFixed(1) + 'M';
    if (n >= 1e3) return (n / 1e3).toFixed(1) + 'K';
    return n % 1 === 0 ? String(n) : n.toFixed(2);
}
function fmtTokenCompact(n) {
    if (n >= 1e9) return (n / 1e9).toFixed(1) + 'B';
    if (n >= 1e6) return (n / 1e6).toFixed(0) + 'M';
    if (n >= 1e3) return (n / 1e3).toFixed(0) + 'K';
    return n % 1 === 0 ? String(n) : n.toFixed(1);
}
function fmtCredit(n) {
    if (n >= 1e4) return (n / 1e4).toFixed(2) + '万';
    if (n >= 100) return n.toFixed(1);
    return n.toFixed(2);
}
function fmtCreditCompact(n) {
    if (n >= 1e4) return (n / 1e4).toFixed(2) + '万';
    if (n >= 100) return n.toFixed(0);
    return n.toFixed(1);
}

// ---------- 导航 ----------
function renderNav() {
    $('nav').innerHTML = NAV.map((n) => `
        <button class="nav-item ${state.tab === n.id ? 'active' : ''}" data-tab="${n.id}">
            <svg viewBox="0 0 24 24">${n.icon}</svg><span>${n.label}</span>
        </button>`).join('');
    $('nav').querySelectorAll('.nav-item').forEach((btn) => {
        btn.onclick = () => switchTab(btn.dataset.tab);
    });
}

function switchTab(id) {
    state.tab = id;
    renderNav();
    const [t, s] = TITLES[id];
    $('page-title').textContent = t;
    $('page-subtitle').textContent = s;
    $('brand-sub').textContent = 'Windows 版 · ' + (state.env ? state.env.platform : '…');
    render();
}

function render() {
    const body = $('page-body');
    switch (state.tab) {
        case 'space': return renderPlaceholder(body, '空间迁移', 'macOS 版扫的是 /Applications 与应用沙盒；Windows 版将按 C 盘大文件 / 大目录扫描重新设计，下一版提供。');
        case 'sessions': return renderSessions(body);
        case 'accounts': return renderAccounts(body);
        case 'transfer': return renderTransfer(body);
        case 'tokenUsage': return renderUsage(body, 'token');
        case 'creditUsage': return renderUsage(body, 'credit');
    }
}

function renderPlaceholder(body, title, text) {
    body.innerHTML = `<div class="card"><div class="placeholder">
        <h3 style="margin-bottom:8px">${esc(title)} · 即将支持</h3>
        <p>${esc(text)}</p></div></div>`;
}

// ---------- 对话页 ----------
async function renderSessions(body) {
    body.innerHTML = `<div class="card"><div class="row" style="margin-bottom:10px">
        <select id="acc-filter" class="text"><option value="">全部账号</option></select>
        <input id="q" class="text" placeholder="搜索标题或项目路径…" style="flex:1;max-width:340px" value="${esc(state.search)}"/>
        <span class="spacer"></span><span class="muted" id="sess-count"></span></div>
        <div id="sess-table" class="muted">加载中…</div></div>`;

    if (!state.env?.databaseExists) {
        $('sess-table').innerHTML = `<div class="placeholder">未找到会话数据库（${esc(state.env?.databasePath || '%USERPROFILE%\\.workbuddy\\workbuddy.db')}）<br>请确认本机已安装并登录过 WorkBuddy。</div>`;
        return;
    }
    const sel = $('acc-filter');
    state.accounts.forEach((a) => {
        const opt = document.createElement('option');
        opt.value = a.id;
        opt.textContent = a.isCurrent ? `${a.nickname}（当前）` : a.nickname;
        if (a.id === state.accountFilter) opt.selected = true;
        sel.appendChild(opt);
    });
    if (!state.accounts.some((a) => a.id === state.accountFilter)) state.accountFilter = '';
    sel.value = state.accountFilter;
    sel.onchange = () => { state.accountFilter = sel.value; loadSessions(); };
    $('q').oninput = debounce(() => { state.search = $('q').value; loadSessions(); }, 300);
    await loadSessions();
}

async function loadSessions() {
    try {
        state.sessions = (await GetSessions(state.accountFilter, state.search, false)) || [];
    } catch (e) {
        $('sess-table').innerHTML = `<div class="placeholder">读取失败：${esc(e)}</div>`;
        return;
    }
    $('sess-count').textContent = `${state.sessions.length} 条`;
    $('sess-table').innerHTML = `<table class="list"><thead><tr>
        <th>标题</th><th>项目路径</th><th>状态</th><th class="num">更新时间</th></tr></thead><tbody>` +
        state.sessions.map((s) => `<tr>
            <td style="max-width:340px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.title)}">${esc(s.title)}</td>
            <td class="mono muted" style="max-width:260px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.cwd)}">${esc(s.cwd)}</td>
            <td>${s.deleted ? '<span class="chip orange">回收站</span>' : esc(s.status)}</td>
            <td class="num muted">${esc(s.UpdatedAt || s.updatedAt)}</td>
        </tr>`).join('') + '</tbody></table>';
}

// ---------- 账号页（总览 + 账号切换，与 Mac 端同规格） ----------
async function renderAccounts(body) {
    body.innerHTML = '<div class="card muted">加载中…</div>';
    let accounts = [];
    try { accounts = (await GetAccounts()) || []; } catch (e) {
        body.innerHTML = `<div class="card"><div class="placeholder">读取失败：${esc(e)}<br>${esc(state.env?.databasePath || '')}</div></div>`;
        return;
    }
    if (!accounts.length) {
        body.innerHTML = '<div class="card"><div class="placeholder">数据库里还没有任何会话。</div></div>';
        return;
    }
    let identities = [];
    try { identities = (await ListSwitchIdentities()) || []; } catch (e) { identities = []; }
    const idByUid = {};
    identities.forEach((it) => { idByUid[it.userID] = it; });

    const cards = accounts.map((a) => {
        const id = idByUid[a.id];
        const canSwitch = !a.isCurrent && !!id && id.hasToken;
        const switchHint = a.isCurrent ? '' : (!id
            ? 'title="本机没有该账号的登录身份，无法切换"'
            : (!id.hasToken ? 'title="该身份文件里没有登录凭据，无法切换"' : 'title="切换到这个账号（切换前会让你选择要带走哪些对话）"'));
        return `<div class="card">
            <div class="row">
                <div>
                    <div style="font-size:14px;font-weight:500">${esc(a.nickname)} ${a.isCurrent ? '<span class="chip green">当前账号</span>' : ''}</div>
                    <div class="muted mono" style="margin-top:3px">${esc(a.maskedID)}</div>
                    <div class="muted" style="margin-top:3px">${a.sessionCount} 个对话 · 上次使用 ${esc(a.lastActivity)}</div>
                    ${id && !a.isCurrent ? `<div class="muted" style="margin-top:3px">身份来源：${esc(id.sourceLabel)}${id.tokenExpiry ? ` · 凭据可用至 ${esc(id.tokenExpiry)}` : ''}</div>` : ''}
                </div>
                <span class="spacer"></span>
                ${!a.isCurrent ? `<button class="acc-switch" data-uid="${esc(a.id)}" data-name="${esc(a.nickname)}" ${canSwitch ? '' : 'disabled'} ${switchHint}>切换</button>` : ''}
            </div>
        </div>`;
    }).join('');
    body.innerHTML = cards + `<div id="acc-switch-panel"></div><div id="benefits-panel"></div>`;

    body.querySelectorAll('.acc-switch').forEach((btn) => {
        btn.onclick = () => openSwitchPanel(btn.dataset.uid, btn.dataset.name);
    });
    if (state.switchTarget) drawSwitchPanel();
    drawBenefitsSection();
}

async function openSwitchPanel(uid, name) {
    state.switchTarget = { uid, name };
    state.switchSessions = null;
    drawSwitchPanel();
    try {
        const cur = state.env?.currentUID || '';
        state.switchSessions = (await GetSessions(cur, '', false)) || [];
    } catch (e) { state.switchSessions = []; }
    state.switchSelected = new Set(state.switchSessions.map((s) => s.id)); // 默认全选（与 Mac 一致）
    drawSwitchPanel();
}

async function drawSwitchPanel() {
    const panel = $('acc-switch-panel');
    if (!panel) return;
    const t = state.switchTarget;
    if (!t) { panel.innerHTML = ''; return; }
    const identities = (await ListSwitchIdentities().catch(() => [])) || [];
    const id = identities.find((it) => it.userID === t.uid);
    const sessions = state.switchSessions;
    const n = state.switchSelected ? state.switchSelected.size : 0;

    panel.innerHTML = `<div class="card" style="border-color:var(--accent)">
        <h3>切换到「${esc(t.name)}」</h3>
        <p class="muted" style="margin-bottom:4px">WorkBuddy 会先被关闭，再改用「${esc(t.name)}」的登录身份重新打开。</p>
        ${id ? `<p class="muted" style="margin-bottom:4px">身份来源：${esc(id.sourceLabel)}${id.tokenExpiry ? ` · 该身份的登录凭据可用至 ${esc(id.tokenExpiry)}` : ''}。切换前会自动备份当前登录身份，随时可以切回来。</p>` : ''}
        <div class="row" style="margin:10px 0 6px">
            <div><b style="font-size:12px">要一起带过去的对话</b>
                <div class="muted">下面都是当前账号的对话；不勾选的会留在原账号，切回来后仍然看得到。</div></div>
            <span class="spacer"></span>
            <button id="sw-all">全选</button><button id="sw-none">全不选</button>
            <span class="muted">已选 ${n} / 共 ${(sessions || []).length}</span>
        </div>
        <div id="sw-list" class="muted">${sessions ? '' : '加载对话列表…'}</div>
        <div class="row" style="margin-top:12px">
            <button id="sw-cancel">取消</button>
            <button id="sw-run" class="primary">${n === 0 ? '只切换账号' : `切换并带走 ${n} 个对话`}</button>
            <span class="spacer"></span>
            <span class="muted">执行前会自动：备份数据库 → 备份登录身份 → 事务迁移 → 换身份 → 重开 WorkBuddy</span>
        </div>
        <div id="sw-status" style="margin-top:8px"></div>
    </div>`;
    if (!sessions) return;
    const list = $('sw-list');
    list.innerHTML = sessions.length === 0
        ? '<div class="placeholder">当前账号没有可带走的对话</div>'
        : `<table class="list"><tbody>${sessions.map((s, i) => `<tr>
            <td style="width:34px"><input type="checkbox" class="sw-sel" data-i="${i}" ${state.switchSelected.has(s.id) ? 'checked' : ''}/></td>
            <td style="max-width:420px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.title)}">${esc(s.title)}</td>
            <td class="muted num" style="white-space:nowrap">${esc(s.updatedAt || s.UpdatedAt || '')}</td></tr>`).join('')}</tbody></table>`;
    list.querySelectorAll('.sw-sel').forEach((cb) => {
        cb.onchange = () => {
            const s = sessions[+cb.dataset.i];
            if (cb.checked) state.switchSelected.add(s.id); else state.switchSelected.delete(s.id);
            drawSwitchPanelKeepList(cb);
        };
    });
    $('sw-all').onclick = () => { state.switchSelected = new Set(sessions.map((s) => s.id)); drawSwitchPanel(); };
    $('sw-none').onclick = () => { state.switchSelected = new Set(); drawSwitchPanel(); };
    $('sw-cancel').onclick = () => { state.switchTarget = null; state.switchSessions = null; state.switchSelected = null; drawSwitchPanel(); };
    $('sw-run').onclick = runSwitch;
}

// 勾选变化时只更新按钮文案与计数，不重画列表（避免滚动位置丢失）
function drawSwitchPanelKeepList(keepCb) {
    const t = state.switchTarget;
    const sessions = state.switchSessions || [];
    $('sw-run').textContent = state.switchSelected.size === 0 ? '只切换账号' : `切换并带走 ${state.switchSelected.size} 个对话`;
    const counters = document.querySelectorAll('#acc-switch-panel .row .muted');
    counters.forEach((el) => {
        if (el.textContent.startsWith('已选')) el.textContent = `已选 ${state.switchSelected.size} / 共 ${sessions.length}`;
    });
    if (keepCb) keepCb.focus();
}

async function runSwitch() {
    const t = state.switchTarget;
    if (!t) return;
    const ids = state.switchSelected ? Array.from(state.switchSelected) : [];
    if (!confirm(`即将切换到「${t.name}」${ids.length ? `，并带走 ${ids.length} 个对话` : ''}。\nWorkBuddy 将被关闭并重新打开；登录身份与数据库都会先自动备份。继续？`)) return;
    const status = $('sw-status');
    $('sw-run').disabled = true;
    status.innerHTML = '<span class="muted">正在切换…（停 WorkBuddy → 迁移对话 → 换身份 → 重开）</span>';
    try {
        const res = await SwitchAccount(t.uid, ids);
        let html = `<div class="row" style="flex-wrap:wrap;gap:6px">
            <span class="chip green">已切换到 ${esc(t.name)}</span>
            ${res.migrated ? `<span class="chip">带走对话 ${res.migrated}</span>` : ''}
            ${res.relaunched ? '<span class="chip green">WorkBuddy 已重开</span>' : '<span class="chip orange">请手动打开 WorkBuddy</span>'}
        </div>
        <p class="muted" style="margin-top:6px">身份备份：${esc(res.authBackupPath || '—')}${res.dbBackupPath ? `<br>数据库备份：${esc(res.dbBackupPath)}` : ''}</p>`;
        if (res.warnings?.length) {
            html += `<ul class="muted" style="margin:6px 0 0;padding-left:18px">${res.warnings.map((w) => `<li>${esc(w)}</li>`).join('')}</ul>`;
        }
        status.innerHTML = html;
        state.switchTarget = null;
        state.switchSessions = null;
        state.switchSelected = null;
        // 账号页数据已变化，延迟刷新整页
        setTimeout(() => { state.accounts = []; boot(); }, 2500);
    } catch (e) {
        status.innerHTML = `<div class="chip orange">切换失败：${esc(e)}</div>`;
        $('sw-run').disabled = false;
    }
}

// ---------- 用量页 ----------
async function renderUsage(body, metric) {
    state.usageMetric = metric;
    if (!state.usage && !state.usageLoading) {
        state.usageLoading = true;
        body.innerHTML = '<div class="card"><div class="placeholder">正在扫描转录（首次全量，之后走增量缓存）…</div></div>';
        try { state.usage = await ScanUsage(false); } catch (e) {
            body.innerHTML = `<div class="card"><div class="placeholder">扫描失败：${esc(e)}<br>转录目录：${esc(state.env?.projectsPath || '')}</div></div>`;
            state.usageLoading = false;
            return;
        }
        state.usageLoading = false;
    }
    drawUsage(body);
}

function localKey(d) {
    const p = (x) => String(x).padStart(2, '0');
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
}

function rangeDays() {
    const days = state.usage?.days || [];
    const byKey = {};
    days.forEach((d) => { byKey[d.key] = d; });
    const empty = (k) => ({ key: k, requests: 0, input: 0, output: 0, cacheRead: 0, total: 0, credit: 0 });
    const now = new Date();
    if (state.usageRange === '今天') {
        const k = localKey(now);
        return [byKey[k] || empty(k)];
    }
    const span = state.usageRange === '近7天' ? 7 : 30;
    const out = [];
    for (let i = span - 1; i >= 0; i--) {
        const d = new Date(now);
        d.setDate(now.getDate() - i);
        const k = localKey(d);
        out.push(byKey[k] || empty(k));  // 补零：没数据的天也占一格，横轴连续
    }
    return out;
}

function drawUsage(body) {
    const isToken = state.usageMetric === 'token';
    const u = state.usage;
    if (!u) return;
    const days = rangeDays();
    const sum = (arr, f) => arr.reduce((s, d) => s + f(d), 0);
    const fmt = isToken ? fmtToken : fmtCredit;
    const seg = (label, value, sub) => `<div class="summary-block"><div class="k">${label}</div>
        <div class="v">${fmt(value)}</div><div class="s">${sub}</div></div>`;

    body.innerHTML = `
    <div class="row" style="margin-bottom:12px">
        <div class="seg" id="range-seg">${['近30天', '近7天', '今天'].map((r) =>
            `<button data-r="${r}" class="${state.usageRange === r ? 'active' : ''}">${r}</button>`).join('')}</div>
        <span class="spacer"></span>
        <span class="muted">扫描 ${u.fileCount} 个转录 · 命中 ${u.hitCount} 条 · 统计于 ${esc(u.generatedAt)}</span>
    </div>
    <div class="summary-band">
        ${seg('总计（全时段）', isToken ? u.totalTokens : u.totalCredit, `${u.totalRequests} 次请求`)}
        ${seg('今天', isToken ? sum(rangeDaysOf('今天'), d => d.total) : sum(rangeDaysOf('今天'), d => d.credit), '本地日期')}
        ${seg('近 7 天', isToken ? sum(rangeDaysOf('近7天'), d => d.total) : sum(rangeDaysOf('近7天'), d => d.credit), '')}
        ${seg('近 30 天', isToken ? sum(rangeDaysOf('近30天'), d => d.total) : sum(rangeDaysOf('近30天'), d => d.credit), '')}
        ${isToken ? seg('缓存命中率', 0, '').replace(/<div class="v">.*?<\/div>/, `<div class="v">${(u.cacheHitRate * 100).toFixed(1)}%</div>`) : ''}
    </div>
    <div class="card">
        <div class="row" style="margin-bottom:6px">
            <h3 style="margin:0">每日${isToken ? ' Token' : '积分'}构成</h3><span class="spacer"></span>
            ${isToken ? modelSelectHTML() : ''}
        </div>
        <div class="legend" id="legend"></div>
        <div id="chart"></div>
        <div class="muted" style="margin-top:6px">${isToken ? '左轴: Token（每格 100M）' : '左轴: 积分'} · 蓝系堆叠与 Mac 版同风格</div>
    </div>
    <div class="card"><h3>用量分布（按模型）</h3><div id="dist"></div></div>`;

    $('range-seg').querySelectorAll('button').forEach((b) => {
        b.onclick = () => { state.usageRange = b.dataset.r; drawUsage(body); };
    });
    const mf = $('model-filter');
    if (mf) mf.onchange = () => { state.modelFilter = mf.value || ''; drawUsage(body); };
    drawChart(days, isToken);
    drawDist(days, isToken);
}

function rangeDaysOf(range) {
    const save = state.usageRange;
    state.usageRange = range;
    const r = rangeDays();
    state.usageRange = save;
    return r;
}

function modelSelectHTML() {
    const models = (state.usage?.models || []).map((m) => m.name);
    return `<select id="model-filter" class="text" style="max-width:220px">
        <option value="">所有模型</option>
        ${models.map((m) => `<option value="${esc(m)}" ${state.modelFilter === m ? 'selected' : ''}>${esc(m)}</option>`).join('')}
    </select>`;
}

function drawChart(days, isToken) {
    const W = 860, H = 240, axisW = 46, labelH = 18;
    const plotH = H - labelH, plotW = W - axisW * 2;
    const n = Math.max(1, days.length);
    const cw = plotW / n;
    // 日期标签抽稀：30 天档每隔 5 天画一个、7 天档每隔 2 天，避免挤成一团（末位日期始终显示）
    const dayLabels = (keys) => {
        const total = keys.length;
        const step = total > 16 ? 5 : (total > 9 ? 2 : 1);
        let out = '';
        keys.forEach((k, i) => {
            if (i % step !== 0 && i !== total - 1) return;
            out += `<text x="${axisW + cw * (i + 0.5)}" y="${plotH + 13}" text-anchor="middle" font-size="9" fill="#9a978f">${k.slice(5).replace('-', '/')}</text>`;
        });
        return out;
    };
    // 柱子在槽内严格居中：x + bw/2 == 槽中心（修 wip3 的 0.225cw + bw/2 偏左问题）
    const barX = (i, bw) => axisW + cw * i + (cw - bw) / 2;

    const color = {
        cache: '#175FA5', fresh: '#408CD9', output: '#94C2F0', line: '#7387A6',
        palette: ['#073B6F', '#175FA5', '#2E7BC0', '#4A8FD9', '#7FB3E8'],
        other: '#7A7A76',
    };

    let legend = '';
    let seriesHTML = '';
    let maxVal = 1;

    if (isToken) {
        legend = `<span><i class="dot" style="background:${color.cache}"></i>缓存读取</span>
            <span><i class="dot" style="background:${color.fresh}"></i>新增输入</span>
            <span><i class="dot" style="background:${color.output}"></i>输出</span>
            <span><i class="dot" style="background:${color.line};border-radius:0;height:2px;width:14px;vertical-align:2px"></i>调用次数（虚线·右轴）</span>`;
        maxVal = Math.max(1, ...days.map((d) => d.total));
        // 100M 起步（与 Mac 版同口径）；轴很大时刻度翻倍到最多 ~12 档，避免标签挤成一团
        let step = 1e8;
        while (maxVal / step > 12) step *= 2;
        const axisMax = Math.max(step, Math.ceil(maxVal / step) * step);
        const grid = [];
        for (let v = 0; v <= axisMax + 1; v += step) grid.push(v);
        const y = (v) => plotH * (1 - v / axisMax);
        days.forEach((d, i) => {
            const bw = Math.min(30, cw * 0.55);
            const x = barX(i, bw);
            const cache = Math.min(d.cacheRead, d.total);
            const fresh = Math.max(0, d.input - d.cacheRead);
            const out = d.output;
            let cy = plotH;
            [[cache, color.cache], [fresh, color.fresh], [out, color.output]].forEach(([v, c]) => {
                const h = plotH * (v / axisMax);
                cy -= h;
                seriesHTML += `<rect x="${x}" y="${cy}" width="${bw}" height="${Math.max(0, h)}" fill="${c}"/>`;
            });
        });
        const maxCalls = Math.max(1, ...days.map((d) => d.requests));
        let path = '';
        days.forEach((d, i) => {
            const px = axisW + cw * (i + 0.5);
            const py = plotH * (1 - d.requests / maxCalls);
            path += (i === 0 ? 'M' : 'L') + px.toFixed(1) + ' ' + py.toFixed(1) + ' ';
        });
        seriesHTML += `<path d="${path}" stroke="${color.line}" stroke-width="1.5" fill="none" stroke-dasharray="4 3"/>`;
        const ticks = grid.map((v) => `
            <text x="${axisW - 5}" y="${y(v) + 4}" text-anchor="end" font-size="10" fill="#9a978f">${fmtTokenCompact(v)}</text>
            <line x1="${axisW}" x2="${W - axisW}" y1="${y(v)}" y2="${y(v)}" stroke="rgba(255,255,255,0.05)"/>`).join('');
        // 右轴：调用次数三档刻度（与 Mac 版同款）
        const rightTicks = [0, Math.round(maxCalls / 2), maxCalls].map((v) =>
            `<text x="${W - axisW + 5}" y="${plotH * (1 - v / maxCalls) + 4}" font-size="10" fill="#9a978f">${v}</text>`).join('');
        const labels = dayLabels(days.map((d) => d.key));
        $('chart').innerHTML = `<svg viewBox="0 0 ${W} ${H}" width="100%">${ticks}${rightTicks}${seriesHTML}${labels}</svg>`;
        return;
    }

    // 积分页：按模型堆叠（前 5 + 其他）
    const models = (state.usage?.models || []).map((m) => m.name);
    const top5 = models.slice(0, 5);
    const segColor = (name) => name === '其他' ? color.other : color.palette[Math.min(top5.indexOf(name), 4)];
    const perDay = days.map((d) => {
        const segs = top5.map((m) => ({ name: m, v: modelDayValue(m, d.key) }));
        let known = segs.reduce((s, x) => s + x.v, 0);
        segs.push({ name: '其他', v: Math.max(0, d.credit - known) });
        return { key: d.key, segs: segs.filter((s) => s.v > 0), requests: d.requests };
    });
    maxVal = Math.max(1, ...perDay.map((p) => p.segs.reduce((s, x) => s + x.v, 0)));
    const y = (v) => plotH * (1 - v / maxVal);
    legend = top5.map((m, i) => `<span><i class="dot" style="background:${color.palette[Math.min(i, 4)]}"></i>${esc(m)}</span>`).join('') +
        `<span><i class="dot" style="background:${color.other}"></i>其他</span>`;
    perDay.forEach((p, i) => {
        const bw = Math.min(30, cw * 0.55);
        const x = barX(i, bw);
        let cy = plotH;
        p.segs.forEach((s) => {
            const h = plotH * (s.v / maxVal);
            cy -= h;
            seriesHTML += `<rect x="${x}" y="${cy}" width="${bw}" height="${Math.max(0, h)}" fill="${segColor(s.name)}"/>`;
        });
    });
    const maxCalls = Math.max(1, ...perDay.map((p) => p.requests));
    let path = '';
    perDay.forEach((p, i) => {
        const px = axisW + cw * (i + 0.5);
        const py = plotH * (1 - p.requests / maxCalls);
        path += (i === 0 ? 'M' : 'L') + px.toFixed(1) + ' ' + py.toFixed(1) + ' ';
    });
    seriesHTML += `<path d="${path}" stroke="${color.line}" stroke-width="1.5" fill="none" stroke-dasharray="4 3"/>`;
    const gridCount = 3;
    const ticks = Array.from({ length: gridCount }, (_, i) => {
        const v = maxVal * (gridCount - 1 - i) / (gridCount - 1);
        return `<text x="${axisW - 5}" y="${y(v) + 4}" text-anchor="end" font-size="10" fill="#9a978f">${fmtCreditCompact(v)}</text>
            <line x1="${axisW}" x2="${W - axisW}" y1="${y(v)}" y2="${y(v)}" stroke="rgba(255,255,255,0.05)"/>`;
    }).join('');
    const labels = dayLabels(perDay.map((p) => p.key));
    $('chart').innerHTML = `<svg viewBox="0 0 ${W} ${H}" width="100%">${ticks}${seriesHTML}${labels}</svg>`;
    $('legend').innerHTML = legend;
}

function modelDayValue(model, day) {
    const md = (state.usage?.modelDays || []).find((m) => m.model === model);
    if (!md) return 0;
    const v = md.days[day];
    return v ? v[2] : 0; // [requests, tokens, credit]
}

function drawDist(days, isToken) {
    const dayKeys = new Set(days.map((d) => d.key));
    const rows = (state.usage?.modelDays || []).map((m) => {
        let requests = 0, tokens = 0, credit = 0;
        Object.entries(m.days).forEach(([k, v]) => {
            if (!dayKeys.has(k)) return;
            requests += v[0]; tokens += v[1]; credit += v[2];
        });
        return { name: m.model, requests, tokens, credit };
    }).filter((r) => r.requests > 0 || r.tokens > 0 || r.credit > 0)
      .sort((a, b) => (isToken ? b.tokens - a.tokens : b.credit - a.credit));
    const total = rows.reduce((s, r) => s + (isToken ? r.tokens : r.credit), 0);
    const fmt = isToken ? fmtToken : fmtCredit;
    $('dist').innerHTML = rows.length === 0
        ? '<div class="muted">当前范围内没有模型数据。</div>'
        : `<table class="list"><thead><tr><th>模型</th><th class="num">请求</th><th class="num">${isToken ? 'Token' : '积分'}</th><th class="num">占比</th></tr></thead><tbody>` +
          rows.map((r) => {
              const frac = total > 0 ? (isToken ? r.tokens : r.credit) / total : 0;
              return `<tr><td>${esc(r.name)}</td><td class="num muted">${r.requests}</td>
                  <td class="num">${fmt(isToken ? r.tokens : r.credit)}</td><td class="num muted">${(frac * 100).toFixed(1)}%</td></tr>`;
          }).join('') + '</tbody></table>';
}

// ---------- 会话转移页（与 Mac 端 TransferView 同流程：导出 → 预检 → cwd 映射 → 冲突裁决 → 执行） ----------

// slug 规则与 Mac 端 SlugName 完全一致：\ 和 / 都当分隔符，去开头分隔符，其余 / 换 -
function slugName(cwd) {
    return cwd.replaceAll('\\', '/').replace(/^\/+/, '').replaceAll('/', '-');
}
// 与 Mac 端 MappedCwd 一致：先整 cwd 精确命中，再最长前缀命中
function mappedCwd(cwd, mapping) {
    if (mapping[cwd]) return mapping[cwd];
    let bk = '', bv = '';
    for (const [k, v] of Object.entries(mapping)) {
        if (!k || k === cwd || !v) continue;
        if (cwd.startsWith(k) && k.length > bk.length) { bk = k; bv = v; }
    }
    return bk ? bv + cwd.slice(bk.length) : cwd;
}

async function renderTransfer(body) {
    const t = state.transfer;
    body.innerHTML = `
    <div class="card">
        <div class="row" style="margin-bottom:10px">
            <h3 style="margin:0">导出会话 → .wbsession</h3><span class="spacer"></span>
            <span class="muted" id="tr-exp-status"></span>
        </div>
        <div class="row" style="margin-bottom:10px">
            <select id="tr-account" class="text" style="max-width:260px"></select>
            <div class="seg" id="tr-scope">
                <button data-s="1" class="${t.scopeWhole ? 'active' : ''}">整账号</button>
                <button data-s="0" class="${!t.scopeWhole ? 'active' : ''}">勾选会话</button>
            </div>
            <span class="spacer"></span>
            <button id="tr-export" class="primary">导出 .wbsession</button>
        </div>
        <div id="tr-sess-list" class="muted">加载中…</div>
        ${t.problem ? `<div class="chip orange" style="margin-top:8px">${esc(t.problem)}</div>` : ''}
        ${t.note ? `<div class="chip green" style="margin-top:8px">${esc(t.note)}</div>` : ''}
    </div>
    <div class="card" id="tr-import-card">
        <div class="row" style="margin-bottom:10px">
            <h3 style="margin:0">导入 .wbsession → 本机</h3><span class="spacer"></span>
            <button id="tr-pick">选择 .wbsession…</button>
        </div>
        <div id="tr-import-body" class="muted">流程：预检 → 项目路径映射（自动猜 + 手动改）→ 冲突逐条裁决 → 执行。user_id 会改写为本机当前账号；执行前请先退出 WorkBuddy。</div>
    </div>`;
    await loadTransferAccounts();
    bindTransferEvents(body);
    await loadTransferSessions();
    if (t.preview) drawImportPreview();
}

async function loadTransferAccounts() {
    const t = state.transfer;
    const sel = $('tr-account');
    sel.innerHTML = '';
    if (!state.accounts.length) {
        try { state.accounts = (await GetAccounts()) || []; } catch (e) { state.accounts = []; }
    }
    state.accounts.forEach((a) => {
        const opt = document.createElement('option');
        opt.value = a.id;
        opt.textContent = a.isCurrent ? `${a.nickname}（当前）` : a.nickname;
        if (a.id === t.accountFilter) opt.selected = true;
        sel.appendChild(opt);
    });
    if (!t.accountFilter) {
        const cur = state.accounts.find((a) => a.isCurrent);
        t.accountFilter = cur ? cur.id : (state.accounts[0]?.id || '');
        sel.value = t.accountFilter;
    }
}

async function loadTransferSessions() {
    const t = state.transfer;
    const box = $('tr-sess-list');
    if (!t.accountFilter) { box.innerHTML = '<div class="placeholder">本机没有 WorkBuddy 账号数据。</div>'; return; }
    t.sessionsLoading = true;
    box.textContent = '加载会话列表…';
    try {
        const rows = (await GetSessions(t.accountFilter, '', false)) || [];
        t.sessions = rows.map((s) => ({
            id: s.id, title: s.title, updatedAt: s.updatedAt || s.UpdatedAt || '',
            selected: true,
        }));
    } catch (e) {
        box.innerHTML = `<div class="placeholder">读取失败：${esc(e)}</div>`;
        t.sessionsLoading = false;
        return;
    }
    t.sessionsLoading = false;
    // 已有预检时保持导入侧不动；重画导出勾选列表
    box.innerHTML = t.sessions.length === 0
        ? '<div class="placeholder">该账号没有会话。</div>'
        : `<table class="list"><thead><tr><th style="width:34px"><input type="checkbox" id="tr-sel-all" ${t.sessions.every((s) => s.selected) ? 'checked' : ''}/></th>
            <th>标题</th><th class="num" style="width:150px">更新时间</th></tr></thead><tbody>` +
        t.sessions.map((s, i) => `<tr>
            <td><input type="checkbox" data-i="${i}" class="tr-sel" ${s.selected ? 'checked' : ''}/></td>
            <td style="max-width:420px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.title)}">${esc(s.title)}</td>
            <td class="num muted">${esc(s.updatedAt)}</td></tr>`).join('') + '</tbody></table>';
    box.querySelectorAll('.tr-sel').forEach((cb) => {
        cb.onchange = () => { t.sessions[+cb.dataset.i].selected = cb.checked; };
    });
    const all = $('tr-sel-all');
    if (all) all.onchange = () => { t.sessions.forEach((s) => { s.selected = all.checked; }); box.querySelectorAll('.tr-sel').forEach((cb) => { cb.checked = all.checked; }); };
}

function bindTransferEvents(body) {
    const t = state.transfer;
    $('tr-account').onchange = () => { t.accountFilter = $('tr-account').value; loadTransferSessions(); };
    $('tr-scope').querySelectorAll('button').forEach((b) => {
        b.onclick = () => {
            t.scopeWhole = b.dataset.s === '1';
            $('tr-scope').querySelectorAll('button').forEach((x) => x.classList.toggle('active', x === b));
        };
    });
    $('tr-export').onclick = async () => {
        const ids = t.scopeWhole ? t.sessions.map((s) => s.id) : t.sessions.filter((s) => s.selected).map((s) => s.id);
        if (!ids.length) { t.problem = '没有选中任何会话。'; renderTransfer(body); return; }
        t.exportBusy = true; t.problem = ''; t.note = '';
        $('tr-exp-status').textContent = '正在导出…';
        try {
            const name = (await TransferDefaultExportName()) || 'export.wbsession';
            const path = await TransferPickExportFile(name);
            if (!path) { t.exportBusy = false; $('tr-exp-status').textContent = ''; return; }
            const res = await TransferExport(ids, path);
            t.note = `已导出 ${res.count} 条会话 → ${res.path}`;
        } catch (e) {
            t.problem = '导出失败：' + e;
        }
        t.exportBusy = false;
        $('tr-exp-status').textContent = '';
        renderTransfer(body);
    };
    $('tr-pick').onclick = async () => {
        try {
            const path = await TransferPickArchive();
            if (!path) return;
            t.problem = ''; t.note = ''; t.result = null;
            const p = await TransferPreview(path);
            t.preview = p;
            t.mapping = { ...(p.suggestedMapping || {}) };
            const ch = {};
            p.items.forEach((it) => { ch[it.id] = it.suggestUseIncoming; });
            t.choices = ch;
            t.note = `已解析包：${p.items.length} 条会话（新增 ${p.newCount} · 冲突 ${p.conflictCount}）`;
            renderTransfer(body);
        } catch (e) {
            t.preview = null;
            t.problem = '解析失败：' + e;
            renderTransfer(body);
        }
    };
}

function drawImportPreview() {
    const t = state.transfer;
    const p = t.preview;
    const box = $('tr-import-body');
    if (!p) { box.innerHTML = ''; return; }
    const unmapped = p.sourceCwds.filter((c) => !t.mapping[c]).length;

    const mappingRows = p.sourceCwds.map((cwd) => {
        const mapped = mappedCwd(cwd, t.mapping);
        const slug = slugName(mapped);
        const hit = !!t.mapping[cwd];
        return `<tr>
            <td class="mono" style="max-width:280px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(cwd)}">${esc(cwd)}</td>
            <td><input class="text" data-cwd="${esc(cwd)}" value="${esc(t.mapping[cwd] || '')}" placeholder="未映射（按原样落点）" style="width:100%"/></td>
            <td class="mono muted" style="max-width:240px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(slug)}">${esc(slug)} ${hit ? '<span class="chip green">已映射</span>' : '<span class="chip orange">未映射</span>'}</td>
        </tr>`;
    }).join('');

    const itemRows = p.items.map((it) => {
        const isNew = it.kind === 'new';
        const use = t.choices[it.id];
        return `<tr>
            <td>${isNew ? '<span class="chip green">新增</span>' : '<span class="chip orange">冲突</span>'}</td>
            <td style="max-width:280px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(it.title)}">${esc(it.title)}</td>
            <td class="num muted" style="white-space:nowrap">${esc(it.incomingUpdatedAt || '—')}</td>
            <td class="num muted" style="white-space:nowrap">${isNew ? '—' : esc(`${it.localUpdatedAt || '—'} · ${it.localTitle || ''}`)}</td>
            <td>${isNew
                ? `<select class="text" data-ch="${esc(it.id)}"><option value="1" ${use ? 'selected' : ''}>导入</option><option value="0" ${!use ? 'selected' : ''}>跳过</option></select>`
                : `<select class="text" data-ch="${esc(it.id)}"><option value="1" ${use ? 'selected' : ''}>用包内版本覆盖本机</option><option value="0" ${!use ? 'selected' : ''}>保留本机</option></select>`}</td>
        </tr>`;
    }).join('');

    box.innerHTML = `
        <div class="row" style="margin-bottom:8px;flex-wrap:wrap;gap:6px">
            <span class="chip">共 ${p.items.length} 条</span>
            <span class="chip green">新增 ${p.newCount}</span>
            <span class="chip orange">冲突 ${p.conflictCount}</span>
            <span class="chip">源项目 ${p.sourceCwds.length} · 自动猜中 ${p.autoGuessed}</span>
            ${unmapped ? `<span class="chip orange">未映射项目 ${unmapped}</span>` : ''}
            <span class="muted">包来源：${esc(p.platform || '未知平台')} · 导出于 ${esc(p.exportedAt || '—')}</span>
        </div>
        <h3 style="margin:12px 0 6px">项目路径映射（源 cwd → 本机位置；命中后对话正文才会落到正确的目录）</h3>
        <table class="list"><thead><tr><th>源 cwd</th><th style="width:280px">映射到（slug 或 cwd）</th><th>落点 slug</th></tr></thead><tbody>${mappingRows}</tbody></table>
        <h3 style="margin:12px 0 6px">会话裁决（冲突默认按 updated_at 谁新用谁）</h3>
        <table class="list"><thead><tr><th style="width:70px">类型</th><th>标题</th><th style="width:140px">包内更新时间</th><th>本机（时间 · 标题）</th><th style="width:190px">裁决</th></tr></thead><tbody>${itemRows}</tbody></table>
        <div class="row" style="margin-top:12px">
            <button id="tr-cancel" ${t.importBusy ? 'disabled' : ''}>放弃本次导入</button>
            <button id="tr-run" class="primary" ${t.importBusy ? 'disabled' : ''}>执行导入</button>
            <span class="spacer"></span>
            <span class="muted">执行前请退出 WorkBuddy · 导入前会自动备份数据库到 migrate_backups</span>
        </div>
        ${t.problem ? `<div class="chip orange" style="margin-top:8px">${esc(t.problem)}</div>` : ''}`;

    box.querySelectorAll('input[data-cwd]').forEach((inp) => {
        inp.onchange = () => { t.mapping[inp.dataset.cwd] = inp.value.trim(); drawImportPreview(); };
    });
    box.querySelectorAll('select[data-ch]').forEach((sel) => {
        sel.onchange = () => { t.choices[sel.dataset.ch] = sel.value === '1'; };
    });
    $('tr-cancel').onclick = async () => {
        try { await TransferCancelPreview(); } catch (e) { /* 忽略 */ }
        t.preview = null; t.mapping = {}; t.choices = {}; t.result = null; t.note = ''; t.problem = '';
        renderTransfer($('page-body'));
    };
    $('tr-run').onclick = async () => {
        const t2 = state.transfer;
        try {
            if (await IsWorkBuddyRunning()) {
                t2.problem = '检测到 WorkBuddy 正在运行 —— 请先退出 WorkBuddy 再执行导入（避免数据库写入冲突）。';
                drawImportPreview();
                return;
            }
        } catch (e) { /* 检测失败不拦截，后端执行时还会再查一次 */ }
        const useCount = Object.values(t2.choices).filter(Boolean).length;
        if (!confirm(`即将导入 ${t2.preview.items.length} 条会话（其中 ${useCount} 条用包内版本写入）。\n执行前已自动备份数据库；冲突会话按你的裁决覆盖/保留。继续？`)) return;
        t2.importBusy = true; t2.problem = '';
        drawImportPreview();
        try {
            const res = await TransferExecute({ ...t2.mapping }, { ...t2.choices });
            t2.result = res;
            t2.preview = null; t2.mapping = {}; t2.choices = {};
            t2.note = `导入完成：新增 ${res.insertedRows} · 覆盖 ${res.replacedRows} · 保留本机 ${res.keptLocalRows} · 正文写入 ${res.messagesCopied}`;
        } catch (e) {
            t2.problem = '执行失败：' + e;
        }
        t2.importBusy = false;
        renderTransfer($('page-body'));
        if (t2.result) drawTransferResult();
    };
}

function drawTransferResult() {
    const r = state.transfer.result;
    const card = $('tr-import-body');
    if (!r || !card) return;
    card.innerHTML = `
        <h3 style="margin:0 0 8px">导入完成</h3>
        <div class="row" style="flex-wrap:wrap;gap:6px;margin-bottom:10px">
            <span class="chip green">新增会话 ${r.insertedRows}</span>
            <span class="chip">覆盖会话 ${r.replacedRows}</span>
            <span class="chip">保留本机 ${r.keptLocalRows}</span>
            <span class="chip">正文写入 ${r.messagesCopied}</span>
            <span class="chip">正文保留本机 ${r.messagesKeptLocal}</span>
            <span class="chip">旧正文备份 ${r.messagesBackedUp}</span>
            ${r.unmappedCount ? `<span class="chip orange">未映射 ${r.unmappedCount}</span>` : ''}
            ${r.skippedByUser ? `<span class="chip orange">用户跳过 ${r.skippedByUser}</span>` : ''}
        </div>
        ${r.unmappedCount ? `<p class="muted">⚠️ 有 ${r.unmappedCount} 条会话未命中映射，正文按原 cwd 落点 —— 如需归位，补好映射重新导一次即可。</p>` : ''}
        <p class="muted">数据库备份：${esc(r.backupPath || '—')}</p>
        ${r.warnings?.length ? `<h3 style="margin:8px 0 4px">提示（${r.warnings.length}）</h3><ul class="muted" style="margin:0;padding-left:18px">${r.warnings.map((w) => `<li>${esc(w)}</li>`).join('')}</ul>` : ''}`;
}

// ---------- 福利区（积分 / 签到 / 旅行，与 Mac 端账号页同规格） ----------
async function refreshBenefitState() {
    try { state.benefits.data = (await GetBenefitState()) || null; } catch (e) { state.benefits.data = null; }
}

function benefitFmtAmount(n) {
    if (n >= 1e4) return (n / 1e4).toFixed(2) + '万';
    if (n >= 100) return n.toFixed(1);
    return n.toFixed(2);
}

function benefitCheckinChip(r) {
    if (r === 'success') return '<span class="chip green">签到成功</span>';
    if (r === 'already') return '<span class="chip">已签到</span>';
    if (r === 'skipped') return '<span class="chip">未签到</span>';
    return '<span class="chip orange">签到失败</span>';
}

function benefitTravelTitle(e) {
    if (e.action === 'depart') return '旅行已派发';
    if (e.action === 'claim') return '旅行已领奖';
    if (e.action === 'wait') return '旅行中';
    if (e.skip === 'daily-limit') return '旅行已派';
    if (e.skip === 'no-buddy') return '无猫猫可派';
    return '旅行待重试';
}

let benefitsDrawInFlight = false;
async function drawBenefitsSection() {
    const panel = $('benefits-panel');
    if (!panel) return;
    if (benefitsDrawInFlight) { setTimeout(drawBenefitsSection, 300); return; }
    benefitsDrawInFlight = true;
    try {
    panel.innerHTML = '<div class="card muted">加载福利数据…</div>';
    await refreshBenefitState();
    const d = state.benefits.data;
    if (!d) { panel.innerHTML = '<div class="card"><div class="placeholder">福利数据读取失败</div></div>'; return; }
    const busy = d.busy || state.benefits.loading;
    const fmtTime = (ms) => ms > 0 ? new Date(ms).toLocaleString('zh-CN', { hour12: false }) : '';

    // 汇总带
    const s = d.summary;
    let soonest = '—';
    if (s.soonestExpireAtMS > 0) {
        const day = new Date(s.soonestExpireAtMS).toLocaleDateString('zh-CN');
        soonest = `${esc(s.soonestAccountName || '未知账号')} · ${day}` +
            (s.soonestRemaining > 0 ? ` · 剩 ${benefitFmtAmount(s.soonestRemaining)}` : '') +
            (s.soonestPackName ? `（${esc(s.soonestPackName)}）` : '');
    }
    const lastRefresh = d.lastRefreshMS > 0 ? `更新于 ${fmtTime(d.lastRefreshMS)}` : '积分尚未查询';

    // 账号积分摘要
    const credSet = new Set(d.credentialUIDs || []);
    const acctRows = (d.accountUIDs || []).map((uid) => {
        const c = d.credits[uid];
        const name = d.accountNames?.[uid] || uid.slice(0, 12);
        if (!credSet.has(uid)) {
            return `<div class="row" style="padding:5px 0;border-bottom:1px solid var(--border)">
                <div>${esc(name)}</div><span class="spacer"></span>
                <span class="muted">本机没有该账号的登录凭据，无法查询</span></div>`;
        }
        if (!c) {
            return `<div class="row" style="padding:5px 0;border-bottom:1px solid var(--border)">
                <div>${esc(name)}</div><span class="spacer"></span>
                <span class="muted">积分尚未查询 —— 点「刷新积分」即可获取</span></div>`;
        }
        if (c.error) {
            return `<div class="row" style="padding:5px 0;border-bottom:1px solid var(--border)">
                <div>${esc(name)}</div><span class="spacer"></span>
                <span class="chip orange">积分查询失败：${esc(c.error)}</span></div>`;
        }
        const packs = (c.resources || []).filter((r) => r.remaining > 0)
            .sort((a, b) => a.expireAtMS - b.expireAtMS);
        const soon = packs[0];
        const soonTxt = soon ? ` · 最早到期 ${new Date(soon.expireAtMS).toLocaleDateString('zh-CN')}` : '';
        return `<div class="row" style="padding:5px 0;border-bottom:1px solid var(--border)">
            <div>${esc(name)}</div><span class="spacer"></span>
            <span>剩 <b>${benefitFmtAmount(c.totalRemaining)}</b> / ${benefitFmtAmount(c.totalCapacity)}
             · ${packs.length} 个积分包${soonTxt}</span></div>`;
    }).join('');

    // 签到 / 旅行日志（最近各 6 条）
    const logRows = (logs, kind) => (logs || []).slice(0, 6).map((e) => {
        const color = kind === 'checkin'
            ? (e.result === 'error' ? 'orange' : 'green')
            : ((e.action === 'skip' && e.skip !== 'daily-limit' && e.skip !== 'no-buddy') ? 'orange' : 'green');
        const title = kind === 'checkin' ? { success: '签到成功', already: '已签到', skipped: '未签到', error: '签到失败' }[e.result] || e.result
            : benefitTravelTitle(e);
        const extra = kind === 'checkin' ? (e.message ? ` · ${esc(e.message)}` : '')
            : `${e.rewardCredit > 0 ? ` · +${benefitFmtAmount(e.rewardCredit)} 积分` : ''}${e.message ? ` · ${esc(e.message)}` : ''}`;
        return `<div class="row" style="padding:4px 0">
            <span class="chip ${color}">${esc(title)}</span>
            <span class="muted">${esc(e.accountName || '')}${extra}</span>
            <span class="spacer"></span><span class="muted num">${fmtTime(e.atMS)}</span></div>`;
    }).join('') || `<div class="muted" style="padding:4px 0">${kind === 'checkin' ? '暂无签到记录 · 真正提交签到后才会写入' : '暂无旅行记录 · 真正派出 / 领奖后才会写入'}</div>`;

    panel.innerHTML = `<div class="card">
        <div class="row">
            <h3>福利 · 积分 / 签到 / 旅行</h3>
            <span class="spacer"></span><span class="muted">${lastRefresh}</span>
        </div>
        <div class="row" style="flex-wrap:wrap;gap:14px;margin:8px 0">
            <div><div class="muted" style="font-size:11px">本机账号总积分</div>
                <div style="font-size:20px;font-weight:600">${benefitFmtAmount(s.totalRemaining)}</div></div>
            <div><div class="muted" style="font-size:11px">最先到期的积分</div>
                <div style="font-size:13px;font-weight:500;padding-top:4px">${soonest}</div></div>
            <span class="spacer"></span>
            <div class="muted" style="font-size:11px;text-align:right">统计 ${s.accountCount} 账号
                ${s.missingCount ? ` · 缺凭据 ${s.missingCount}` : ''}${s.failedCount ? ` · 失败 ${s.failedCount}` : ''}</div>
        </div>
        <div class="row" style="flex-wrap:wrap;gap:8px;margin:8px 0">
            <button id="bf-credits" ${busy ? 'disabled' : ''}>刷新积分</button>
            <button id="bf-checkin" ${busy ? 'disabled' : ''}>一键全部签到</button>
            <button id="bf-travel" ${busy ? 'disabled' : ''}>立即旅行</button>
            <span class="spacer"></span>
            <label style="display:flex;align-items:center;gap:4px"><input type="checkbox" id="bf-auto-credits" ${d.config.autoRefreshCredits ? 'checked' : ''}/> 自动刷新积分</label>
            <span class="muted">每 ${d.config.refreshIntervalMin} 分钟</span>
            <label style="display:flex;align-items:center;gap:4px"><input type="checkbox" id="bf-auto-checkin" ${d.config.autoCheckin ? 'checked' : ''}/> 自动签到</label>
            <label style="display:flex;align-items:center;gap:4px"><input type="checkbox" id="bf-auto-travel" ${d.config.autoTravel ? 'checked' : ''}/> 自动旅行</label>
            <span class="muted">每天</span>
            <select id="bf-hour" style="width:64px">${Array.from({length: 24}, (_, h) =>
                `<option value="${h}" ${h === d.config.dailyHour ? 'selected' : ''}>${h} 点</option>`).join('')}</select>
            <span class="muted">执行</span>
        </div>
        <div class="muted" style="font-size:11px">自动签到 / 旅行每天在设定时间执行一次；错过时间（没开机）会在启动后补跑。切换开关立即生效并保存。</div>
        ${busy ? `<div class="row" style="margin-top:8px"><span class="chip">${esc(d.busyText || '处理中…')}</span></div>` : ''}
        ${state.benefits.note ? `<div class="chip green" style="margin-top:8px;display:inline-block">${esc(state.benefits.note)}</div>` : ''}
        ${state.benefits.problem ? `<div class="chip orange" style="margin-top:8px;display:inline-block">${esc(state.benefits.problem)}</div>` : ''}
        <div style="margin-top:12px">${acctRows}</div>
        <div class="row" style="margin-top:14px;gap:24px;align-items:flex-start">
            <div style="flex:1"><b style="font-size:12px">签到日志</b><div id="bf-checkin-logs">${logRows(d.checkinLogs, 'checkin')}</div></div>
            <div style="flex:1"><b style="font-size:12px">旅行日志</b><div id="bf-travel-logs">${logRows(d.travelLogs, 'travel')}</div></div>
        </div>
    </div>`;

    const runAction = async (fn, busyLabel) => {
        if (state.benefits.loading) return;
        state.benefits.loading = true;
        state.benefits.note = ''; state.benefits.problem = '';
        panel.querySelectorAll('button').forEach((b) => b.disabled = true);
        try {
            const r = await fn();
            state.benefits.note = r?.note || ''; state.benefits.problem = r?.problem || '';
        } catch (e) { state.benefits.problem = String(e); }
        state.benefits.loading = false;
        await drawBenefitsSection();
    };
    $('bf-credits').onclick = () => runAction(RefreshCredits);
    $('bf-checkin').onclick = () => runAction(CheckInAll);
    $('bf-travel').onclick = () => runAction(RunTravelAll);

    const saveCfg = async () => {
        const cfg = {
            autoCheckin: $('bf-auto-checkin').checked,
            autoTravel: $('bf-auto-travel').checked,
            autoRefreshCredits: $('bf-auto-credits').checked,
            refreshIntervalMin: d.config.refreshIntervalMin,
            dailyHour: parseInt($('bf-hour').value, 10),
            lastCheckinDay: d.config.lastCheckinDay, lastTravelDay: d.config.lastTravelDay,
        };
        try {
            const r = await SaveBenefitConfig(cfg);
            state.benefits.note = r?.note || '已保存。';
            state.benefits.problem = '';
        } catch (e) { state.benefits.problem = String(e); }
        await drawBenefitsSection();
    };
    ['bf-auto-checkin', 'bf-auto-travel', 'bf-auto-credits'].forEach((id) => { $(id).onchange = saveCfg; });
    $('bf-hour').onchange = saveCfg;
    } catch (e) { panel.innerHTML = `<div class="card"><div class="placeholder">福利区渲染失败：${esc(e)}</div></div>`; }
    finally { benefitsDrawInFlight = false; }
}

// ---------- 工具 ----------
function debounce(fn, ms) {
    let t;
    return (...args) => { clearTimeout(t); t = setTimeout(() => fn(...args), ms); };
}

// ---------- 启动 ----------
async function boot() {
    try { state.env = await DetectEnvironment(); } catch (e) { state.env = null; }
    try { state.accounts = (await GetAccounts()) || []; } catch (e) { state.accounts = []; }
    if (state.env?.currentName && state.env?.currentUID) {
        const cur = state.accounts.find((a) => a.id === state.env.currentUID);
        if (cur) cur.nickname = state.env.currentName;
    }
    renderNav();
    switchTab('sessions');
    // 福利后端推送（进度 / 完成）→ 账号页福利区实时刷新
    EventsOn('benefits:changed', async () => {
        if (state.tab !== 'accounts' || !$('benefits-panel')) return;
        await refreshBenefitState();
        const d = state.benefits.data;
        if (d && !d.busy && state.benefits.loading) state.benefits.loading = false;
        drawBenefitsSection();
    });
}

$('btn-reload').onclick = () => {
    state.usage = null;
    boot();
};

boot();
