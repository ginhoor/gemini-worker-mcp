import Foundation

/// Zero-dependency SEP-1865 MCP App live dashboard (`ui://gemini-worker/panel.html`).
/// Renders worker health, usage quota bars, active queue / recent jobs, and safe 2-step controls
/// inside Antigravity or any SEP-1865 MCP App-compatible host without external runtime dependencies.
enum MCPAppUI {
  static let panelURI = "ui://gemini-worker/panel.html"
  static let mimeType = "text/html;profile=mcp-app"
  static let protocolVersion = "2026-01-26"

  static let resourceMeta: [String: Any] = [
    "ui": ["prefersBorder": false]
  ]

  static let resourceDefinition: [String: Any] = [
    "uri": panelURI,
    "name": "Gemini Worker Live Panel",
    "description":
      "Live macOS Gemini Worker queue monitor, rolling 5h/weekly usage bars, recent job history, and explicit 2-step UI blocker recovery.",
    "mimeType": mimeType,
    "_meta": resourceMeta,
  ]

  static let entrypointMeta: [String: Any] = [
    "ui": ["resourceUri": panelURI],
    "com.google.antigravity/ui": [
      "entrypoints": [
        ["type": "aux_pane", "title": "Gemini Worker"],
        ["type": "global", "title": "Gemini Worker"],
      ]
    ],
  ]

  static let panelMeta: [String: Any] = [
    "ui": ["resourceUri": panelURI]
  ]

  static let appOnlyMeta: [String: Any] = [
    "ui": ["visibility": ["app"]]
  ]

  static func readResource(uri: String, version: String) -> [String: Any]? {
    guard uri == panelURI else { return nil }
    return [
      "contents": [
        [
          "uri": panelURI,
          "mimeType": mimeType,
          "text": renderHTML(version: version),
          "_meta": resourceMeta,
        ]
      ]
    ]
  }

