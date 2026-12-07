// QaztribberLight: интерфейс. Логика повторяет Mac-версию (LiteModel.swift, QaztribberLiteApp.swift):
// файлы сначала попадают в список с плеером, распознавание по кнопке, очередь строго по одному.
"use strict";

const T = window.__TAURI__;
const invoke = T.core.invoke;
const listen = T.event.listen;
const $ = (id) => document.getElementById(id);

const TELEGRAM = "https://t.me/nurlan_nursultan";
const VIDEO_EXT = ["mp4", "mov", "m4v"];
// WebView2 не играет эти форматы: прослушивание недоступно, распознавание работает.
const NO_PREVIEW_EXT = ["aif", "aiff", "aifc", "caf"];

const state = {
  version: "",
  auth: null,
  modelReady: false,
  download: null,
  update: null,
  items: [],
  selection: null,
  language: "auto",
  showRaw: false,
  queue: [],
  working: false,
  loadingModel: false,
  recording: false,
  recordingSource: null,
  extensions: [],
  error: null,
};

let nextId = 1;

// ───────────── Утилиты ─────────────

function formatDuration(sec) {
  const s = Math.max(0, Math.round(sec));
  const p = (n) => String(n).padStart(2, "0");
  return s >= 3600 ? `${Math.floor(s / 3600)}:${p(Math.floor(s / 60) % 60)}:${p(s % 60)}` : `${Math.floor(s / 60)}:${p(s % 60)}`;
}

function formatTimer(sec) {
  const s = Math.max(0, Math.floor(sec));
  const p = (n) => String(n).padStart(2, "0");
  return s >= 3600 ? `${Math.floor(s / 3600)}:${p(Math.floor(s / 60) % 60)}:${p(s % 60)}` : `${Math.floor(s / 60)}:${p(s % 60)}`;
}

function plural(n, one, few, many) {
  const n10 = n % 10, n100 = n % 100;
  if (n10 === 1 && n100 !== 11) return one;
  if (n10 >= 2 && n10 <= 4 && !(n100 >= 12 && n100 <= 14)) return few;
  return many;
}

function baseName(path) { return path.split(/[\\/]/).pop(); }
function dirName(path) { const i = Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\")); return i > 0 ? path.slice(0, i) : path; }
function ext(path) { const n = baseName(path); const i = n.lastIndexOf("."); return i > 0 ? n.slice(i + 1).toLowerCase() : ""; }
function stripExt(name) { const i = name.lastIndexOf("."); return i > 0 ? name.slice(0, i) : name; }
function el(tag, attrs = {}, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === "class") e.className = v;
    else if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null && v !== false) e.setAttribute(k, v === true ? "" : v);
  }
  for (const c of children.flat()) if (c !== null && c !== undefined && c !== false) e.append(c);
  return e;
}
function openUrl(url) { T.opener.openUrl(url).catch((e) => showError(String(e))); }

function showError(text) { state.error = text; renderError(); }

function dialog(title, text, buttons) {
  return new Promise((resolve) => {
    const d = $("dialog");
    $("dialog-title").textContent = title;
    $("dialog-text").textContent = text;
    const box = $("dialog-buttons");
    box.replaceChildren();
    for (const b of buttons) {
      box.append(el("button", { class: "btn" + (b.primary ? " primary" : ""), onclick: () => { d.close(); resolve(b.value); } }, b.label));
    }
    d.onclose = () => resolve(null);
    d.showModal();
  });
}

// ───────────── Экраны до входа ─────────────

let registerMode = false;

function renderGate() {
  const a = state.auth;
  const showApp = a && a.state === "approved" && state.modelReady;
  $("app").hidden = !showApp;
  $("gate").hidden = showApp;
  if (showApp) return;
  for (const id of ["gate-loading", "gate-auth", "gate-pending", "gate-download"]) $(id).hidden = true;
  if (!a || a.state === "loading") {
    $("gate-title").textContent = "QaztribberLight";
    $("gate-subtitle").textContent = "Проверка доступа…";
    $("gate-loading").hidden = false;
  } else if (a.state === "signedOut") {
    $("gate-title").textContent = "QaztribberLight";
    $("gate-subtitle").textContent = registerMode
      ? "Создайте аккаунт. После регистрации доступ откроет администратор."
      : "Войдите тем же аккаунтом, что и в QazTriber";
    $("gate-auth").hidden = false;
    $("auth-submit").textContent = a.busy ? "Подождите…" : (registerMode ? "Зарегистрироваться" : "Войти");
    $("auth-submit").disabled = a.busy;
    $("auth-password").placeholder = registerMode ? "Пароль (от 6 символов)" : "Пароль";
    $("auth-password").autocomplete = registerMode ? "new-password" : "current-password";
    $("auth-toggle").textContent = registerMode ? "Уже есть аккаунт? Войти" : "Нет аккаунта? Зарегистрироваться";
    $("auth-error").hidden = !a.error;
    $("auth-error").textContent = a.error || "";
    $("auth-google").hidden = a.waitingForBrowser;
    $("auth-google").disabled = a.busy;
    $("auth-google-wait").hidden = !a.waitingForBrowser;
  } else if (a.state === "pending") {
    $("gate-title").textContent = "Ожидает одобрения";
    $("gate-subtitle").textContent = "Заявка отправлена администратору. Приложение откроется само, как только доступ одобрят.";
    $("gate-pending").hidden = false;
    $("pending-email").textContent = a.email || "";
  } else {
    // Одобрен, но модели нет.
    $("gate-title").textContent = "Загрузка модели распознавания";
    $("gate-subtitle").textContent = "Нужна один раз, около 830 МБ. Потом всё работает без интернета.";
    $("gate-download").hidden = false;
    renderDownload();
  }
}

