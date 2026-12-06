// Marlin web companion entry point: wires state, SSE event stream, sessions,
// composer, approvals/questions/plan offers, model picker, dictation, push,
// pairing, and mobile visualViewport layout.

import {
  displayCwd,
  encodeClientMsg,
  formatAutocompact,
  formatRuntime,
  parseDaemonJson,
  parseSlashCommand,
  sessionCwd,
  sessionMark,
  shortModel,
  slashMatches,
  upsertSession,
} from './protocol.js';
import {
  lower,
  shellDisplayCommand,
  shellHtml,
  toolDisplayArg,
  toolDisplayName,
} from './shell_format.js';
import { createShellController } from './shell_view.js';
import { createDraftStore, createPersistence } from './storage.js';
import { createTranscriptController } from './transcript.js';

const $ = s => document.querySelector(s);
const SPIN_FRAMES = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
const MAX_ATTACHMENTS = 4;
const MAX_IMAGE_EDGE = 2048;

const persistence = createPersistence();
const drafts = createDraftStore(persistence);

const state = {
  sid: null,
  cur: null,
  es: null,
  lastSeq: 0,
  oldestSeq: 0,
  historyHasOlder: false,
  historyLoading: false,
  historyBlocks: [],
  approvalId: null,
  sessionsCache: [],
  unreadDone: new Set(),
  nextInputRequestId: Date.now(),
  homeDir: '',
  marlinVersion: '',
  replayed: false,
  pendingReading: null,
  pendingAttachments: [],
  pendingQuestion: null,
  foldedQuestionId: null,
  planProposalReady: false,
  slashSel: 0,
  pickerModels: [],
  pickerReqId: 0,
  pickerSpinTimer: null,
  pickerSpinIndex: 0,
  spinTimer: null,
  spinIndex: 0,
  interruptArmTimer: null,
  compactArmed: 0,
  compactShown: '',
  pageId: Math.floor(Math.random() * Number.MAX_SAFE_INTEGER) || 1,
  connectionReady: false,
  handoverToken: '',
  pushRegistration: null,
  pushSubscription: null,
  pushKey: null,
  recorder: null,
  recordTimer: null,
  transcribing: Promise.resolve(),
  dictating: new Map(),
  sendWhenTranscribed: new Set(),
};

const hasKeyboard = () => matchMedia('(pointer: fine)').matches;

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

function notice(text) {
  const n = $('#status .notice');
  n.textContent = text;
  setTimeout(() => {
    if (n.textContent === text) n.textContent = '';
  }, 5000);
}

async function send(rawJson) {
  const r = await fetch('/send', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: rawJson,
  });
  const reply = parseDaemonJson(await r.text());
  if (reply.err && reply.err.code === 'unpaired') showPairing('This device is no longer paired.');
  return reply;
}

// ---- image lightbox ----
function openImageView(src, alt) {
  const view = $('#image-view');
  const img = view.querySelector('img');
  img.src = src;
  img.alt = alt;
  view.hidden = false;
  history.pushState({ imageView: true }, '');
}

function closeImageView(fromHistory) {
  const view = $('#image-view');
  if (view.hidden) return;
  view.hidden = true;
  view.querySelector('img').removeAttribute('src');
  if (!fromHistory && history.state && history.state.imageView) history.back();
}

// ---- transcript & live shell controllers ----
const transcript = createTranscriptController({
  transcriptEl: $('#transcript'),
  queueEl: $('#queue'),
  historyMoreEl: $('#history-more'),
  jumpEl: $('#jump'),
  statusStateEl: $('#status .state'),
  getState: () => state,
  onOpenImage: openImageView,
  onPlanProposal: ready => {
    state.planProposalReady = ready;
    updatePlanOffer();
  },
  onSend: send,
  onNotice: notice,
  nextRequestId: () => ++state.nextInputRequestId,
});

const shell = createShellController({
  mainEl: $('#main'),
  termEl: $('#term'),
  inputEl: $('#input'),
  attachBtnEl: $('#attach-btn'),
  promptEl: $('#composer .prompt'),
  ctrlKeyBtnEl: $('#keybar [data-key="ctrl"]'),
  getSession: () => state,
  hasKeyboard,
  onGrowInput: growInput,
  onNotice: notice,
  onStateSync: () => setState(state.cur ? state.cur.state : 'idle'),
  onUnpaired: msg => showPairing(msg || 'This device is no longer paired.'),
});

new MutationObserver(() => transcript.syncWelcome()).observe($('#transcript'), { childList: true });
new ResizeObserver(() => shell.handleResize()).observe($('#term'));

// ---- status bar & indicators ----
function updateHistoryButton() {
  const button = $('#history-more');
  button.classList.toggle('show', state.historyHasOlder && state.oldestSeq > 1);
  button.disabled = state.historyLoading;
  button.textContent = state.historyLoading ? 'loading…' : 'load older';
}

function disarmInterrupt() {
  if (state.interruptArmTimer) clearTimeout(state.interruptArmTimer);
  state.interruptArmTimer = null;
  const button = $('#interrupt');
  button.classList.remove('armed');
  button.textContent = '⏹';
  button.title = 'interrupt running turn';
  button.setAttribute('aria-label', 'interrupt running turn');
}

function setModelLabel(model) {
  const label = $('#status .model');
  label.textContent = shortModel(model);
  label.title = (model || '') + ' · switch model';
}

function disarmCompact() {
  if (!state.compactArmed) return;
  clearTimeout(state.compactArmed);
  state.compactArmed = 0;
  $('#status .ctx').textContent = state.compactShown;
}

function setContext(meta) {
  disarmCompact();
  const ctx = $('#status .ctx');
  const used = meta ? Number(meta.context_used) : 0;
  const limit = meta ? Number(meta.context_limit) : 0;
  if (!limit || !used) {
    ctx.textContent = '';
    ctx.className = 'ctx agent';
    return;
  }
  const pct = Math.min(100, Math.round((used / limit) * 100));
  ctx.textContent = ' · ' + pct + '%';
  ctx.title = used.toLocaleString() + ' of ' + limit.toLocaleString() + ' tokens · tap to compact';
  ctx.className = 'ctx agent' + (pct >= 90 ? ' hot' : pct >= 70 ? ' warn' : '');
}

async function compactSession() {
  const cls = $('#status .state').className;
  if (cls.includes('running') || cls.includes('awaiting_approval')) {
    notice('compact once this turn is done');
    return;
  }
  const r = await send(encodeClientMsg('session_compact', { sid: state.sid }));
  notice(r.err ? r.err.msg || 'could not compact' : 'compacting…');
}