  private static func escapeHTML(_ raw: String) -> String {
    raw
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

  static func renderHTML(version: String) -> String {
    let safeVer = escapeHTML(version)
    return htmlTemplate.replacingOccurrences(of: "__WORKER_VERSION__", with: safeVer)
  }

  private static let htmlTemplate = ###"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>Gemini Worker</title>
<style>
  :root {
    --bg: var(--color-background-primary, #ffffff);
    --bg-card: var(--color-background-secondary, #f6f7f9);
    --bg-subtle: var(--color-background-tertiary, #eef0f4);
    --fg: var(--color-text-primary, #17191c);
    --fg-muted: var(--color-text-secondary, #5a6270);
    --fg-faint: var(--color-text-tertiary, #7a8394);
    --border: var(--color-border-primary, #dfe3ea);
    --border-subtle: var(--color-border-secondary, #eceff4);
    --accent: var(--color-ring-primary, #2563eb);
    --ok-bg: var(--color-background-success, #e8f7ee);
    --ok-fg: var(--color-text-success, #157347);
    --warn-bg: var(--color-background-warning, #fef3c7);
    --warn-fg: var(--color-text-warning, #92400e);
    --err-bg: var(--color-background-danger, #fee2e2);
    --err-fg: var(--color-text-danger, #b91c1c);
    --info-bg: var(--color-background-info, #e0edff);
    --info-fg: var(--color-text-info, #1d4ed8);
    --font: var(--font-sans, -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif);
    --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    --radius: 12px;
  }
  @media (prefers-color-scheme: dark) {
    :root:not([data-theme="light"]) {
      --bg: var(--color-background-primary, #14161a);
      --bg-card: var(--color-background-secondary, #1c1f26);
      --bg-subtle: var(--color-background-tertiary, #252932);
      --fg: var(--color-text-primary, #f1f3f7);
      --fg-muted: var(--color-text-secondary, #9aa3b2);
      --fg-faint: var(--color-text-tertiary, #737c8c);
      --border: var(--color-border-primary, #2e3440);
      --border-subtle: var(--color-border-secondary, #242933);
      --accent: var(--color-ring-primary, #60a5fa);
      --ok-bg: var(--color-background-success, rgba(22, 163, 74, 0.18));
      --ok-fg: var(--color-text-success, #4ade80);
      --warn-bg: var(--color-background-warning, rgba(217, 119, 6, 0.2));
      --warn-fg: var(--color-text-warning, #fbbf24);
      --err-bg: var(--color-background-danger, rgba(220, 38, 38, 0.2));
      --err-fg: var(--color-text-danger, #f87171);
      --info-bg: var(--color-background-info, rgba(59, 130, 246, 0.2));
      --info-fg: var(--color-text-info, #93c5fd);
    }
  }
  :root[data-theme="dark"] {
    --bg: var(--color-background-primary, #14161a);
    --bg-card: var(--color-background-secondary, #1c1f26);
    --bg-subtle: var(--color-background-tertiary, #252932);
    --fg: var(--color-text-primary, #f1f3f7);
    --fg-muted: var(--color-text-secondary, #9aa3b2);
    --fg-faint: var(--color-text-tertiary, #737c8c);
    --border: var(--color-border-primary, #2e3440);
    --border-subtle: var(--color-border-secondary, #242933);
    --accent: var(--color-ring-primary, #60a5fa);
    --ok-bg: var(--color-background-success, rgba(22, 163, 74, 0.18));
    --ok-fg: var(--color-text-success, #4ade80);
    --warn-bg: var(--color-background-warning, rgba(217, 119, 6, 0.2));
    --warn-fg: var(--color-text-warning, #fbbf24);
    --err-bg: var(--color-background-danger, rgba(220, 38, 38, 0.2));
    --err-fg: var(--color-text-danger, #f87171);
    --info-bg: var(--color-background-info, rgba(59, 130, 246, 0.2));
    --info-fg: var(--color-text-info, #93c5fd);
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0;
    padding: 0;
    background: var(--bg);
    color: var(--fg);
    font-family: var(--font);
    font-size: 13px;
    line-height: 1.45;
  }
  .wrap {
    max-width: 560px;
    margin: 0 auto;
    padding: 12px;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }
  .card {
    background: var(--bg-card);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 11px 12px;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    flex-wrap: wrap;
  }
  .title {
    font-size: 14px;
    font-weight: 650;
    letter-spacing: -0.01em;
  }
  .section-title {
    font-size: 12px;
    font-weight: 600;
    color: var(--fg-muted);
    text-transform: uppercase;
    letter-spacing: 0.04em;
  }
  .muted { color: var(--fg-muted); font-size: 12px; }
  .faint { color: var(--fg-faint); font-size: 11px; }
  .mono { font-family: var(--mono); font-size: 11.5px; }
  .pill {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 2px 8px;
    border-radius: 999px;
    font-size: 11.5px;
    font-weight: 600;
    white-space: nowrap;
  }
  .pill.ok { background: var(--ok-bg); color: var(--ok-fg); }
  .pill.warn { background: var(--warn-bg); color: var(--warn-fg); }
  .pill.err { background: var(--err-bg); color: var(--err-fg); }
  .pill.info { background: var(--info-bg); color: var(--info-fg); }
  .pill.neutral { background: var(--bg-subtle); color: var(--fg-muted); }
  .metrics {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 8px;
  }
  .metric {
    background: var(--bg-subtle);
    border: 1px solid var(--border-subtle);
    border-radius: 9px;
    padding: 7px 9px;
  }
  .metric-val {
    font-size: 15px;
    font-weight: 650;
    line-height: 1.25;
  }
  .metric-lbl {
    font-size: 11px;
    color: var(--fg-muted);
  }
  .btn-row {
    display: flex;
    align-items: center;
    gap: 6px;
    flex-wrap: wrap;
  }
  button {
    appearance: none;
    border: 1px solid var(--border);
    background: var(--bg);
    color: var(--fg);
    border-radius: 8px;
    padding: 5px 10px;
    font-size: 12px;
    font-weight: 550;
    cursor: pointer;
    font-family: inherit;
  }
  button:hover:not(:disabled) { border-color: var(--accent); }
  button:disabled { opacity: 0.55; cursor: default; }
  button.primary { background: var(--accent); border-color: var(--accent); color: #ffffff; }
  button.danger { background: var(--err-bg); border-color: var(--err-fg); color: var(--err-fg); }
  button.sm { padding: 3px 8px; font-size: 11.5px; }
  .banner {
    border-radius: 10px;
    padding: 9px 11px;
    font-size: 12px;
    display: flex;
    flex-direction: column;
    gap: 7px;
  }
  .banner.warn { background: var(--warn-bg); color: var(--warn-fg); border: 1px solid var(--warn-fg); }
  .banner.err { background: var(--err-bg); color: var(--err-fg); border: 1px solid var(--err-fg); }
  .banner.info { background: var(--info-bg); color: var(--info-fg); border: 1px solid var(--info-fg); }
  .quota-row {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .bar-track {
    width: 100%;
    height: 7px;
    background: var(--bg-subtle);
    border-radius: 999px;
    overflow: hidden;
  }
  .bar-fill {
    height: 100%;
    border-radius: 999px;
    background: var(--accent);
    transition: width 0.2s ease;
  }
  .bar-fill.high { background: var(--warn-fg); }
  .bar-fill.crit { background: var(--err-fg); }
  .job-list {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .job-item {
    background: var(--bg);
    border: 1px solid var(--border-subtle);
    border-radius: 9px;
    padding: 7px 9px;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .kv {
    display: flex;
    gap: 8px;
    flex-wrap: wrap;
    font-size: 11.5px;
    color: var(--fg-muted);
  }
  .controls-grid {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 6px;
  }
  .field {
    display: flex;
    flex-direction: column;
    gap: 3px;
  }
  .field label {
    font-size: 11px;
    color: var(--fg-muted);
  }
  select, input[type="text"] {
    width: 100%;
    border: 1px solid var(--border);
    background: var(--bg);
    color: var(--fg);
    border-radius: 7px;
    padding: 4px 7px;
    font-size: 12px;
    font-family: inherit;
  }
  .q-box {
    margin-top: 4px;
    padding: 8px 9px;
    border-radius: 8px;
    background: var(--bg-subtle);
    border: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .q-title {
    font-size: 12px;
    font-weight: 600;
    color: var(--fg);
  }
  .q-opts {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .q-opt-btn {
    text-align: left;
    white-space: normal;
    line-height: 1.35;
  }
  .q-custom {
    display: flex;
    gap: 6px;
    align-items: center;
  }
  .tip-bar {
    display: flex;
    align-items: flex-start;
    justify-content: space-between;
    gap: 8px;
    padding: 7px 10px;
    border-radius: 9px;
    background: var(--bg-subtle);
    border: 1px solid var(--border-subtle);
    font-size: 11.5px;
    color: var(--fg-muted);
  }
  .foot {
    text-align: center;
    font-size: 11px;
    color: var(--fg-faint);
    padding: 2px 4px 6px;
  }
</style>
</head>
<body>
<div id="root" class="wrap"></div>
<script>
(() => {
  const PROTOCOL_VERSION = '2026-01-26';
  const APP_VERSION = '__WORKER_VERSION__';
  const RPC_TIMEOUT_MS = 20000;
  const root = document.getElementById('root');

  let lang = (navigator.language || '').toLowerCase().startsWith('zh') ? 'zh' : 'en';
  const t = (zh, en) => (lang === 'zh' ? zh : en);

  const idPrefix = (() => {
    try {
      const b = new Uint32Array(2);
      crypto.getRandomValues(b);
      return b[0].toString(36) + b[1].toString(36) + '-';
    } catch {
      return Math.random().toString(36).slice(2, 10) + '-';
    }
  })();

  let nextId = 1;
  let initialized = false;
  let disposed = false;
  let receivedInitialResult = false;
  let trustedHostOrigin = null;
  let pollTimer = null;
  let bootstrapTimer = null;
  let resizeObserver = null;
  const pendingRpc = new Map();

  const state = {
    loading: true,
    busy: false,
    autoRefresh: true,
    health: null,
    controls: null,
    usage: null,
    history: null,
    banner: null,
    confirmClearBlocker: false,
    confirmCancelJobId: null,
    customAnswers: {},
    showHygieneTip: true,
    lastUpdatedAt: null,
  };

  function el(tag, props, ...children) {
    const node = document.createElement(tag);
    if (props && typeof props === 'object') {
      for (const [k, v] of Object.entries(props)) {
        if (v === undefined || v === null || v === false) continue;
        if (k === 'class') node.className = v;
        else if (k === 'style' && typeof v === 'string') node.style.cssText = v;
        else if (k.startsWith('on') && typeof v === 'function') node.addEventListener(k.slice(2), v);
        else if (k === 'disabled') node.disabled = Boolean(v);
        else if (k === 'value') node.value = String(v);
        else node.setAttribute(k, String(v));
      }
    }
    for (const child of children.flat()) {
      if (child === null || child === undefined || child === false) continue;
      node.appendChild(typeof child === 'string' ? document.createTextNode(child) : child);
    }
    return node;
  }

  function postRpc(payload) {
    if (disposed || !window.parent) return;
    window.parent.postMessage(payload, trustedHostOrigin || '*');
  }

  function sendRequest(method, params) {
    return new Promise((resolve, reject) => {
      if (disposed) return reject(new Error('Panel disposed'));
      const id = idPrefix + String(nextId++);
      const timer = setTimeout(() => {
        pendingRpc.delete(id);
        reject(new Error('Host RPC timeout: ' + method));
      }, RPC_TIMEOUT_MS);
      pendingRpc.set(id, {
        resolve: (val) => { clearTimeout(timer); resolve(val); },
        reject: (err) => { clearTimeout(timer); reject(err); },
      });
      postRpc({ jsonrpc: '2.0', id, method, params: params || {} });
    });
  }

  function sendNotification(method, params) {
    postRpc({ jsonrpc: '2.0', method, params: params || {} });
  }

  function reportSize() {
    if (!initialized || disposed) return;
    const rect = document.documentElement.getBoundingClientRect();
    const height = Math.ceil(Math.max(document.body.scrollHeight, rect.height));
    const width = Math.ceil(rect.width);
    if (height > 0) sendNotification('ui/notifications/size-changed', { width, height });
  }

  function applyHostContext(ctx) {
    if (!ctx || typeof ctx !== 'object') return;
    if (ctx.theme === 'dark' || ctx.theme === 'light') {
      document.documentElement.setAttribute('data-theme', ctx.theme);
    }
    if (typeof ctx.locale === 'string' && ctx.locale.trim()) {
      const nextLang = ctx.locale.toLowerCase().startsWith('zh') ? 'zh' : 'en';
      if (nextLang !== lang) {
        lang = nextLang;
        render();
      }
    }
    const vars = ctx.styles && ctx.styles.variables;
    if (vars && typeof vars === 'object') {
      for (const [k, v] of Object.entries(vars)) {
        if (typeof k === 'string' && k.startsWith('--') && typeof v === 'string') {
          document.documentElement.style.setProperty(k, v);
        }
      }
    }
  }

  function extractPayload(res) {
    if (!res || typeof res !== 'object') return null;
    if (res.structuredContent && typeof res.structuredContent === 'object') {
      return res.structuredContent;
    }
    const first = Array.isArray(res.content) ? res.content[0] : null;
    if (first && typeof first.text === 'string') {
      try { return JSON.parse(first.text); } catch { return { raw_text: first.text }; }
    }
    return null;
  }

  function ingestPayload(payload) {
    if (!payload || typeof payload !== 'object') return;
    state.loading = false;
    state.lastUpdatedAt = new Date();
    if ('queue_preview' in payload || 'client_version' in payload) {
      state.health = payload;
      if (payload.usage && typeof payload.usage === 'object') {
        state.usage = payload.usage;
      }
      if ('mcp_tools' in payload || 'defaults' in payload) {
        state.controls = {
          paused: Boolean(payload.paused),
          max_running: payload.max_running,
          defaults: payload.defaults || (state.controls && state.controls.defaults) || {},
          available_models: payload.available_models || (state.controls && state.controls.available_models) || null,
          mcp_tools: payload.mcp_tools || (state.controls && state.controls.mcp_tools) || { generate_image: true },
        };
      }
    } else if ('mcp_tools' in payload && 'defaults' in payload) {
      state.controls = payload;
      if (state.health && typeof state.health === 'object') {
        state.health.paused = payload.paused;
        state.health.defaults = payload.defaults;
        state.health.mcp_tools = payload.mcp_tools;
        if (typeof payload.max_running === 'number') state.health.max_running = payload.max_running;
      }
    } else if ('items' in payload || 'summary' in payload || 'source' in payload) {
      state.usage = payload;
    } else if ('total_jobs' in payload || 'by_state' in payload) {
      state.history = payload;
    }
  }

  async function callTool(name, args, { silent = false } = {}) {
    if (!silent) {
      state.busy = true;
      state.banner = null;
      render();
    }
    try {
      const res = await sendRequest('tools/call', { name, arguments: args || {} });
      if (res && res.isError) {
        const msg = (res.content && res.content[0] && res.content[0].text) || t('操作失败', 'Operation failed');
        state.banner = { kind: 'err', text: msg };
      } else {
        const payload = extractPayload(res);
        ingestPayload(payload);
      }
      return res;
    } catch (err) {
      state.banner = { kind: 'err', text: (err && err.message) || String(err) };
      return null;
    } finally {
      if (!silent) state.busy = false;
      render();
      schedulePoll();
    }
  }

  async function refreshAll({ silent = false } = {}) {
    if (!silent) {
      state.busy = true;
      state.banner = null;
      render();
    }
    try {
      await callTool('health_check', {}, { silent: true });
      await callTool('list_jobs', { limit: 10 }, { silent: true });
    } finally {
      if (!silent) state.busy = false;
      state.loading = false;
      render();
      schedulePoll();
    }
  }

  function clearPoll() {
    if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }
  }

  function schedulePoll() {
    clearPoll();
    if (disposed || !initialized || !state.autoRefresh || document.hidden) return;
    const h = state.health || {};
    const active = Number(h.running || 0) + Number(h.queued || 0);
    const delay = active > 0 ? 5000 : 15000;
    pollTimer = setTimeout(() => {
      pollTimer = null;
      if (!disposed && !state.busy && !document.hidden) {
        refreshAll({ silent: true });
      } else {
        schedulePoll();
      }
    }, delay);
  }

  function stateBadge(st) {
    const s = String(st || 'unknown');
    if (s === 'ready' || s === 'done') return el('span', { class: 'pill ok' }, s);
    if (s === 'busy' || s === 'running' || s === 'starting' || s === 'sending') return el('span', { class: 'pill info' }, s);
    if (s === 'queued' || s === 'paused' || s === 'user_interacting' || s === 'unconfirmed') return el('span', { class: 'pill warn' }, s);
    if (s === 'canceled') return el('span', { class: 'pill neutral' }, s);
    return el('span', { class: 'pill err' }, s);
  }

  function baseName(path) {
    if (!path || typeof path !== 'string') return '';
    const clean = path.replace(/\/+$/, '');
    const idx = clean.lastIndexOf('/');
    return idx >= 0 ? clean.slice(idx + 1) : clean;
  }

  function formatDuration(sec) {
    const n = Number(sec);
    if (!Number.isFinite(n) || n < 0) return '-';
    if (n < 60) return n + 's';
    const m = Math.floor(n / 60);
    const r = n % 60;
    return m + 'm' + (r ? ' ' + r + 's' : '');
  }

  function renderUsageCard() {
    const u = state.usage;
    const items = (u && Array.isArray(u.items)) ? u.items : [];
    const body = [];

    if (items.length > 0) {
      for (const item of items) {
        const pct = Math.max(0, Math.min(100, Number(item.percent_used || 0)));
        const fillCls = pct >= 90 ? 'bar-fill crit' : pct >= 70 ? 'bar-fill high' : 'bar-fill';
        body.push(
          el('div', { class: 'quota-row' },
            el('div', { class: 'row' },
              el('span', { style: 'font-weight:550;' }, item.label || item.window || 'Quota'),
              el('span', { class: 'mono' }, pct + '% ' + t('已用', 'used')),
            ),
            el('div', { class: 'bar-track' }, el('div', { class: fillCls, style: 'width:' + pct + '%' })),
            item.reset_text ? el('div', { class: 'faint' }, String(item.reset_text)) : null,
          )
        );
      }
    } else if (u && u.summary) {
      body.push(el('div', { class: 'muted' }, String(u.summary)));
    } else {
      body.push(el('div', { class: 'muted' }, t('尚无额度缓存，可点击右侧实时刷新。', 'No cached usage yet. Click Refresh Live to probe Gemini Settings.')));
    }

    const meta = [];
    if (u && typeof u.credits_remaining === 'number') {
      meta.push(t('AI 点数: ', 'Credits: ') + u.credits_remaining);
    }
    if (u && typeof u.age_s === 'number') {
      meta.push(t('缓存于 ', 'Age: ') + formatDuration(u.age_s));
    }
    if (u && u.source) {
      meta.push(String(u.source));
    }

    return el('div', { class: 'card' },
      el('div', { class: 'row' },
        el('span', { class: 'section-title' }, t('用量限额', 'Usage Limits')),
        el('button', {
          type: 'button',
          class: 'sm',
          disabled: state.busy,
          onclick: () => callTool('usage_limits', { refresh: true }),
        }, state.busy ? t('刷新中…', 'Refreshing…') : t('实时刷新', 'Refresh Live')),
      ),
      ...body,
      meta.length ? el('div', { class: 'faint' }, meta.join(' · ')) : null,
    );
  }

  function renderControlsCard() {
    const h = state.health || {};
    const c = state.controls || h || {};
    const defaults = (c.defaults && typeof c.defaults === 'object') ? c.defaults : {};
    const chatDef = defaults.chat || {};
    const taskDef = defaults.task || {};
    const avail = (c.available_models && typeof c.available_models === 'object') ? c.available_models : {};
    const chatModels = Array.isArray(avail.chat) && avail.chat.length ? avail.chat : ['auto', 'hydrogen', 'neon', 'carbon'];
    const taskModels = Array.isArray(avail.task) && avail.task.length ? avail.task : ['hydrogen', 'neon', 'carbon'];
    const curChat = String(chatDef.model || 'carbon');
    const curThink = chatDef.thinking ? String(chatDef.thinking) : 'default';
    const curTask = String(taskDef.model || 'carbon');
    const paused = Boolean(c.paused || (h.worker_state === 'paused' || h.state === 'paused'));
    const genImgOn = !(c.mcp_tools && c.mcp_tools.generate_image === false);

    const makeSelect = (options, selected, onchange) => {
      const sel = el('select', { disabled: state.busy, onchange });
      for (const opt of options) {
        const val = typeof opt === 'string' ? opt : opt.value;
        const lbl = typeof opt === 'string' ? opt : opt.label;
        const o = el('option', { value: val }, lbl);
        if (val === selected) o.selected = true;
        sel.appendChild(o);
      }
      return sel;
    };

    const thinkOptions = [
      { value: 'default', label: t('默认', 'default') },
      { value: 'low', label: 'low' },
      { value: 'medium', label: 'medium' },
      { value: 'high', label: 'high' },
    ];

    return el('div', { class: 'card' },
      el('div', { class: 'row' },
        el('span', { class: 'section-title' }, t('快速控制与路由', 'Quick Controls & Routing')),
        el('div', { class: 'btn-row' },
          el('button', {
            type: 'button',
            class: paused ? 'sm primary' : 'sm',
            disabled: state.busy,
            onclick: async () => {
              await callTool('worker_ui_action', { action: 'toggle_pause', paused: !paused });
              await refreshAll({ silent: true });
            },
          }, paused ? t('恢复派单', 'Resume Dispatch') : t('暂停派单', 'Pause Dispatch')),
          el('button', {
            type: 'button',
            class: 'sm',
            disabled: state.busy,
            onclick: async () => {
              await callTool('worker_ui_action', {
                action: 'set_defaults',
                generate_image_enabled: !genImgOn,
              });
            },
          }, t('生图工具: ', 'Image Tool: ') + (genImgOn ? 'ON' : 'OFF')),
        ),
      ),
      el('div', { class: 'controls-grid' },
        el('div', { class: 'field' },
          el('label', {}, t('Chat 默认模型', 'Chat Model')),
          makeSelect(chatModels, curChat, (ev) => {
            callTool('worker_ui_action', { action: 'set_defaults', chat_model: ev.target.value });
          }),
        ),
        el('div', { class: 'field' },
          el('label', {}, t('思考等级', 'Thinking')),
          makeSelect(thinkOptions, curChat === 'auto' ? 'default' : curThink, (ev) => {
            callTool('worker_ui_action', { action: 'set_defaults', chat_thinking: ev.target.value });
          }),
        ),
        el('div', { class: 'field' },
          el('label', {}, t('Task 默认模型', 'Task Model')),
          makeSelect(taskModels, curTask, (ev) => {
            callTool('worker_ui_action', { action: 'set_defaults', task_model: ev.target.value });
          }),
        ),
      ),
    );
  }

  function renderQueueAndHistory() {
    const h = state.health || {};
    const activePreview = Array.isArray(h.queue_preview) ? h.queue_preview : [];
    const recentJobs = (state.history && Array.isArray(state.history.jobs)) ? state.history.jobs : [];

    const activeById = new Map();
    for (const j of activePreview) {
      if (j && j.job_id) activeById.set(j.job_id, j);
    }

    const combined = [];
    const seen = new Set();
    for (const j of activePreview) {
      if (j && j.job_id && !seen.has(j.job_id)) { seen.add(j.job_id); combined.push(j); }
    }
    for (const j of recentJobs) {
      if (j && j.job_id && !seen.has(j.job_id)) { seen.add(j.job_id); combined.push(j); }
    }

    const nodes = [];
    if (combined.length === 0) {
      nodes.push(el('div', { class: 'muted' }, t('当前无在途或近期任务。', 'No active or recent jobs.')));
    } else {
      for (const job of combined.slice(0, 10)) {
        const jid = String(job.job_id || '');
        const st = String(job.state || '');
        const isBusy = ['queued', 'starting', 'sending', 'running'].includes(st);
        const confirming = state.confirmCancelJobId === jid;
        const details = [];
        if (job.mode) details.push(String(job.mode));
        if (job.model) details.push(String(job.model));
        if (job.project) details.push(baseName(job.project));
        if (typeof job.idle_s === 'number') details.push(t('静默 ', 'idle ') + formatDuration(job.idle_s));
        else if (typeof job.elapsed_s === 'number') details.push(formatDuration(job.elapsed_s));
        else if (typeof job.age_s === 'number') details.push(formatDuration(job.age_s));
        if (job.wait_reason) details.push('wait: ' + job.wait_reason);
        if (job.awaiting_question) {
          details.push(t('等待回答', 'awaiting question') + (job.question ? ': ' + String(job.question) : (job.approval_prompt ? ': ' + String(job.approval_prompt) : '')));
        } else if (job.awaiting_approval) {
          details.push(t('等待授权', 'awaiting approval') + (job.approval_prompt ? ': ' + String(job.approval_prompt) : ''));
        }
        if (job.cancel_requested) details.push(t('已请求取消', 'cancel requested'));
        if (job.error) details.push('err: ' + job.error);

        const actions = [];
        if (isBusy) {
          const isForce = !!job.cancel_requested;
          if (confirming) {
            actions.push(
              el('button', {
                type: 'button',
                class: 'sm danger',
                disabled: state.busy,
                onclick: async () => {
                  state.confirmCancelJobId = null;
                  await callTool('cancel_job', isForce ? { job_id: jid, force: true } : { job_id: jid });
                  await refreshAll({ silent: true });
                },
              }, isForce ? t('确认强制结束', 'Confirm Force Cancel') : t('确认取消', 'Confirm Cancel')),
              el('button', {
                type: 'button',
                class: 'sm',
                disabled: state.busy,
                onclick: () => { state.confirmCancelJobId = null; render(); },
              }, t('放弃', 'Keep')),
            );
          } else {
            actions.push(
              el('button', {
                type: 'button',
                class: isForce ? 'sm danger' : 'sm',
                disabled: state.busy,
                onclick: () => { state.confirmCancelJobId = jid; render(); },
              }, isForce ? t('强制结束', 'Force Cancel') : t('取消', 'Cancel')),
            );
          }
        }

        const badges = [stateBadge(st), el('span', { class: 'mono' }, jid.slice(0, 12))];
        if (job.model_downgraded) {
          badges.push(
            el('span', { class: 'pill warn' },
              t('模型降级 ', 'downgraded: ') + String(job.model || '?') + ' → ' + String(job.actual_model || '?')
            )
          );
        }
        if (job.incomplete) {
          badges.push(el('span', { class: 'pill warn' }, t('部分输出', 'incomplete')));
        }

        let questionBox = null;
        if (isBusy && job.awaiting_question) {
          const opts = Array.isArray(job.question_options) ? job.question_options : [];
          const optButtons = opts.map((optText, idx) =>
            el('button', {
              type: 'button',
              class: 'sm q-opt-btn',
              disabled: state.busy,
              onclick: async () => {
                await callTool('worker_ui_action', {
                  action: 'answer_question',
                  job_id: jid,
                  choice: idx + 1,
                });
                await refreshAll({ silent: true });
              },
            }, String(optText))
          );
          const customInput = el('input', {
            type: 'text',
            placeholder: t('输入自定义回答…', 'Type custom answer…'),
            value: state.customAnswers[jid] || '',
            disabled: state.busy,
            oninput: (ev) => { state.customAnswers[jid] = ev.target.value; },
          });
          const sendCustomBtn = el('button', {
            type: 'button',
            class: 'sm primary',
            disabled: state.busy,
            onclick: async () => {
              const txt = (state.customAnswers[jid] || '').trim();
              if (!txt) return;
              state.customAnswers[jid] = '';
              await callTool('worker_ui_action', {
                action: 'answer_question',
                job_id: jid,
                text: txt,
              });
              await refreshAll({ silent: true });
            },
          }, t('提交', 'Submit'));
          const dismissBtn = el('button', {
            type: 'button',
            class: 'sm',
            disabled: state.busy,
            onclick: async () => {
              await callTool('worker_ui_action', {
                action: 'answer_question',
                job_id: jid,
                dismiss: true,
              });
              await refreshAll({ silent: true });
            },
          }, t('关闭卡片', 'Dismiss'));

          questionBox = el('div', { class: 'q-box' },
            el('div', { class: 'row' },
              el('span', { class: 'q-title' }, String(job.question || t('Gemini 正在等待选择', 'Gemini needs your answer'))),
              dismissBtn,
            ),
            optButtons.length ? el('div', { class: 'q-opts' }, ...optButtons) : null,
            job.question_allows_custom_answer !== false
              ? el('div', { class: 'q-custom' }, customInput, sendCustomBtn)
              : null,
          );
        }

        nodes.push(
          el('div', { class: 'job-item' },
            el('div', { class: 'row' },
              el('div', { class: 'btn-row' }, ...badges),
              actions.length ? el('div', { class: 'btn-row' }, ...actions) : null,
            ),
            details.length ? el('div', { class: 'kv' }, details.join(' · ')) : null,
            questionBox,
          )
        );
      }
    }

    const totalInfo = state.history && typeof state.history.total_jobs === 'number'
      ? t('总计 ', 'Total ') + state.history.total_jobs
      : '';

    return el('div', { class: 'card' },
      el('div', { class: 'row' },
        el('span', { class: 'section-title' }, t('队列与近期任务', 'Queue & Recent Jobs')),
        totalInfo ? el('span', { class: 'faint' }, totalInfo) : null,
      ),
      el('div', { class: 'job-list' }, ...nodes),
    );
  }

  function render() {
    root.textContent = '';
    const h = state.health || {};
    const wState = h.worker_state || h.state || (state.loading ? 'loading' : 'unknown');
    const running = h.running !== undefined ? h.running : '-';
    const queued = h.queued !== undefined ? h.queued : '-';
    const maxRun = h.max_running !== undefined ? h.max_running : '-';
    const rss = typeof h.gemini_rss_mb === 'number' ? h.gemini_rss_mb + ' MB' : '-';

    root.appendChild(
      el('div', { class: 'card' },
        el('div', { class: 'row' },
          el('div', { class: 'btn-row' },
            el('span', { class: 'title' }, 'Gemini Worker'),
            stateBadge(wState),
          ),
          el('div', { class: 'btn-row' },
            el('button', {
              type: 'button',
              class: 'sm',
              onclick: () => {
                lang = lang === 'zh' ? 'en' : 'zh';
                render();
              },
            }, lang === 'zh' ? 'EN' : '简'),
            el('button', {
              type: 'button',
              class: 'sm',
              disabled: state.busy,
              onclick: () => {
                state.autoRefresh = !state.autoRefresh;
                render();
                schedulePoll();
              },
            }, state.autoRefresh ? t('自动刷新: 开', 'Auto: ON') : t('自动刷新: 关', 'Auto: OFF')),
            el('button', {
              type: 'button',
              class: 'sm primary',
              disabled: state.busy,
              onclick: () => refreshAll(),
            }, state.busy ? t('加载中…', 'Loading…') : t('刷新', 'Refresh')),
          ),
        ),
        el('div', { class: 'metrics' },
          el('div', { class: 'metric' },
            el('div', { class: 'metric-val' }, String(running) + ' / ' + String(maxRun)),
            el('div', { class: 'metric-lbl' }, t('并发运行', 'Running / Max')),
          ),
          el('div', { class: 'metric' },
            el('div', { class: 'metric-val' }, String(queued)),
            el('div', { class: 'metric-lbl' }, t('排队中', 'Queued')),
          ),
          el('div', { class: 'metric' },
            el('div', { class: 'metric-val' }, rss),
            el('div', { class: 'metric-lbl' }, 'Gemini RSS'),
          ),
        ),
      )
    );

    if (state.banner) {
      root.appendChild(el('div', { class: 'banner ' + (state.banner.kind || 'info') }, String(state.banner.text || '')));
    }

    if (h.mcp_restart_recommended) {
      root.appendChild(
        el('div', { class: 'banner warn' },
          el('div', { style: 'font-weight:600;' }, t('检测到本机已升级，建议重启宿主客户端', 'App Upgraded — Restart MCP Host Recommended')),
          el('div', {}, String(h.client_version_notice || t('本机 Gemini Worker.app 版本高于当前 MCP 子进程，重启宿主客户端即可加载新工具与指令。', 'Installed Gemini Worker.app is newer than this MCP subprocess. Restart your MCP host to load updated tools and instructions.'))),
        )
      );
    }

    if (h.update && h.update.update_available && h.update.latest_version) {
      root.appendChild(
        el('div', { class: 'banner info' },
          el('div', { style: 'font-weight:600;' }, t('发现新版本 v', 'Update Available: v') + String(h.update.latest_version)),
          el('div', {}, String(h.update.notice || '')),
          h.update.release_url ? el('div', { class: 'mono faint' }, String(h.update.release_url)) : null,
        )
      );
    }

    if (h.self_heal && (h.self_heal.circuit_open || (h.self_heal.liveness_stalled_s || 0) > 0)) {
      const shReason = h.self_heal.circuit_open
        ? String(h.self_heal.circuit_reason || 'self_heal_circuit_open')
        : ('serial_queue_stalled (' + String(h.self_heal.liveness_stalled_s) + 's)');
      root.appendChild(
        el('div', { class: 'banner warn' },
          el('div', { style: 'font-weight:600;' },
            h.self_heal.circuit_open
              ? t('队列自愈已触发熔断保护（L4）', 'Queue Self-Heal Circuit Breaker Open (L4)')
              : t('看门狗检测到串行调度队列短暂阻塞', 'Watchdog Detected Serial Queue Stall')),
          el('div', {}, shReason),
          h.self_heal.incident_file ? el('div', { class: 'mono faint' }, String(h.self_heal.incident_file)) : null,
        )
      );
    }

    if (h.blocked_reason) {
      const clearBtns = state.confirmClearBlocker
        ? [
            el('button', {
              type: 'button',
              class: 'sm danger',
              disabled: state.busy,
              onclick: async () => {
                state.confirmClearBlocker = false;
                await callTool('worker_ui_action', { action: 'clear_blocker', confirm_clear: true, clear_draft: true, cancel_queued: false });
                await refreshAll({ silent: true });
              },
            }, t('我已确认 · 清空草稿/还原窗口', 'Confirm · Clear Draft / Unminimize')),
            el('button', {
              type: 'button',
              class: 'sm',
              disabled: state.busy,
              onclick: () => { state.confirmClearBlocker = false; render(); },
            }, t('取消', 'Cancel')),
          ]
        : [
            el('button', {
              type: 'button',
              class: 'sm',
              disabled: state.busy,
              onclick: () => { state.confirmClearBlocker = true; render(); },
            }, t('解除 UI 阻塞…', 'Clear Blocker…')),
          ];
      root.appendChild(
        el('div', { class: 'banner warn' },
          el('div', { style: 'font-weight:600;' }, t('检测到 Gemini 界面阻塞', 'Gemini UI Blocker Detected') + ' (' + String(h.worker_state || h.state || '') + ')'),
          el('div', {}, String(h.blocked_reason)),
          el('div', { class: 'btn-row' }, ...clearBtns),
        )
      );
    }

    root.appendChild(renderControlsCard());
    root.appendChild(renderUsageCard());
    root.appendChild(renderQueueAndHistory());

    if (state.showHygieneTip) {
      root.appendChild(
        el('div', { class: 'tip-bar' },
          el('span', {}, t(
            '提示：保持 Gemini 历史记录开启以防模型静默回退 Auto；并行编码时建议关闭 Gemini 记忆以防跨会话串台。',
            'Tip: Keep Gemini History ON so explicit models do not fall back to Auto; disable Gemini Memory during parallel coding to avoid context bleed.'
          )),
          el('button', {
            type: 'button',
            class: 'sm',
            onclick: () => { state.showHygieneTip = false; render(); },
          }, '×'),
        )
      );
    }

    const defaults = (h.defaults && typeof h.defaults === 'object') ? h.defaults : null;
    if (defaults) {
      const chatDef = defaults.chat || {};
      const taskDef = defaults.task || {};
      const parts = [
        'Chat: ' + (chatDef.model || '-') + (chatDef.thinking ? ' (' + chatDef.thinking + ')' : ''),
        'Task: ' + (taskDef.model || '-') + (taskDef.fixed_home ? ' · fixed_home' : ''),
      ];
      if (Array.isArray(h.custom_models) && h.custom_models.length) {
        parts.push('custom: ' + h.custom_models.join(', '));
      }
      root.appendChild(el('div', { class: 'faint', style: 'text-align:center;' }, parts.join(' · ')));
    }

    root.appendChild(
      el('div', { class: 'foot' },
        'Gemini Worker v' + APP_VERSION + ' · ' + t('原生 macOS 辅助功能桥接 · 默认零网络监听', 'Native macOS Accessibility bridge · Zero default network listeners'),
      )
    );
    reportSize();
  }

  function teardown() {
    if (disposed) return;
    disposed = true;
    clearPoll();
    if (bootstrapTimer) { clearTimeout(bootstrapTimer); bootstrapTimer = null; }
    if (resizeObserver) { resizeObserver.disconnect(); resizeObserver = null; }
    for (const waiter of pendingRpc.values()) {
      waiter.reject(new Error('Panel closed'));
    }
    pendingRpc.clear();
  }

  window.addEventListener('message', (event) => {
    if (disposed) return;
    if (event.source !== window.parent) return;
    if (trustedHostOrigin && event.origin && event.origin !== trustedHostOrigin) return;
    const msg = event.data;
    if (!msg || typeof msg !== 'object' || msg.jsonrpc !== '2.0') return;
    if (!trustedHostOrigin && event.origin && event.origin !== 'null') {
      trustedHostOrigin = event.origin;
    }

    if (Object.prototype.hasOwnProperty.call(msg, 'id') && !msg.method) {
      const waiter = pendingRpc.get(msg.id);
      if (!waiter) return;
      pendingRpc.delete(msg.id);
      if (msg.error) waiter.reject(new Error((msg.error && msg.error.message) || 'Host RPC error'));
      else waiter.resolve(msg.result);
      return;
    }
    if (msg.method === 'ping' && Object.prototype.hasOwnProperty.call(msg, 'id')) {
      postRpc({ jsonrpc: '2.0', id: msg.id, result: {} });
      return;
    }
    if (msg.method === 'ui/resource-teardown' && Object.prototype.hasOwnProperty.call(msg, 'id')) {
      postRpc({ jsonrpc: '2.0', id: msg.id, result: {} });
      teardown();
      return;
    }
    if (msg.method === 'ui/notifications/host-context-changed') {
      applyHostContext(msg.params);
      return;
    }
    if (msg.method === 'ui/notifications/tool-input') {
      state.loading = true;
      render();
      return;
    }
    if (msg.method === 'ui/notifications/tool-result') {
      receivedInitialResult = true;
      const params = msg.params;
      if (params && params.isError) {
        state.loading = false;
        const text = (params.content && params.content[0] && params.content[0].text) || t('操作失败', 'Operation failed');
        state.banner = { kind: 'err', text };
        render();
      } else {
        ingestPayload(extractPayload(params));
        render();
        if (!state.history) callTool('list_jobs', { limit: 10 }, { silent: true });
      }
      schedulePoll();
      return;
    }
    if (msg.method === 'ui/notifications/tool-cancelled') {
      state.loading = false;
      state.busy = false;
      state.banner = { kind: 'info', text: t('操作已取消。', 'Operation cancelled.') };
      render();
    }
  });

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) clearPoll();
    else schedulePoll();
  });
  window.addEventListener('pagehide', teardown);

  if (typeof ResizeObserver === 'function') {
    resizeObserver = new ResizeObserver(() => reportSize());
    resizeObserver.observe(document.documentElement);
  }

  render();

  sendRequest('ui/initialize', {
    appInfo: { name: 'gemini-worker-panel', version: APP_VERSION },
    appCapabilities: {},
    protocolVersion: PROTOCOL_VERSION,
  })
    .then((res) => {
      if (disposed) return;
      initialized = true;
      if (res && res.hostContext) applyHostContext(res.hostContext);
      sendNotification('ui/notifications/initialized', {});
      reportSize();
      bootstrapTimer = setTimeout(() => {
        bootstrapTimer = null;
        if (!disposed && !receivedInitialResult) {
          refreshAll({ silent: true });
        }
      }, 150);
    })
    .catch((err) => {
      if (disposed) return;
      state.loading = false;
      state.banner = { kind: 'err', text: 'Failed to connect to host: ' + ((err && err.message) || 'unknown error') };
      render();
    });
})();
</script>
</body>
</html>
"""###
}