function renderDownload() {
  const d = state.download || { state: "idle" };
  const active = d.state === "downloading" || d.state === "verifying";
  $("dl-start").hidden = active;
  $("dl-start").textContent = d.state === "failed" ? "Повторить (докачка продолжится)" : "Скачать модель";
  $("dl-progress").hidden = !active;
  $("dl-error").hidden = d.state !== "failed";
  $("dl-error").textContent = d.state === "failed" ? `Не удалось скачать: ${d.error || ""}` : "";
  const frac = d.total > 0 ? d.downloaded / d.total : 0;
  $("dl-bar").style.width = `${(frac * 100).toFixed(1)}%`;
  $("dl-text").textContent = d.state === "verifying"
    ? `Проверка ${d.file}…`
    : `${(d.downloaded / 1e6).toFixed(0)} из ${(d.total / 1e6).toFixed(0)} МБ`;
}

async function onAuth(a) {
  const wasApproved = state.auth && state.auth.state === "approved";
  state.auth = a;
  if (a.state === "approved" && !wasApproved) await checkModel(true);
  if (a.state === "signedOut") {
    for (const id of ["account-dialog", "password-dialog"]) if ($(id).open) $(id).close();
    $("account-google-wait").hidden = true;
  }
  renderGate();
  renderMenu();
}

async function checkModel(autostart) {
  const s = await invoke("model_status");
  state.download = s.download;
  state.modelReady = s.installed;
  if (state.modelReady) await loadLanguages();
  else if (autostart && (!s.download || !s.download.state || s.download.state === "idle")) invoke("model_download");
}

async function loadLanguages() {
  const langs = await invoke("model_languages");
  const sel = $("lang");
  sel.replaceChildren(el("option", { value: "auto" }, "Язык: авто"), ...langs.map((l) => el("option", { value: l.code }, l.name)));
  sel.value = state.language;
}

function setupGate() {
  $("gate-auth").addEventListener("submit", (e) => {
    e.preventDefault();
    const email = $("auth-email").value.trim(), password = $("auth-password").value;
    if (!email || !password) return;
    invoke(registerMode ? "auth_sign_up" : "auth_sign_in", { email, password });
  });
  $("auth-toggle").onclick = () => { registerMode = !registerMode; if (state.auth) state.auth.error = null; renderGate(); };
  $("auth-google").onclick = () => invoke("auth_google");
  $("auth-google-cancel").onclick = () => invoke("auth_cancel_google");
  $("pending-check").onclick = () => invoke("auth_refresh");
  $("pending-signout").onclick = () => invoke("auth_sign_out");
  $("dl-start").onclick = () => invoke("model_download");
  $("dl-cancel").onclick = () => invoke("model_cancel_download");
}

// ───────────── Список файлов ─────────────

function selected() { return state.items.find((i) => i.id === state.selection); }
function itemById(id) { return state.items.find((i) => i.id === id); }
function canEnqueue(item) { return ["added", "failed", "cancelled", "done"].includes(item.status); }
function pendingCount() { return state.items.filter((i) => ["added", "failed", "cancelled"].includes(i.status)).length; }
function isBusy() { return state.items.some((i) => i.status === "queued" || i.status === "processing"); }

async function addPaths(paths) {
  let last = null;
  for (const path of paths) {
    if (!state.extensions.includes(ext(path))) {
      showError(`Формат не поддерживается: ${baseName(path)}`);
      continue;
    }
    const existing = state.items.find((i) => i.path === path);
    if (existing) { last = existing.id; continue; }
    const item = {
      id: `f${nextId++}`, path, name: baseName(path), duration: null, status: "added", progress: 0,
      language: "auto", transcript: null, error: null, stage: "", log: [], startedAt: null, finishedAt: null,
    };
    state.items.push(item);
    last = item.id;
    probeDuration(item);
  }
  if (last) state.selection = last;
  renderList();
  renderDetail();
}