function setCredits(on) {
  $('#status .credits').textContent = on ? ' · api credits' : '';
  $('#status .credits').title = on ? 'this Claude session is using paid API credits' : '';
}

function setCwd(cwd) {
  const shown = displayCwd(cwd, state.homeDir);
  $('#status .cwd').textContent = shown ? '\u200e' + shown + '\u200e' : '';
  $('#status .cwd').title = cwd || '';
  $('#status .cwd-sep').hidden = !shown;
}

function setState(nextState) {
  const st = $('#status .state');
  const effective = shell.isActive() ? 'shell' : nextState;
  if (state.spinTimer) {
    clearInterval(state.spinTimer);
    state.spinTimer = null;
  }
  if (effective === 'running') {
    st.textContent = SPIN_FRAMES[state.spinIndex] + ' running';
    state.spinTimer = setInterval(() => {
      state.spinIndex = (state.spinIndex + 1) % SPIN_FRAMES.length;
      st.textContent = SPIN_FRAMES[state.spinIndex] + ' running';
    }, 100);
  } else {
    st.textContent = effective;
  }
  st.className = 'state ' + effective;
  transcript.syncWelcome();
  $('#interrupt').classList.toggle('show', effective === 'running' || effective === 'awaiting_approval');
  if (effective !== 'running' && effective !== 'awaiting_approval') disarmInterrupt();
  if (effective !== 'awaiting_approval') {
    $('#approval').classList.remove('show');
    hideQuestion();
  }
  updatePlanOffer();
}

// ---- daemon message dispatcher ----
function handle(m) {
  if (m.daemon_handover) {
    state.handoverToken = m.daemon_handover.token;
    notice('restarting Marlin…');
    setTimeout(connectEvents, 500);
    return;
  }
  if (m.daemon_notice) {
    notice(m.daemon_notice.text);
    return;
  }
  if (m.blk) {
    if (String(m.blk.sid) !== String(state.sid)) return;
    const b = m.blk.b;
    if (state.historyLoading && b.seq < state.oldestSeq) {
      state.historyBlocks.push(b);
      return;
    }
    if (b.seq <= state.lastSeq) return;
    state.lastSeq = b.seq;
    if (!state.oldestSeq || b.seq < state.oldestSeq) state.oldestSeq = b.seq;
    transcript.addBlock(b);
  } else if (m.replay_done) {
    if (String(m.replay_done.sid) !== String(state.sid)) return;
    if (state.historyLoading) {
      transcript.prependHistory(state.historyBlocks);
      if (m.replay_done.oldest_seq) state.oldestSeq = m.replay_done.oldest_seq;
      state.historyHasOlder = !!m.replay_done.has_older;
      state.historyBlocks = [];
      state.historyLoading = false;
      updateHistoryButton();
    } else {
      if (m.replay_done.oldest_seq) state.oldestSeq = m.replay_done.oldest_seq;
      state.historyHasOlder = !!m.replay_done.has_older;
      updateHistoryButton();
      state.replayed = true;
      transcript.syncWelcome();
      if (state.pendingReading) {
        transcript.applyReading(state.pendingReading);
        state.pendingReading = null;
      }
    }
  } else if (m.delta) {
    if (String(m.delta.sid) !== String(state.sid)) return;
    transcript.appendDelta(m.delta.text, !!m.delta.replace);
  } else if (m.reasoning_delta) {
    if (String(m.reasoning_delta.sid) !== String(state.sid)) return;
    transcript.appendReasoningDelta(m.reasoning_delta.text, !!m.reasoning_delta.replace);
  } else if (m.queued) {
    if (String(m.queued.sid) !== String(state.sid)) return;
    transcript.showQueue(m.queued.items);
  } else if (m.session_meta) {
    if (String(m.session_meta.sid) === String(state.sid)) setContext(m.session_meta);
  } else if (m.status) {
    const summary = state.sessionsCache.find(s => String(s.sid) === String(m.status.sid));
    const was = summary && summary.state;
    if (summary) summary.state = m.status.state;
    if (
      (was === 'running' || was === 'awaiting_approval') &&
      (m.status.state === 'idle' || m.status.state === 'done') &&
      String(m.status.sid) !== String(state.sid)
    ) {
      state.unreadDone.add(String(m.status.sid));
    }
    if (summary && typeof m.status.usage_credits === 'boolean') {
      summary.usage_credits = m.status.usage_credits;
    }
    renderSessions(state.sessionsCache);
    if (String(m.status.sid) === String(state.sid)) setState(m.status.state);
  } else if (m.approval_request) {
    if (String(m.approval_request.sid) !== String(state.sid)) return;
    state.approvalId = m.approval_request.approval_id;
    renderApproval(m.approval_request.tool, m.approval_request.args_json);
    $('#approval').classList.add('show');
  } else if (m.question_request) {
    if (String(m.question_request.sid) !== String(state.sid)) return;
    showQuestion(m.question_request);
  } else if (m.session_list_result) {
    renderSessions(m.session_list_result.sessions);
  } else if (m.session_upsert) {
    renderSessions(upsertSession(state.sessionsCache, m.session_upsert.session));
  } else if (m.session_remove) {
    drafts.remove(m.session_remove.sid);
    renderSessions(state.sessionsCache.filter(s => String(s.sid) !== String(m.session_remove.sid)));
  } else if (m.interrupt_result) {
    const r = m.interrupt_result;
    notice(
      r.active
        ? (r.already_requested ? 'still cancelling ' : 'cancelling ') +
            r.phase +
            (r.already_requested
              ? ' · ' + Math.floor(r.pending_ms / 1000) + 's'
              : ' · phase ' + Math.floor(r.phase_ms / 1000) + 's')
        : 'nothing to interrupt',
    );
  } else if (m.err) {
    notice(m.err.code + ': ' + m.err.msg);
  }
}

// ---- sessions sidebar ----
function tabTitle(s) {
  document.title = s && s.title ? s.title + ' · marlin' : 'marlin';
}

function drawer(show) {
  $('#side').classList.toggle('open', show);
  $('#backdrop').classList.toggle('show', show);
}

async function renameSession(s) {
  const name = window.prompt('rename session', s.title || '');
  if (name === null || !name.trim()) return;
  const r = await send(encodeClientMsg('session_rename', { sid: s.sid, title: name.trim() }));
  if (r.err) notice(r.err.code + ': ' + r.err.msg);
  else loadSessions();
}

function renderSessions(list) {
  state.sessionsCache = list;
  const box = $('#sessions');
  box.replaceChildren();
  for (const s of list) {
    const d = el('div', 'sess' + (s.parent_sid ? ' child' : '') + (String(s.sid) === String(state.sid) ? ' active' : ''));
    const title = el('div', 't');
    const mark = sessionMark(s, state.unreadDone);
    title.appendChild(el('span', 'mark ' + mark[1], mark[0]));
    title.appendChild(document.createTextNode(s.title || '(untitled)'));
    d.appendChild(title);
    d.appendChild(el('div', 'm', s.state + ' · ' + shortModel(s.model)));
    const where = displayCwd(sessionCwd(s), state.homeDir);
    if (where) d.appendChild(el('div', 'm cwd', '\u200e' + where + '\u200e'));
    const pen = el('button', 'rename', '✎');
    pen.title = 'rename';
    pen.onclick = ev => {
      ev.stopPropagation();
      renameSession(s);
    };
    d.appendChild(pen);
    d.onclick = () => openSession(s);
    box.appendChild(d);
    if (String(s.sid) === String(state.sid)) {
      state.cur = s;
      $('#topbar .title').textContent = s.title || '(untitled)';
      tabTitle(s);
      $('#sandbox-btn').classList.toggle('off', !s.sandboxed);
      setCredits(!!s.usage_credits);
      setCwd(sessionCwd(s));
      updatePlanOffer();
    }
  }
  shell.sync();
}

function keepReading() {
  if (state.sid != null && !shell.isActive()) {
    persistence.updateKept(state.sid, 'read', transcript.readingAnchor());
  }
}

function openSession(s) {
  drawer(false);
  keepReading();
  shell.close();
  shell.resetLost();
  disarmInterrupt();
  state.unreadDone.delete(String(s.sid));
  if (state.sid != null) drafts.stash(state.sid, $('#input').value, state.pendingAttachments);
  $('#topbar .title').textContent = s.title || '(untitled)';
  tabTitle(s);
  state.sid = s.sid;
  state.cur = s;
  state.replayed = false;
  persistence.rememberSession(s.sid);
  state.pendingReading = (persistence.keptState()[String(s.sid)] || {}).read || null;
  state.lastSeq = 0;
  state.oldestSeq = 0;
  state.historyHasOlder = false;
  state.historyLoading = false;
  state.historyBlocks = [];
  state.approvalId = null;
  transcript.reset();
  updateHistoryButton();
  $('#approval').classList.remove('show');
  hideQuestion();
  state.planProposalReady = false;
  setModelLabel(s.model);
  setContext(null);
  setState(s.state);
  const restored = drafts.restore(s.sid);
  $('#input').value = restored.text;
  state.pendingAttachments = restored.attachments;
  renderAttachments();
  connectEvents();
  loadSessions();
}

async function loadSessions() {
  const r = await send(encodeClientMsg('session_list', { include_archived: false }));
  if (r.err) throw Error(r.err.msg);
  if (!state.sid) connectionState('Connected');
  const list = (r.session_list_result || {}).sessions || [];
  renderSessions(list);
  if (!state.sid) {
    const linked = new URL(location.href).searchParams.get('sid');
    const pick = id => (id ? list.find(s => String(s.sid) === id) : null);
    const first = pick(linked) || pick(persistence.rememberedSession()) || list.find(s => !s.parent_sid) || list[0];
    if (first) openSession(first);
  }
}

// ---- composer, slash commands, attachments, dictation ----
function pendingDictation(id) {
  return (state.dictating.get(String(id)) || 0) > 0;
}

function growInput() {
  const input = $('#input');
  input.style.height = 'auto';
  input.style.height = input.scrollHeight + 'px';
  $('#send-btn').disabled =
    !input.value.trim() && !state.pendingAttachments.length && !(state.sid != null && pendingDictation(state.sid));
}

function hideSlashMenu() {
  $('#slashmenu').classList.remove('show');
}

function renderSlashMenu() {
  const menu = $('#slashmenu');
  const matches = slashMatches($('#input').value);
  if (!matches.length) {
    hideSlashMenu();
    return;
  }
  state.slashSel = Math.min(state.slashSel, matches.length - 1);
  menu.replaceChildren();
  matches.forEach((c, i) => {
    const row = el('div', i === state.slashSel ? 'sel' : null);
    row.appendChild(el('span', 'cmd', c.name + c.usage));
    row.appendChild(el('span', 'desc', c.desc));
    row.onclick = () => acceptSlash(c);
    menu.appendChild(row);
  });
  menu.classList.add('show');
  const anchor = $('#input').getBoundingClientRect();
  menu.style.left = Math.max(12, Math.min(anchor.left, innerWidth - menu.offsetWidth - 12)) + 'px';
  menu.style.bottom = innerHeight - anchor.top + 6 + 'px';
}

function acceptSlash(c) {
  hideSlashMenu();
  if (c.usage.startsWith(' <')) {
    $('#input').value = c.name + ' ';
    $('#input').focus();
    return;
  }
  $('#input').value = '';
  slashCommand(c.name).catch(() => notice('command failed'));
}

async function submitComposer() {
  const input = $('#input');
  if (shell.isActive()) {
    shell.submit();
    return;
  }
  if (state.sid != null && pendingDictation(state.sid)) {
    state.sendWhenTranscribed.add(String(state.sid));
    if (state.recorder) stopDictation();
    notice('sends once the dictation is transcribed');
    if (!hasKeyboard()) input.blur();
    return;
  }
  const text = input.value.trim();
  if ((!text && !state.pendingAttachments.length) || !state.sid) return;
  input.value = '';
  growInput();
  persistence.keepDraftText(state.sid, '');
  if (/^!!(\s|$)/.test(text)) {
    shell.connect({ sid: state.sid, command: text.slice(2).trim() });
    return;
  }
  if (!hasKeyboard()) input.blur();
  if (text.startsWith('/')) {
    hideSlashMenu();
    slashCommand(text).catch(() => notice('command failed'));
    return;
  }
  if (state.pendingQuestion && text) {
    answerQuestion(text);
    return;
  }
  await submitInput(text);
}

async function submitInput(text) {
  const targetSid = state.sid;
  const busy = /\b(running|awaiting_approval)\b/.test($('#status .state').className);
  const pending = transcript.addOptimisticInput(targetSid, text, busy);
  const uploads = takeAttachments();
  if (uploads.length) {
    pending.node.appendChild(
      el('span', 'note', (text ? ' ' : '') + '[' + uploads.length + (uploads.length === 1 ? ' image]' : ' images]')),
    );
  }
  state.planProposalReady = false;
  updatePlanOffer();
  try {
    const r = await send(
      encodeClientMsg('input', {
        sid: targetSid,
        text,
        request_id: pending.requestId,
        attachments: uploads,
      }),
    );
    if (r.err) transcript.rejectOptimisticInput(pending, r.err.msg || 'message was not accepted', false);
    else transcript.markOptimisticAccepted(pending);
  } catch {
    transcript.rejectOptimisticInput(pending, 'delivery unconfirmed; waiting for session replay', true);
  }
}