/// Длительность через медиа-элемент WebView (без полного декодирования).
function probeDuration(item) {
  if (NO_PREVIEW_EXT.includes(ext(item.path))) return;
  const m = document.createElement(VIDEO_EXT.includes(ext(item.path)) ? "video" : "audio");
  m.preload = "metadata";
  m.onloadedmetadata = () => {
    if (isFinite(m.duration) && m.duration > 0) { item.duration = m.duration; renderList(); }
    m.removeAttribute("src"); m.load();
  };
  m.onerror = () => { m.removeAttribute("src"); };
  m.src = T.core.convertFileSrc(item.path);
}

// ───────────── Журнал ─────────────
// Список с результатами хранится между запусками (journal.json). Сохраняется, только когда
// меняется состав списка или результаты, прогресс распознавания журнал не трогает.

let journalSignature = "";
let journalTimer = null;

function saveJournal() {
  const sig = state.items.map((i) => `${i.path}|${i.transcript ? 1 : 0}|${i.duration || 0}|${i.finishedAt || 0}`).join("\n");
  if (sig === journalSignature) return;
  journalSignature = sig;
  clearTimeout(journalTimer);
  journalTimer = setTimeout(() => {
    const entries = state.items.map((i) => ({
      path: i.path, duration: i.duration, language: i.language, transcript: i.transcript, finishedAt: i.finishedAt,
    }));
    invoke("journal_save", { entries }).catch((e) => showError(`Не удалось сохранить журнал: ${e}`));
  }, 500);
}

async function loadJournal() {
  const entries = await invoke("journal_load").catch(() => []);
  for (const e of entries) {
    if (!e || !e.path || state.items.some((i) => i.path === e.path)) continue;
    state.items.push({
      id: `f${nextId++}`, path: e.path, name: baseName(e.path), duration: e.duration || null,
      status: e.transcript ? "done" : "added", progress: e.transcript ? 1 : 0, language: e.language || "auto",
      transcript: e.transcript || null, error: null, stage: "", log: [], startedAt: null, finishedAt: e.finishedAt || null,
    });
  }
  if (state.items.length) state.selection = state.items[state.items.length - 1].id;
}

/// Запись, сделанная в приложении: лежит в папке записей и удаляется вместе с пунктом списка.
function isRecording(item) {
  if (!state.recordingsDir) return false;
  const dir = state.recordingsDir.replace(/[\\/]+$/, "").toLowerCase();
  const parent = item.path.replace(/[\\/][^\\/]*$/, "").toLowerCase();
  return parent === dir;
}

async function removeItem(id) {
  const item = itemById(id);
  if (!item) return;
  if (isRecording(item)) {
    const ok = await dialog(`Удалить запись «${item.name}»?`, "Запись будет удалена из списка и с компьютера (в Корзину).",
      [{ label: "Отмена", value: false }, { label: "Удалить", value: true, primary: true }]);
    if (!ok) return;
    try { await invoke("delete_recording", { path: item.path }); }
    catch (e) { showError(String(e)); return; }
  }
  cancel(id);
  state.items = state.items.filter((i) => i.id !== id);
  if (state.selection === id) state.selection = state.items[0] ? state.items[0].id : null;
  renderList();
  renderDetail();
}

const STATUS_ICON = { added: "〰", queued: "◷", processing: "◉", done: "✔", failed: "!", cancelled: "✕" };

function statusText(item) {
  switch (item.status) {
    case "added": return "Не распознан";
    case "queued": return "В очереди";
    case "processing": return `Распознаётся ${Math.round(item.progress * 100)}%`;
    case "done": return "Готово";
    case "failed": return "Ошибка";
    case "cancelled": return "Отменён";
  }
  return "";
}

function renderList() {
  saveJournal();
  const ul = $("file-list");
  ul.replaceChildren(...state.items.map((item) => {
    const li = el("li", {
      class: "file-item" + (item.id === state.selection ? " selected" : ""),
      onclick: () => { state.selection = item.id; renderList(); renderDetail(); },
      oncontextmenu: (e) => { e.preventDefault(); showContextMenu(e.clientX, e.clientY, item); },
      title: item.path,
    },
      el("div", { class: `status-icon st-${item.status}` }, STATUS_ICON[item.status]),
      el("div", { class: "info" },
        el("div", { class: "name" }, item.name),
        el("div", { class: "meta" }, item.duration ? el("span", { class: "mono" }, formatDuration(item.duration)) : null, el("span", {}, statusText(item))),
        item.status === "processing" ? el("div", { class: "progress" }, el("div", { style: `width:${item.progress * 100}%` })) : null,
        item.status === "processing" ? el("div", { class: "stage" }, item.stage) : null,
      ));
    return li;
  }));
  $("list-empty").hidden = state.items.length > 0;
  $("busy-line").hidden = !(state.loadingModel || state.working);
  $("busy-text").textContent = state.loadingModel ? "Загрузка модели…" : "Идёт распознавание";
  $("btn-all").disabled = pendingCount() === 0;
}