function renderAttachments() {
  const box = $('#attachments');
  box.replaceChildren();
  state.pendingAttachments.forEach((a, i) => {
    const item = el('div', 'att');
    const img = el('img');
    img.src = a.thumb;
    img.alt = a.name;
    const remove = el('button', null, '×');
    remove.title = 'remove';
    remove.setAttribute('aria-label', 'remove ' + a.name);
    remove.onclick = () => {
      URL.revokeObjectURL(a.thumb);
      state.pendingAttachments.splice(i, 1);
      renderAttachments();
    };
    item.append(img, remove);
    box.appendChild(item);
  });
  growInput();
}

function takeAttachments() {
  const uploads = state.pendingAttachments.map(({ name, mime, data_base64 }) => ({ name, mime, data_base64 }));
  state.pendingAttachments.forEach(a => URL.revokeObjectURL(a.thumb));
  state.pendingAttachments = [];
  renderAttachments();
  return uploads;
}

async function encodeImage(file) {
  const thumb = URL.createObjectURL(file);
  try {
    const img = new Image();
    img.src = thumb;
    await img.decode();
    const scale = Math.min(1, MAX_IMAGE_EDGE / Math.max(img.naturalWidth, img.naturalHeight));
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(img.naturalWidth * scale));
    canvas.height = Math.max(1, Math.round(img.naturalHeight * scale));
    canvas.getContext('2d').drawImage(img, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise(resolve => canvas.toBlob(resolve, 'image/jpeg', 0.88));
    const dataUrl = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result);
      reader.onerror = () => reject(reader.error);
      reader.readAsDataURL(blob);
    });
    const name = (file.name || 'image').replace(/\.[^.]*$/, '') + '.jpg';
    return { name, mime: 'image/jpeg', data_base64: String(dataUrl).split(',')[1], thumb };
  } catch {
    URL.revokeObjectURL(thumb);
    throw Error('could not read ' + (file.name || 'that image'));
  }
}

function insertAtCursor(text) {
  const input = $('#input');
  const value = input.value;
  const start = input.selectionStart ?? value.length;
  const end = input.selectionEnd ?? value.length;
  const before = value.slice(0, start);
  const after = value.slice(end);
  const lead = before && !/\s$/.test(before) ? ' ' : '';
  input.value = before + lead + text + after;
  const at = (before + lead + text).length;
  input.setSelectionRange(at, at);
  growInput();
  persistence.keepDraftText(state.sid, input.value);
}

function addDraftText(id, text) {
  if (String(id) === String(state.sid)) {
    insertAtCursor(text);
    return;
  }
  drafts.appendText(id, text);
}

function addDraftAttachment(id, attachment) {
  if (String(id) === String(state.sid)) {
    state.pendingAttachments.push(attachment);
    renderAttachments();
    return;
  }
  drafts.addAttachment(id, attachment);
}

function draftAttachmentCount(id) {
  return String(id) === String(state.sid) ? state.pendingAttachments.length : drafts.attachmentCount(id);
}

function countDictation(id, delta) {
  const key = String(id);
  const n = (state.dictating.get(key) || 0) + delta;
  if (n > 0) state.dictating.set(key, n);
  else state.dictating.delete(key);
  const busy = pendingDictation(state.sid);
  $('#mic-btn').classList.toggle('busy', busy && !state.recorder);
  $('#input').placeholder = shell.isActive() ? 'command…' : busy && !state.recorder ? 'transcribing…' : 'message marlin…';
  growInput();
  if (n <= 0 && state.sendWhenTranscribed.delete(key)) {
    if (key === String(state.sid) && !shell.isActive()) submitComposer();
    else notice('dictation finished in another session: its draft is waiting there');
  }
}

const canRecord = () => !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia && window.MediaRecorder);

async function startDictation() {
  const targetSid = state.sid;
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch {
    notice('microphone access was denied');
    return;
  }
  countDictation(targetSid, 1);
  const mime = ['audio/mp4', 'audio/webm;codecs=opus', 'audio/webm'].find(t => MediaRecorder.isTypeSupported(t));
  const chunks = [];
  state.recorder = new MediaRecorder(stream, mime ? { mimeType: mime } : undefined);
  state.recorder.ondataavailable = e => {
    if (e.data.size) chunks.push(e.data);
  };
  state.recorder.onstop = () => {
    stream.getTracks().forEach(t => t.stop());
    const type = state.recorder.mimeType;
    state.recorder = null;
    finishDictation(targetSid, new Blob(chunks, { type }));
  };
  state.recorder.start();
  $('#mic-btn').classList.add('rec');
  state.recordTimer = setTimeout(stopDictation, 5 * 60 * 1000);
}

function stopDictation() {
  clearTimeout(state.recordTimer);
  $('#mic-btn').classList.remove('rec');
  if (state.recorder && state.recorder.state !== 'inactive') state.recorder.stop();
}

function finishDictation(targetSid, blob) {
  if (!blob.size) {
    countDictation(targetSid, -1);
    return Promise.resolve();
  }
  countDictation(targetSid, 0);
  state.transcribing = state.transcribing.then(async () => {
    try {
      const r = await fetch('/transcribe', {
        method: 'POST',
        headers: { 'Content-Type': blob.type || 'application/octet-stream' },
        body: blob,
      });
      const reply = await r.json().catch(() => ({}));
      if (!r.ok) throw Error((reply.err && reply.err.msg) || 'transcription failed');
      if (reply.text) addDraftText(targetSid, reply.text);
      else notice('no speech heard');
    } catch (err) {
      if (state.sendWhenTranscribed.delete(String(targetSid))) notice(err.message + ': not sent');
      else notice(err.message);
    } finally {
      countDictation(targetSid, -1);
    }
  });
  return state.transcribing;
}

// ---- approvals, questions, Plan-mode offer ----
function renderApproval(tool, argsJson) {
  const q = $('#approval .q');
  q.replaceChildren('⚠ approve ' + toolDisplayName(tool));
  const arg = toolDisplayArg(tool, argsJson, state.cur ? state.cur.cwd : '');
  if (arg) {
    q.appendChild(document.createTextNode(' '));
    const prev = el('span', 'prev' + (lower(tool) === 'bash' ? ' sh' : ''));
    if (lower(tool) === 'bash') prev.innerHTML = shellHtml(shellDisplayCommand(arg.value));
    else prev.textContent = arg.value;
    q.appendChild(prev);
  }
  q.appendChild(document.createTextNode(' ?'));
  q.title = q.textContent;
}

function approve(granted) {
  if (!state.approvalId) return;
  send(
    encodeClientMsg('approve', {
      sid: state.sid,
      approval_id: state.approvalId,
      decision: granted ? 'granted' : 'denied',
    }),
  );
}

function foldQuestion(folded) {
  $('#question').classList.toggle('folded', folded);
  $('#question .q').setAttribute('aria-expanded', String(!folded));
  state.foldedQuestionId = folded && state.pendingQuestion ? state.pendingQuestion.question_id : null;
}

function showQuestion(qr) {
  state.pendingQuestion = qr;
  $('#question .q').textContent = '? ' + qr.question;
  const opts = $('#question .opts');
  opts.replaceChildren();
  (qr.options || []).slice(0, 9).forEach((option, i) => {
    const b = el('button', 'act');
    b.appendChild(el('span', 'n', String(i + 1)));
    b.appendChild(document.createTextNode(option));
    b.onclick = () => answerQuestion(option);
    opts.appendChild(b);
  });
  $('#question .hint').textContent = (qr.options || []).length
    ? hasKeyboard()
      ? '1-9 picks · or type your own answer and press Enter'
      : 'tap an option, or type your own answer'
    : 'type your answer and press Enter';
  foldQuestion(qr.question_id === state.foldedQuestionId);
  $('#question').classList.add('show');
  document.body.classList.add('asking');
  transcript.scrollBottom();
}

function hideQuestion() {
  state.pendingQuestion = null;
  $('#question').classList.remove('show');
  document.body.classList.remove('asking');
}

async function answerQuestion(answer) {
  const q = state.pendingQuestion;
  if (!q) return;
  hideQuestion();
  const r = await send(
    encodeClientMsg('question_answer', {
      sid: q.sid,
      question_id: q.question_id,
      answer,
    }),
  );
  if (r.err) notice('could not send the answer: ' + (r.err.msg || r.err.code));
}

function updatePlanOffer() {
  const plan = !!(state.cur && state.cur.plan_mode);
  $('#composer').classList.toggle('plan', plan);
  const show = plan && state.planProposalReady && $('#status .state').className.includes('idle');
  $('#plan-offer').classList.toggle('show', show);
}

async function acceptPlan() {
  if (!state.planProposalReady || !state.sid) return;
  state.planProposalReady = false;
  updatePlanOffer();
  const r = await send(encodeClientMsg('plan_accept', { sid: state.sid }));
  notice(r.err ? 'could not start implementation' : 'plan accepted · starting implementation…');
}

function revisePlan() {
  state.planProposalReady = false;
  updatePlanOffer();
  $('#input').focus();
  notice('revise the plan in the composer');
}

function dismissPlan() {
  state.planProposalReady = false;
  updatePlanOffer();
  notice('proposal dismissed · Plan mode remains on');
}

async function setPlanMode(enabled) {
  const r = await send(encodeClientMsg('session_set_plan_mode', { sid: state.sid, enabled }));
  if (r.err) {
    notice('could not change Plan mode');
    return false;
  }
  if (state.cur) state.cur.plan_mode = enabled;
  state.planProposalReady = false;
  updatePlanOffer();
  notice(enabled ? 'Plan mode on · read-only investigation · /plan off exits' : 'Plan mode off');
  return true;
}

// ---- model picker & slash command dispatch ----
function stopPickerSpinner() {
  if (state.pickerSpinTimer) {
    clearInterval(state.pickerSpinTimer);
    state.pickerSpinTimer = null;
  }
  const st = $('#picker-status');
  st.classList.remove('show');
  st.textContent = '';
}

function startPickerSpinner(label) {
  stopPickerSpinner();
  const st = $('#picker-status');
  state.pickerSpinIndex = 0;
  st.textContent = SPIN_FRAMES[state.pickerSpinIndex] + ' ' + label;
  st.classList.add('show');
  state.pickerSpinTimer = setInterval(() => {
    state.pickerSpinIndex = (state.pickerSpinIndex + 1) % SPIN_FRAMES.length;
    st.textContent = SPIN_FRAMES[state.pickerSpinIndex] + ' ' + label;
  }, 100);
}

function positionPicker() {
  const picker = $('#picker');
  const anchor = $('#status .model').getBoundingClientRect();
  picker.style.left = Math.max(12, Math.min(anchor.left, innerWidth - picker.offsetWidth - 12)) + 'px';
  picker.style.bottom = innerHeight - anchor.top + 6 + 'px';
}

function closePicker() {
  state.pickerReqId++;
  stopPickerSpinner();
  $('#picker').classList.remove('show');
}

function renderPicker(filter) {
  const list = $('#picker-list');
  list.replaceChildren();
  const f = filter.toLowerCase();
  for (const m of state.pickerModels) {
    if (f && !m.toLowerCase().includes(f)) continue;
    const row = el('div', null, m);
    if (state.cur && m === state.cur.model) row.classList.add('sel');
    row.onclick = () => {
      closePicker();
      setModel(m);
    };
    list.appendChild(row);
    if (list.children.length >= 400) break;
  }
}

async function openModelPicker() {
  if (!state.sid) return;
  const reqId = ++state.pickerReqId;
  const refreshing = state.pickerModels.length > 0;
  $('#picker-filter').value = '';
  renderPicker('');
  startPickerSpinner(refreshing ? 'refreshing models…' : 'loading models…');
  const picker = $('#picker');
  picker.classList.add('show');
  positionPicker();
  $('#picker-filter').focus();
  try {
    const r = await send(encodeClientMsg('model_list', {}));
    if (reqId !== state.pickerReqId) return;
    stopPickerSpinner();
    if (r.err) {
      notice(r.err.msg || 'could not load models');
      return;
    }
    state.pickerModels = (r.model_list_result || {}).models || [];
    if (!state.pickerModels.length && state.cur && state.cur.model) state.pickerModels = [state.cur.model];
    renderPicker($('#picker-filter').value);
    positionPicker();
  } catch {
    if (reqId !== state.pickerReqId) return;
    stopPickerSpinner();
    if (!state.pickerModels.length && state.cur && state.cur.model) {
      state.pickerModels = [state.cur.model];
      renderPicker($('#picker-filter').value);
      positionPicker();
    }
    notice('could not load models');
  }
}