function showContextMenu(x, y, item) {
  const m = $("context-menu");
  const buttons = [];
  if (canEnqueue(item)) buttons.push(el("button", { onclick: () => enqueue(item.id) }, "Транскрибировать"));
  if (item.status === "queued" || item.status === "processing") buttons.push(el("button", { onclick: () => cancel(item.id) }, "Отменить"));
  buttons.push(el("button", { onclick: () => T.opener.revealItemInDir(item.path).catch((e) => showError(String(e))) }, "Показать в папке"));
  buttons.push(el("hr"));
  buttons.push(el("button", { class: "danger", onclick: () => removeItem(item.id) }, isRecording(item) ? "Удалить запись…" : "Убрать из списка"));
  m.replaceChildren(...buttons);
  m.hidden = false;
  const r = m.getBoundingClientRect();
  m.style.left = `${Math.min(x, innerWidth - r.width - 6)}px`;
  m.style.top = `${Math.min(y, innerHeight - r.height - 6)}px`;
}

// ───────────── Карточка файла ─────────────

let currentDetailId = null;

function transcriptText(item) {
  if (!item.transcript) return "";
  const segs = item.transcript.heads[state.showRaw ? "raw" : "e2e"] || [];
  return segs.map((s) => s.text).filter((t) => t).join(" ");
}

function renderDetail() {
  const item = selected();
  $("empty").hidden = !!item;
  $("detail").hidden = !item;
  if (!item) { currentDetailId = null; $("detail").replaceChildren(); return; }
  const box = $("detail");
  // Плеер пересоздаётся только при смене файла, чтобы не сбивать воспроизведение.
  if (currentDetailId !== item.id) {
    currentDetailId = item.id;
    const e = ext(item.path);
    let player;
    if (NO_PREVIEW_EXT.includes(e)) {
      player = el("div", { class: "player-note" }, "Прослушивание этого формата недоступно, распознавание работает.");
    } else {
      player = el(VIDEO_EXT.includes(e) ? "video" : "audio", { class: "player", controls: true, preload: "metadata", src: T.core.convertFileSrc(item.path) });
      player.onerror = () => player.replaceWith(el("div", { class: "player-note" }, "Не удалось открыть файл для прослушивания, распознавание всё равно возможно."));
    }
    box.replaceChildren(
      el("div", {},
        el("div", { class: "detail-title", title: item.name }, item.name),
        el("div", { class: "detail-path", title: dirName(item.path) }, dirName(item.path))),
      player,
      el("div", { id: "dynamic" }),
    );
  }
  const dyn = $("dynamic");
  const parts = [];

  // Кнопки действия
  const bar = el("div", { class: "action-bar" });
  if (item.status === "queued" || item.status === "processing") {
    if (item.status === "processing") {
      bar.append(el("div", { class: "progress" }, el("div", { style: `width:${item.progress * 100}%` })),
        el("span", { class: "muted mono" }, `${Math.round(item.progress * 100)}%`));
    } else {
      bar.append(el("span", { class: "st-queued" }, "◷ В очереди"));
    }
    bar.append(el("button", { class: "btn", onclick: () => cancel(item.id) }, "✕ Отменить"));
  } else {
    bar.append(el("button", { class: "btn primary large", title: "Ctrl+Enter", onclick: () => enqueue(item.id) },
      item.status === "done" ? "↻ Распознать заново" : "Транскрибировать"));
  }
  parts.push(bar);

  // Строка состояния и журнал этапов
  if (item.log.length || item.status === "queued") {
    const running = item.status === "processing" || item.status === "queued";
    let elapsed = "";
    if (item.startedAt) elapsed = formatDuration(((item.finishedAt || Date.now()) - item.startedAt) / 1000);
    const panel = el("div", { class: "status-panel" },
      el("div", { class: "status-head" },
        running ? el("div", { class: "spinner small" }) : el("span", { class: `st-${item.status}` }, STATUS_ICON[item.status]),
        el("span", { class: "stage-text", title: item.stage }, item.stage),
        el("span", { class: "muted mono", id: "elapsed" }, elapsed),
        item.log.length ? el("button", { class: "btn flat icon-only", title: logOpen ? "Скрыть журнал" : "Показать журнал этапов", onclick: () => { logOpen = !logOpen; renderDetail(); } }, logOpen ? "▴" : "▾") : null),
    );
    if (logOpen && item.log.length) {
      const log = el("div", { class: "status-log" }, ...item.log.map((l) => el("div", {}, el("span", { class: "t" }, `${l.t.toFixed(1)} с`), el("span", {}, l.text))));
      panel.append(log);
      requestAnimationFrame(() => { log.scrollTop = log.scrollHeight; });
    }
    parts.push(panel);
  }
  if (item.error) parts.push(el("div", { class: "item-error" }, `⚠ ${item.error}`));

  // Текст
  if (item.transcript) {
    const text = transcriptText(item);
    const saveMenu = el("div", { class: "menu", hidden: true },
      el("button", { onclick: () => saveTxt(item) }, "Текст (.txt)"),
      el("button", { onclick: () => saveSrt(item) }, "Субтитры (.srt)"));
    const raw = el("input", { type: "checkbox" });
    raw.checked = state.showRaw;
    raw.onchange = () => { state.showRaw = raw.checked; renderDetail(); };
    parts.push(el("div", { class: "transcript-wrap" },
      el("div", { class: "transcript-head" },
        el("h3", {}, "Текст"),
        el("label", {}, raw, "Без пунктуации"),
        el("button", { class: "btn", onclick: () => copyText(item) }, "Копировать"),
        el("div", { class: "save-wrap" },
          el("button", { class: "btn", onclick: (e) => { e.stopPropagation(); saveMenu.hidden = !saveMenu.hidden; } }, "Сохранить ▾"),
          saveMenu)),
      el("div", { class: "transcript selectable" }, text || "Речь не распознана")));
  }
  dyn.replaceChildren(...parts);
}