async function setModel(model) {
  const r = await send(encodeClientMsg('session_set_model', { sid: state.sid, model }));
  if (r.err) {
    notice(r.err.msg);
    return;
  }
  setModelLabel(model);
  loadSessions();
}

async function createNewSession() {
  const cwd = state.cur ? state.cur.cwd : '/tmp';
  const model = state.cur ? state.cur.model : '';
  const r = await send(encodeClientMsg('session_create', { cwd, model }));
  if (r.err) {
    notice(r.err.msg || 'could not start a session');
    return;
  }
  if (!r.session_created) return;
  await loadSessions();
  const created = state.sessionsCache.find(s => String(s.sid) === String(r.session_created.sid));
  if (created) openSession(created);
}

async function slashCommand(raw) {
  const { cmd, arg } = parseSlashCommand(raw);
  let r = null;
  if (cmd === '/model') {
    if (!arg) return openModelPicker();
    r = await send(encodeClientMsg('session_set_model', { sid: state.sid, model: arg }));
    if (!r.err) setModelLabel(arg);
  } else if (cmd === '/autocompact') {
    r = await send(encodeClientMsg('session_autocompact', { sid: state.sid, value: arg || null }));
    const res = r.session_autocompact_result;
    if (res) {
      const shown = formatAutocompact(res.tokens);
      const src = res.uses_default ? 'default' : 'this session';
      notice(
        'autocompact: ' +
          shown +
          ' (' +
          src +
          ')' +
          (res.tokens === 0 ? ' — Claude Code compacts when its window is nearly full' : ''),
      );
    }
  } else if (cmd === '/runtime') {
    r = await send(encodeClientMsg('session_runtime', { sid: state.sid, value: arg || null }));
    const res = r.session_runtime_result;
    if (res) {
      const shown = formatRuntime(res.max_runtime_ms);
      notice(
        'guest runtime: ' +
          shown +
          ' (' +
          (res.uses_default ? 'default' : 'session override') +
          ') — measured from invocation start, excluding user waits',
      );
    }
  } else if (cmd === '/sandbox') {
    const enabled = arg === 'on' ? true : arg === 'off' ? false : !(state.cur && state.cur.sandboxed);
    r = await send(encodeClientMsg('session_set_sandbox', { sid: state.sid, enabled }));
  } else if (cmd === '/permissions') {
    const full = arg === 'full' ? true : arg === 'default' ? false : !(state.cur && state.cur.full_access);
    r = await send(
      encodeClientMsg('session_set_approvals', { sid: state.sid, approvals: full ? 'auto' : 'default' }),
    );
    if (!r.err) notice(full ? 'FULL ACCESS — nothing asks for approval' : 'default approvals restored');
  } else if (cmd === '/plan') {
    const cls = $('#status .state').className;
    if (arg === 'clear') {
      if (cls.includes('running') || cls.includes('awaiting_approval')) {
        notice('cannot clear a plan mid-turn');
        return;
      }
      r = await send(encodeClientMsg('plan_clear', { sid: state.sid }));
      if (!r.err) notice('plan cleared');
    } else if (arg === 'off') await setPlanMode(false);
    else if (!arg) await setPlanMode(true);
    else if (await setPlanMode(true)) await submitInput(arg);
  } else if (cmd === '/compact') {
    await compactSession();
    return;
  } else if (cmd === '/rename') {
    if (!arg) {
      notice('usage: /rename <title>');
      return;
    }
    r = await send(encodeClientMsg('session_rename', { sid: state.sid, title: arg }));
  } else if (cmd === '/archive') {
    r = await send(encodeClientMsg('session_archive', { sid: state.sid, archived: true }));
    if (!r.err) {
      state.sid = null;
      await loadSessions();
      return;
    }
  } else if (cmd === '/new') {
    return createNewSession();
  } else if (cmd === '/interrupt') {
    r = await send(encodeClientMsg('interrupt', { sid: state.sid, report: true }));
  } else if (cmd === '/reboot') {
    const build = arg === '--build';
    r = await send(encodeClientMsg('reboot', { handover: true, build }));
    if (!r.err) {
      notice(build ? 'building Marlin…' : 'restarting Marlin…');
      return;
    }
  } else {
    notice(cmd + ' works in the terminal, not here');
    return;
  }
  if (r && r.err) notice(r.err.msg);
  else await loadSessions();
}

// ---- connection, phone presence, pairing, and Web Push ----
function connectionState(text) {
  $('#connection-state').textContent = text;
  $('#connection-badge').textContent = text === 'Connected' ? '' : text;
}

function phonePresence(active = document.visibilityState === 'visible') {
  if (!state.sid) return;
  fetch('/send', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    keepalive: true,
    body: encodeClientMsg('presence', {
      kind: 'phone',
      page_id: state.pageId,
      sid: state.sid,
      active: !!(active && state.connectionReady),
    }),
  }).catch(() => {});
}

function connectEvents() {
  if (state.es) state.es.close();
  state.connectionReady = false;
  connectionState(navigator.onLine ? 'Connecting…' : 'Offline');
  if (!state.sid) return;
  const qs = '/events?sid=' + state.sid + (state.handoverToken ? '&handover=' + state.handoverToken : '');
  const es = new EventSource(qs);
  state.es = es;
  es.onopen = () => {
    state.connectionReady = true;
    connectionState('Connected');
    phonePresence();
    shell.reattach();
    if (state.handoverToken) {
      state.handoverToken = '';
      notice('Marlin restarted');
      loadSessions().catch(() => {});
    }
  };
  es.onmessage = e => handle(parseDaemonJson(e.data));
  es.onerror = () => {
    state.connectionReady = false;
    connectionState(navigator.onLine ? 'Reconnecting…' : 'Offline');
    phonePresence(false);
  };
}

function showPairing(message = '') {
  $('#pair').hidden = false;
  $('#pair-error').textContent = message;
  $('#pair-code').focus();
}

async function submitPairing() {
  const code = $('#pair-code').value.replace(/\D/g, '');
  if (code.length !== 6) return;
  const button = $('#pair-go');
  button.disabled = true;
  try {
    const response = await fetch('/pair', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code }),
    });
    if (!response.ok) {
      const reply = await response.json().catch(() => ({}));
      throw Error((reply.err && reply.err.msg) || 'Pairing failed.');
    }
    location.reload();
  } catch (error) {
    $('#pair-code').value = '';
    $('#pair-error').textContent = error.message;
  } finally {
    button.disabled = false;
  }
}

async function pushRequest(action, body) {
  const response = await fetch(
    '/push/' + action,
    body === undefined ? {} : { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) },
  );
  if (!response.ok) throw new Error(await response.text());
  return response.json();
}

function pushLabel() {
  $('#push-toggle').textContent = state.pushSubscription ? 'Disable notifications' : 'Enable notifications';
}

async function setupPush(settings) {
  try {
    if (!settings.push_enabled) return;
    if (!isSecureContext || !('serviceWorker' in navigator) || !('PushManager' in window) || !('Notification' in window)) {
      $('#push-help').textContent = 'Notifications need the Home Screen app (iOS 16.4+).';
      return;
    }
    await navigator.serviceWorker.register('/sw.js');
    state.pushRegistration = await navigator.serviceWorker.ready;
    const info = await pushRequest('info');
    state.pushKey = Uint8Array.from(atob(info.publicKey.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0));
    state.pushSubscription = await state.pushRegistration.pushManager.getSubscription();
    if (state.pushSubscription) await pushRequest('subscribe', state.pushSubscription.toJSON());
    pushLabel();
    $('#push-toggle').hidden = false;
    $('#push-help').textContent = 'Quiet while you use a Marlin terminal or view this session here.';
  } catch (error) {
    $('#push-help').textContent = error.message;
  }
}