let logOpen = true;

// Тикающее время в строке состояния.
setInterval(() => {
  const item = selected();
  const e = $("elapsed");
  if (item && e && item.status === "processing" && item.startedAt) e.textContent = formatDuration((Date.now() - item.startedAt) / 1000);
}, 1000);

async function copyText(item) {
  try { await navigator.clipboard.writeText(transcriptText(item)); }
  catch (e) { showError(`Не удалось скопировать: ${e}`); }
}

async function saveTxt(item) {
  const path = await T.dialog.save({ defaultPath: `${stripExt(item.name) || "транскрипт"}.txt`, filters: [{ name: "Текст", extensions: ["txt"] }] });
  if (!path) return;
  invoke("save_text", { path, content: transcriptText(item) }).catch((e) => showError(String(e)));
}

async function saveSrt(item) {
  const segs = (item.transcript.heads[state.showRaw ? "raw" : "e2e"] || []).filter((s) => s.text);
  const path = await T.dialog.save({ defaultPath: `${stripExt(item.name) || "транскрипт"}.srt`, filters: [{ name: "Субтитры", extensions: ["srt"] }] });
  if (!path) return;
  const ts = (t) => {
    const ms = Math.round(t * 1000), p = (n, w = 2) => String(n).padStart(w, "0");
    return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`;
  };
  const body = segs.map((s, i) => `${i + 1}\n${ts(s.start)} --> ${ts(s.end)}\n${s.text}\n`).join("\n");
  invoke("save_text", { path, content: body }).catch((e) => showError(String(e)));
}

// ───────────── Очередь ─────────────

function enqueue(id) {
  const item = itemById(id);
  if (!item || !canEnqueue(item)) return;
  const ahead = state.queue.length + (state.working ? 1 : 0);
  item.status = "queued";
  item.progress = 0;
  item.error = null;
  item.language = state.language;
  item.stage = ahead === 0 ? "Запуск…" : `В очереди: перед ним ${ahead} ${plural(ahead, "файл", "файла", "файлов")}`;
  item.log = [];
  item.startedAt = null;
  item.finishedAt = null;
  state.queue.push(id);
  renderList();
  renderDetail();
  runWorker();
}

function enqueueAll() {
  for (const item of state.items) if (["added", "failed", "cancelled"].includes(item.status)) enqueue(item.id);
}

function cancel(id) {
  const item = itemById(id);
  if (!item) return;
  if (item.status === "queued") {
    state.queue = state.queue.filter((q) => q !== id);
    item.status = "cancelled";
    item.stage = "Отменено";
  } else if (item.status === "processing") {
    invoke("cancel_transcription", { id });
  }
  renderList();
  renderDetail();
}

function setStage(item, text) {
  item.stage = text;
  const t = item.startedAt ? (Date.now() - item.startedAt) / 1000 : 0;
  item.log.push({ t, text });
  if (text.startsWith("Загрузка модели")) state.loadingModel = true;
  if (text.startsWith("Модель загружена") || text.startsWith("Модель уже")) state.loadingModel = false;
  if (item.id === state.selection) renderDetail();
  renderList();
}

async function runWorker() {
  if (state.working) return;
  state.working = true;
  while (state.queue.length) {
    const id = state.queue.shift();
    const item = itemById(id);
    if (!item) continue;
    item.status = "processing";
    item.progress = 0;
    item.log = [];
    item.startedAt = Date.now();
    item.finishedAt = null;
    renderList();
    renderDetail();
    try {
      const result = await invoke("transcribe", { id, path: item.path, language: item.language });
      item.transcript = result;
      item.status = "done";
      item.progress = 1;
      item.finishedAt = Date.now();
      if (!item.duration) item.duration = result.duration;
      const took = (item.finishedAt - item.startedAt) / 1000;
      setStage(item, `Готово за ${formatDuration(took)} (в ${Math.round(result.duration / Math.max(took, 0.1))} раз быстрее записи)`);
    } catch (e) {
      const msg = String(e);
      item.finishedAt = Date.now();
      if (msg === "Отменено") {
        item.status = "cancelled";
        setStage(item, "Отменено");
      } else {
        item.status = "failed";
        item.error = msg;
        setStage(item, `Ошибка: ${msg}`);
      }
    }
    state.loadingModel = false;
  }
  state.working = false;
  renderList();
  renderDetail();
}

// ───────────── Запись: микрофон, системный звук или оба ─────────────

let recSeconds = 0;
const RECORD_SOURCES = { mic: "Микрофон", system: "Системный звук", both: "Система + микрофон" };
function recordSource() {
  const v = localStorage.getItem("recordSource");
  return RECORD_SOURCES[v] ? v : "mic";
}

function currentRecordSource() {
  return state.recording && state.recordingSource ? state.recordingSource : recordSource();
}

async function toggleRecording() {
  if (state.recording) {
    state.recording = false;
    renderRecording();
    try {
      const path = await invoke("record_stop");
      if (path) addPaths([path]);
    } catch (e) { showError(String(e)); }
    state.recordingSource = null;
    renderRecording();
  } else {
    const source = recordSource();
    try {
      recSeconds = 0;
      const status = await invoke("record_start", { source });
      recSeconds = Math.max(recSeconds, status.seconds || 0);
      state.recordingSource = status.source || source;
      state.recording = true;
      state.error = null;
      renderError();
    } catch (e) {
      showError(source === "system"
        ? `${e}. Проверьте, что колонки или наушники подключены.`
        : `${e}. Проверьте, что микрофон подключён и разрешён: Параметры Windows → Конфиденциальность → Микрофон.`);
    }
    renderRecording();
  }
}

function renderRecording() {
  const source = currentRecordSource();
  const what = RECORD_SOURCES[source].toLowerCase();
  $("rec-indicator").classList.toggle("idle", !state.recording);
  $("rec-indicator").setAttribute("aria-hidden", String(!state.recording));
  $("btn-record").classList.toggle("recording", state.recording);
  $("btn-record-label").textContent = state.recording ? "Остановить запись" : "Записать";
  $("btn-record").title = state.recording ? "Остановить запись (Ctrl+R)" : `Записать: ${what} (Ctrl+R)`;
  $("record-source").value = source;
  $("record-source").disabled = state.recording;
  $("record-source").title = `Режим записи: ${RECORD_SOURCES[source]}`;
  $("empty-record-label").textContent = `Записать: ${what}`;
  $("rec-time").textContent = formatTimer(recSeconds);
}

// ───────────── Обновления ─────────────

function renderUpdate() {
  const box = $("update-box");
  const u = state.update || {};
  if (u.state === "downloading" || u.state === "installing") {
    box.replaceChildren(el("div", { class: "row" }, el("div", { class: "spinner small" }),
      el("span", { class: "muted wide-label" }, u.state === "downloading" ? "Скачивание обновления…" : "Установка…")));
  } else if (u.available) {
    box.replaceChildren(el("button", {
      class: "btn primary", title: u.error || `Скачать и установить версию ${u.available.version}`,
      onclick: confirmUpdate,
    },
      el("span", { class: "wide-label" }, `⬇ Обновить до ${u.available.version}`),
      el("span", { class: "compact-icon" }, "⬇")));
  } else {
    box.replaceChildren();
  }
}

async function confirmUpdate() {
  const u = state.update;
  if (!u || !u.available) return;
  let text = (u.available.notes || "").trim();
  if (u.error) text = `Прошлая попытка: ${u.error}\n\n${text}`;
  if (isBusy()) text += "\n\nИдёт распознавание: оно будет прервано, результат незаконченных файлов не сохранится.";
  text += "\n\nПриложение закроется, установщик обновит его и откроет новую версию. Модель скачивать заново не нужно.";
  const ok = await dialog(`Обновить до версии ${u.available.version}?`, text.trim(),
    [{ label: "Позже", value: false }, { label: "Обновить и перезапустить", value: true, primary: true }]);
  if (ok) invoke("update_install").catch((e) => showError(`Не удалось обновить: ${e}`));
}

async function manualCheck() {
  let msg;
  try { msg = await invoke("update_check"); } catch (e) { msg = String(e); }
  const u = state.update;
  if (u && u.available && msg.startsWith("Доступна")) {
    const ok = await dialog("Проверка обновлений", msg, [{ label: "Позже", value: false }, { label: "Обновить", value: true, primary: true }]);
    if (ok) confirmUpdate();
  } else {
    await dialog("Проверка обновлений", msg, [{ label: "OK", value: true, primary: true }]);
  }
}

// ───────────── Меню и прочее ─────────────

function renderMenu() {
  const a = state.auth;
  const b = $("menu-signout");
  b.hidden = !a || a.state === "signedOut";
  b.textContent = a && a.email ? `Выйти из аккаунта (${a.email})` : "Выйти из аккаунта";
  renderAccount();
}

// ───────────── Учётная запись ─────────────

function renderAccount() {
  const a = state.auth;
  const visible = !!(a && a.state !== "signedOut" && a.email);
  $("account-box").hidden = !visible;
  if (!visible) return;
  $("account-email").textContent = a.email;
  $("account-provider").textContent = a.provider === "google" ? "Google" : "Email";
  $("account-avatar").textContent = (a.email[0] || "?").toUpperCase();
  $("account-dialog-email").textContent = a.email;
  $("account-dialog-name").textContent = a.displayName || "";
  $("account-dialog-name").hidden = !a.displayName;
  $("account-dialog-provider").textContent = a.provider === "google" ? "Вход через Google" : "Вход по email и паролю";
  $("account-dialog-status").textContent = a.state === "approved" ? "Доступ одобрен" : "Ожидает одобрения";
}

function openAccount() {
  renderAccount();
  $("account-error").hidden = true;
  $("account-google-wait").hidden = true;
  $("account-dialog").showModal();
}

async function deleteAccount() {
  const a = state.auth;
  if (!a) return;
  if (state.recording) {
    $("account-error").textContent = "Остановите запись перед удалением аккаунта.";
    $("account-error").hidden = false;
    return;
  }
  const ok = await dialog("Удалить аккаунт?",
    `Будут удалены аккаунт ${a.email} и его данные на сервере. Восстановить доступ будет нельзя.`,
    [{ label: "Отмена", value: false }, { label: "Продолжить", value: true, primary: true }]);
  if (!ok) return;
  $("account-error").hidden = true;
  if (a.provider === "google") {
    $("account-google-wait").hidden = false;
    await invoke("auth_delete_account_google").catch((e) => showError(String(e)));
    $("account-google-wait").hidden = true;
    if (!state.auth || state.auth.state === "signedOut") {
      $("account-dialog").close();
    } else if (state.auth.error) {
      $("account-error").textContent = state.auth.error;
      $("account-error").hidden = false;
    }
  } else {
    $("account-dialog").close();
    $("delete-email").textContent = `Введите пароль от ${a.email}, чтобы удалить аккаунт.`;
    $("delete-password").value = "";
    $("delete-error").hidden = true;
    $("password-dialog").showModal();
    $("delete-password").focus();
  }
}

function renderError() {
  $("error-banner").hidden = !state.error;
  $("error-text").textContent = state.error || "";
}

async function about() {
  const d = $("dialog");
  $("dialog-title").textContent = `QaztribberLight ${state.version}`;
  const link = el("a", { href: "#", onclick: (e) => { e.preventDefault(); openUrl(TELEGRAM); } }, "t.me/nurlan_nursultan");
  $("dialog-text").replaceChildren(
    "Локальная расшифровка казахской, русской и смешанной речи. Аудио не покидает компьютер.\n\nРазработано ТОО Aidi-Lab\nЗамечания и предложения: ", link);
  $("dialog-buttons").replaceChildren(el("button", { class: "btn primary", onclick: () => d.close() }, "OK"));
  d.onclose = null;
  d.showModal();
}

function setupApp() {
  $("btn-add").onclick = chooseFiles;
  $("empty-add").onclick = chooseFiles;
  $("btn-record").onclick = toggleRecording;
  $("empty-record").onclick = toggleRecording;
  $("btn-all").onclick = enqueueAll;
  $("lang").onchange = () => { state.language = $("lang").value; };
  $("record-source").onchange = () => { localStorage.setItem("recordSource", $("record-source").value); renderRecording(); };
  $("error-close").onclick = () => { state.error = null; renderError(); };
  $("btn-menu").onclick = (e) => { e.stopPropagation(); $("menu").hidden = !$("menu").hidden; };
  $("menu").onclick = (e) => {
    const action = e.target.dataset.action;
    $("menu").hidden = true;
    if (action === "check-update") manualCheck();
    if (action === "about") about();
    if (action === "signout") invoke("auth_sign_out");
  };
  $("account-box").onclick = openAccount;
  $("account-close").onclick = () => $("account-dialog").close();
  $("account-signout").onclick = () => { $("account-dialog").close(); invoke("auth_sign_out"); };
  $("account-delete").onclick = deleteAccount;
  $("account-google-cancel").onclick = () => invoke("auth_cancel_google");
  $("account-dialog").addEventListener("click", (e) => { if (e.target === $("account-dialog")) $("account-dialog").close(); });
  $("delete-cancel").onclick = () => $("password-dialog").close();
  $("delete-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const submit = $("delete-form").querySelector("button[type=submit]");
    submit.disabled = true;
    const snap = await invoke("auth_delete_account", { password: $("delete-password").value });
    submit.disabled = false;
    if (snap.state === "signedOut") {
      $("password-dialog").close();
    } else {
      $("delete-error").textContent = snap.error || "Не удалось удалить аккаунт";
      $("delete-error").hidden = false;
    }
  });
  document.addEventListener("click", () => {
    $("menu").hidden = true;
    $("context-menu").hidden = true;
    document.querySelectorAll(".save-wrap .menu").forEach((m) => { m.hidden = true; });
  });
  for (const a of document.querySelectorAll(".tg-link")) a.onclick = (e) => { e.preventDefault(); openUrl(TELEGRAM); };

  document.addEventListener("keydown", (e) => {
    if ($("app").hidden || !e.ctrlKey) return;
    const k = e.key.toLowerCase();
    if (k === "o" || k === "щ") { e.preventDefault(); chooseFiles(); }
    else if (k === "r" || k === "к") { e.preventDefault(); toggleRecording(); }
    else if (e.key === "Enter") { const i = selected(); if (i) { e.preventDefault(); enqueue(i.id); } }
  });

  // Перетаскивание файлов: Tauri отдаёт пути напрямую.
  T.webview.getCurrentWebview().onDragDropEvent((ev) => {
    const p = ev.payload;
    if (p.type === "enter" || p.type === "over") $("drop-overlay").hidden = $("app").hidden;
    else if (p.type === "leave") $("drop-overlay").hidden = true;
    else if (p.type === "drop") {
      $("drop-overlay").hidden = true;
      if (!$("app").hidden && p.paths && p.paths.length) addPaths(p.paths);
    }
  });
}

async function chooseFiles() {
  const picked = await T.dialog.open({
    multiple: true,
    filters: [{ name: "Аудио и видео", extensions: state.extensions }],
  });
  if (!picked) return;
  addPaths(Array.isArray(picked) ? picked : [picked]);
}

// ───────────── Запуск ─────────────

async function main() {
  state.version = await invoke("app_version");
  for (const s of document.querySelectorAll(".app-version")) s.textContent = state.version;
  state.extensions = await invoke("supported_extensions");
  state.recordingsDir = await invoke("recordings_dir");
  await loadJournal();
  journalSignature = state.items.map((i) => `${i.path}|${i.transcript ? 1 : 0}|${i.duration || 0}|${i.finishedAt || 0}`).join("\n");
  setupGate();
  setupApp();

  await listen("auth", (e) => onAuth(e.payload));
  await listen("download", async (e) => {
    state.download = e.payload;
    if (e.payload.state === "done") await checkModel(false);
    renderGate();
  });
  await listen("stage", (e) => { const i = itemById(e.payload.id); if (i) setStage(i, e.payload.text); });
  await listen("progress", (e) => {
    const i = itemById(e.payload.id);
    if (!i) return;
    i.progress = e.payload.value;
    renderList();
    if (i.id === state.selection) renderDetail();
  });
  await listen("record-level", (e) => {
    if (!state.recording) return;
    recSeconds = e.payload.seconds;
    if (e.payload.source && state.recordingSource !== e.payload.source) {
      state.recordingSource = e.payload.source;
      renderRecording();
    }
    $("rec-time").textContent = formatTimer(recSeconds);
    $("rec-level").style.width = `${Math.max(0, (e.payload.db + 80) / 80) * 100}%`;
  });
  document.addEventListener("visibilitychange", async () => {
    if (document.visibilityState !== "visible") return;
    const s = await invoke("record_status").catch(() => null);
    if (!s) return;
    state.recording = s.recording;
    state.recordingSource = s.recording ? s.source : null;
    recSeconds = s.seconds;
    renderRecording();
  });
  await listen("update", (e) => { state.update = e.payload; renderUpdate(); });

  state.update = await invoke("update_get");
  renderUpdate();
  await onAuth(await invoke("auth_get"));
  renderRecording();
  renderList();
  renderDetail();
  const initial = await invoke("initial_files");
  if (initial.length) addPaths(initial);
}

main().catch((e) => { document.body.textContent = `Ошибка запуска интерфейса: ${e}`; });