// ---- event wiring ----
function wireEvents() {
  $('#image-view').addEventListener('click', () => closeImageView(false));
  window.addEventListener('popstate', () => closeImageView(true));

  $('#status .ctx').addEventListener('click', () => {
    const ctx = $('#status .ctx');
    if (!ctx.textContent || state.sid == null) return;
    if (state.compactArmed) {
      disarmCompact();
      compactSession();
      return;
    }
    const cls = $('#status .state').className;
    if (cls.includes('running') || cls.includes('awaiting_approval')) {
      notice('compact once this turn is done');
      return;
    }
    state.compactShown = ctx.textContent;
    ctx.textContent = ' · ';
    ctx.appendChild(el('span', 'ask', 'compact?'));
    state.compactArmed = setTimeout(disarmCompact, 4000);
  });

  $('#input').addEventListener('beforeinput', e => shell.handleBeforeInput(e));
  $('#input').addEventListener('input', e => {
    shell.handleInput(e);
    if (!shell.isActive()) {
      persistence.keepDraftText(state.sid, e.target.value);
      state.slashSel = 0;
      renderSlashMenu();
    }
    growInput();
  });
  $('#input').addEventListener('blur', () => setTimeout(hideSlashMenu, 150));

  $('#input').addEventListener('keydown', async e => {
    const menuOpen = $('#slashmenu').classList.contains('show');
    const empty = !e.target.value && !state.pendingAttachments.length;
    if (empty && hasKeyboard() && !e.metaKey && !e.ctrlKey && !e.altKey) {
      if (state.pendingQuestion && e.key >= '1' && e.key <= '9') {
        const option = (state.pendingQuestion.options || [])[Number(e.key) - 1];
        if (option !== undefined) {
          e.preventDefault();
          answerQuestion(option);
          return;
        }
      }
      if ($('#approval').classList.contains('show') && (e.key === 'y' || e.key === 'n')) {
        e.preventDefault();
        approve(e.key === 'y');
        return;
      }
      if ($('#plan-offer').classList.contains('show')) {
        if (e.key === 'Enter') { e.preventDefault(); acceptPlan(); return; }
        if (e.key === 'e') { e.preventDefault(); revisePlan(); return; }
        if (e.key === 'Escape') { e.preventDefault(); dismissPlan(); return; }
      }
    }
    if (e.key === 'Escape') {
      e.target.value = '';
      hideSlashMenu();
      return;
    }
    if (menuOpen) {
      const matches = slashMatches(e.target.value);
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        e.preventDefault();
        state.slashSel = (state.slashSel + (e.key === 'ArrowDown' ? 1 : matches.length - 1)) % matches.length;
        renderSlashMenu();
        return;
      }
      if (e.key === 'Tab') {
        e.preventDefault();
        if (matches[state.slashSel]) {
          $('#input').value = matches[state.slashSel].name + (matches[state.slashSel].usage ? ' ' : '');
        }
        renderSlashMenu();
        return;
      }
      if (e.key === 'Enter' && matches[state.slashSel]) {
        e.preventDefault();
        acceptSlash(matches[state.slashSel]);
        return;
      }
    }
    if (e.key !== 'Enter') return;
    if (e.shiftKey || !hasKeyboard()) return;
    e.preventDefault();
    await submitComposer();
  });

  document.addEventListener('keydown', e => {
    if (e.key === 'Escape' && !$('#image-view').hidden) {
      e.preventDefault();
      e.stopImmediatePropagation();
      closeImageView(false);
      return;
    }
    shell.handleKeydown(e);
  }, true);

  document.addEventListener('keydown', e => {
    if (e.key === 'Escape') closePicker();
    if (e.metaKey || e.ctrlKey || e.altKey || e.key.length !== 1) return;
    const t = e.target;
    if (t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement || (t && t.isContentEditable)) return;
    ($('#picker').classList.contains('show') ? $('#picker-filter') : $('#input')).focus();
  });

  document.addEventListener('pointerdown', e => {
    const button = e.target.closest('#keybar button');
    if (!button) return;
    e.preventDefault();
    shell.handleKeybar(button.dataset.key);
  });

  $('#send-btn').addEventListener('pointerdown', e => {
    e.preventDefault();
    submitComposer();
  });
  $('#jump').onclick = () => transcript.scrollBottom(true);

  $('#attach-btn').onclick = () => $('#file').click();
  $('#file').onchange = async e => {
    const files = [...e.target.files];
    const targetSid = state.sid;
    e.target.value = '';
    for (const file of files) {
      if (draftAttachmentCount(targetSid) >= MAX_ATTACHMENTS) {
        notice('at most ' + MAX_ATTACHMENTS + ' images per message');
        break;
      }
      try {
        addDraftAttachment(targetSid, await encodeImage(file));
      } catch (err) {
        notice(err.message);
      }
    }
    if (String(targetSid) === String(state.sid)) $('#input').focus();
  };

  $('#mic-btn').onclick = () => (state.recorder ? stopDictation() : startDictation());
  $('#mic-btn').hidden = !canRecord();

  $('#question .q').addEventListener('click', () => foldQuestion(!$('#question').classList.contains('folded')));
  $('#plan-implement').onclick = acceptPlan;
  $('#plan-revise').onclick = revisePlan;
  $('#plan-dismiss').onclick = dismissPlan;
  $('#approval .yes').onclick = () => approve(true);
  $('#approval .no').onclick = () => approve(false);

  $('#interrupt').onclick = async () => {
    if (!state.sid) return;
    const button = $('#interrupt');
    if (!button.classList.contains('armed')) {
      button.classList.add('armed');
      button.textContent = 'stop?';
      button.title = 'click again to interrupt';
      button.setAttribute('aria-label', 'click again to interrupt running turn');
      state.interruptArmTimer = setTimeout(disarmInterrupt, 2500);
      return;
    }
    disarmInterrupt();
    const r = await send(encodeClientMsg('interrupt', { sid: state.sid, report: true }));
    handle(r);
  };

  $('#history-more').onclick = () => {
    if (!state.sid || !state.historyHasOlder || state.historyLoading || state.oldestSeq <= 1) return;
    state.historyLoading = true;
    state.historyBlocks = [];
    updateHistoryButton();
    const history = new EventSource('/history?sid=' + state.sid + '&before=' + state.oldestSeq);
    history.onmessage = e => {
      const message = parseDaemonJson(e.data);
      handle(message);
      if (message.replay_done) history.close();
    };
    history.onerror = () => {
      history.close();
      state.historyLoading = false;
      state.historyBlocks = [];
      updateHistoryButton();
      notice('could not load older history');
    };
  };

  $('#sandbox-btn').onclick = async () => {
    if (!state.sid || !state.cur) return;
    const r = await send(encodeClientMsg('session_set_sandbox', { sid: state.sid, enabled: !state.cur.sandboxed }));
    if (r.err) notice(r.err.msg);
    else loadSessions();
  };

  $('#status .model').onclick = () => {
    if ($('#picker').classList.contains('show')) closePicker();
    else openModelPicker().catch(() => notice('could not load models'));
  };
  $('#picker-filter').addEventListener('input', e => renderPicker(e.target.value));
  $('#picker-filter').addEventListener('keydown', e => {
    if (e.key === 'Escape') closePicker();
    if (e.key === 'Enter') {
      const first = $('#picker-list').firstChild;
      if (first) {
        closePicker();
        setModel(first.textContent);
      }
    }
  });

  $('#topbar .title').onclick = () => { if (state.cur) renameSession(state.cur); };
  $('#menu-btn').onclick = () => drawer(!$('#side').classList.contains('open'));
  $('#backdrop').onclick = () => drawer(false);
  $('#new-btn').onclick = createNewSession;

  $('#pair-form').onsubmit = event => {
    event.preventDefault();
    submitPairing();
  };
  $('#pair-code').addEventListener('input', () => {
    if ($('#pair-code').value.replace(/\D/g, '').length === 6) submitPairing();
  });

  $('#push-toggle').onclick = async () => {
    const button = $('#push-toggle');
    button.disabled = true;
    try {
      if (state.pushSubscription) {
        await pushRequest('unsubscribe', { endpoint: state.pushSubscription.endpoint });
        await state.pushSubscription.unsubscribe();
        state.pushSubscription = null;
      } else {
        const permission = await Notification.requestPermission();
        if (permission !== 'granted') throw Error('Notifications are blocked. Allow them in iPhone Settings to try again.');
        state.pushSubscription = await state.pushRegistration.pushManager.subscribe({
          userVisibleOnly: true,
          applicationServerKey: state.pushKey,
        });
        try {
          await pushRequest('subscribe', state.pushSubscription.toJSON());
        } catch (error) {
          await state.pushSubscription.unsubscribe();
          state.pushSubscription = null;
          throw error;
        }
      }
      pushLabel();
      $('#push-help').textContent = state.pushSubscription
        ? 'Notifications enabled. Your laptop must stay awake to send updates.'
        : 'Notifications disabled.';
    } catch (error) {
      $('#push-help').textContent = error.message;
    } finally {
      button.disabled = false;
    }
  };

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState !== 'visible') {
      keepReading();
      phonePresence(false);
      return;
    }
    shell.resume();
    connectEvents();
    loadSessions().catch(() => connectionState('Reconnecting…'));
  });
  window.addEventListener('pagehide', () => {
    keepReading();
    phonePresence(false);
  });
  window.addEventListener('offline', () => {
    state.connectionReady = false;
    connectionState('Offline');
  });
  window.addEventListener('online', () => {
    shell.reattach();
    connectEvents();
    loadSessions().catch(() => {});
  });
  setInterval(() => phonePresence(), 10000);

  if (window.visualViewport) {
    const vv = window.visualViewport;
    let frame = 0;
    let fullHeight = 0;
    let fullWide = null;
    const fitViewport = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => {
        const t = $('#transcript');
        const atBottom = t.scrollHeight - t.clientHeight - t.scrollTop < 48;
        const wide = window.innerWidth > window.innerHeight;
        if (wide !== fullWide) {
          fullHeight = 0;
          fullWide = wide;
        }
        fullHeight = Math.max(fullHeight, vv.height);
        const typing = fullHeight - vv.height > 120;
        if (matchMedia('(max-width: 700px)').matches && vv.scale === 1) {
          document.body.style.height = vv.height + 'px';
          document.body.style.top = vv.offsetTop + 'px';
          if (typing) document.body.style.setProperty('--bottom-inset', '0px');
          else document.body.style.removeProperty('--bottom-inset');
        } else {
          document.body.style.height = '';
          document.body.style.top = '';
          document.body.style.removeProperty('--bottom-inset');
        }
        if (atBottom) t.scrollTop = t.scrollHeight;
        growInput();
      });
    };
    vv.addEventListener('resize', fitViewport);
    vv.addEventListener('scroll', fitViewport);
    window.addEventListener('resize', fitViewport);
    $('#input').addEventListener('focus', fitViewport);
    $('#input').addEventListener('blur', fitViewport);
    fitViewport();
  }
}

async function boot() {
  wireEvents();
  let settings;
  try {
    const response = await fetch('/connection');
    if (!response.ok) throw Error('connection settings unavailable');
    settings = await response.json();
    state.homeDir = settings.home || '';
    state.marlinVersion = settings.version || '';
  } catch {
    connectionState(navigator.onLine ? 'Reconnecting…' : 'Offline');
    return;
  }
  if (!settings.paired) {
    showPairing();
    return;
  }
  if (settings.host && location.host !== settings.host) {
    const url = 'https://' + settings.host + '/';
    $('#canonical-url').href = url;
    $('#canonical-url').textContent = url;
    $('#connection-help').textContent = 'Add to Home Screen from this address.';
  }
  loadSessions().catch(() => connectionState('Reconnecting…'));
  setupPush(settings);
}

boot();
