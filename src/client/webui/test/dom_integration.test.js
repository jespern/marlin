import test from 'node:test';
import assert from 'node:assert/strict';
import { createTranscriptController } from '../transcript.js';
import { createShellController } from '../shell_view.js';

// Minimal dependency-free DOM harness for testing transcript.js and shell_view.js.
class ClassList {
  constructor(el) {
    this.el = el;
    this.set = new Set();
  }
  _syncFrom(str) {
    this.set = new Set(String(str || '').split(/\s+/).filter(Boolean));
  }
  toString() {
    return [...this.set].join(' ');
  }
  add(...names) {
    for (const n of names) if (n) this.set.add(n);
  }
  remove(...names) {
    for (const n of names) this.set.delete(n);
  }
  contains(n) {
    return this.set.has(n);
  }
  toggle(n, force) {
    const next = force === undefined ? !this.set.has(n) : !!force;
    if (next) this.set.add(n);
    else this.set.delete(n);
    return next;
  }
}

class FakeNode {
  constructor(tag) {
    this.tagName = tag.toUpperCase();
    this.id = '';
    this.parentNode = null;
    this.childNodes = [];
    this.classList = new ClassList(this);
    this.dataset = {};
    this.attributes = {};
    this.style = {};
    this._text = '';
    this._innerHTML = '';
    this.scrollTop = 0;
    this.scrollHeight = 100;
    this.clientHeight = 100;
    this.clientWidth = 400;
    this.listeners = new Map();
    this.hidden = false;
    this.value = '';
  }
  get className() {
    return this.classList.toString();
  }
  set className(v) {
    this.classList._syncFrom(v);
  }
  get children() {
    return this.childNodes.filter(c => c.tagName !== '#TEXT');
  }
  get firstElementChild() {
    return this.children[0] || null;
  }
  get lastElementChild() {
    const ch = this.children;
    return ch[ch.length - 1] || null;
  }
  get previousElementSibling() {
    if (!this.parentNode) return null;
    const ch = this.parentNode.children;
    const i = ch.indexOf(this);
    return i > 0 ? ch[i - 1] : null;
  }
  get nextSibling() {
    if (!this.parentNode) return null;
    const ch = this.parentNode.childNodes;
    const i = ch.indexOf(this);
    return i >= 0 && i + 1 < ch.length ? ch[i + 1] : null;
  }
  get isConnected() {
    let cur = this;
    while (cur.parentNode) cur = cur.parentNode;
    return cur.id === 'root';
  }
  get textContent() {
    if (this.tagName === '#TEXT') return this._text;
    if (!this.childNodes.length) return this._text;
    return this.childNodes.map(c => c.textContent).join('');
  }
  set textContent(v) {
    this.childNodes = [];
    this._innerHTML = '';
    this._text = String(v ?? '');
  }
  get innerHTML() {
    return this._innerHTML;
  }
  set innerHTML(v) {
    this.childNodes = [];
    this._text = '';
    this._innerHTML = String(v ?? '');
  }
  setAttribute(k, v) {
    this.attributes[k] = String(v);
  }
  getAttribute(k) {
    return this.attributes[k] ?? null;
  }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  appendChild(child) {
    if (child.tagName === '#FRAGMENT') {
      for (const c of [...child.childNodes]) this.appendChild(c);
      return child;
    }
    if (child.parentNode) child.remove();
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }
  append(...items) {
    for (const item of items) {
      if (typeof item === 'string') {
        const t = new FakeNode('#TEXT');
        t._text = item;
        this.appendChild(t);
      } else if (item) {
        this.appendChild(item);
      }
    }
  }
  insertBefore(child, ref) {
    if (!ref) return this.appendChild(child);
    if (child.tagName === '#FRAGMENT') {
      for (const c of [...child.childNodes]) this.insertBefore(c, ref);
      return child;
    }
    if (child.parentNode) child.remove();
    const idx = this.childNodes.indexOf(ref);
    if (idx < 0) return this.appendChild(child);
    child.parentNode = this;
    this.childNodes.splice(idx, 0, child);
    return child;
  }
  replaceChildren(...items) {
    for (const c of this.childNodes) c.parentNode = null;
    this.childNodes = [];
    this._text = '';
    this.append(...items);
  }
  remove() {
    if (!this.parentNode) return;
    const i = this.parentNode.childNodes.indexOf(this);
    if (i >= 0) this.parentNode.childNodes.splice(i, 1);
    this.parentNode = null;
  }
  after(...nodes) {
    if (!this.parentNode) return;
    const next = this.nextSibling;
    for (const n of nodes) this.parentNode.insertBefore(n, next);
  }
  replaceWith(...nodes) {
    if (!this.parentNode) return;
    const parent = this.parentNode;
    for (const n of nodes) parent.insertBefore(n, this);
    this.remove();
  }
  matches(sel) {
    if (sel.startsWith('#')) return this.id === sel.slice(1);
    if (sel.startsWith('.')) return this.classList.contains(sel.slice(1));
    const attr = sel.match(/^([a-z]*)?\[data-([a-z-]+)="([^"]*)"\]$/i);
    if (attr) {
      const [, tag, key, val] = attr;
      if (tag && this.tagName !== tag.toUpperCase()) return false;
      const camel = key.replace(/-([a-z])/g, (_, c) => c.toUpperCase());
      return String(this.dataset[camel] ?? '') === val;
    }
    const hasAttr = sel.match(/^\[data-([a-z-]+)\]$/);
    if (hasAttr) {
      const camel = hasAttr[1].replace(/-([a-z])/g, (_, c) => c.toUpperCase());
      return this.dataset[camel] !== undefined;
    }
    return this.tagName === sel.toUpperCase();
  }
  closest(sel) {
    let cur = this;
    while (cur) {
      if (cur.matches(sel)) return cur;
      cur = cur.parentNode;
    }
    return null;
  }
  querySelectorAll(sel) {
    const parts = sel.trim().split(/\s+/);
    const out = [];
    const walk = node => {
      for (const c of node.children) {
        if (matchesDescendant(c, parts)) out.push(c);
        walk(c);
      }
    };
    walk(this);
    return out;
  }
  querySelector(sel) {
    return this.querySelectorAll(sel)[0] || null;
  }
  getBoundingClientRect() {
    return { top: 0, bottom: 20, width: 160, height: 20 };
  }
  focus() {}
  blur() {}
}

function matchesDescendant(node, parts) {
  if (!node.matches(parts[parts.length - 1])) return false;
  let cur = node.parentNode;
  for (let i = parts.length - 2; i >= 0; i--) {
    while (cur && !cur.matches(parts[i])) cur = cur.parentNode;
    if (!cur) return false;
    cur = cur.parentNode;
  }
  return true;
}

function createFakeDoc() {
  const root = new FakeNode('body');
  root.id = 'root';
  return {
    visibilityState: 'visible',
    activeElement: null,
    createElement: tag => new FakeNode(tag),
    createTextNode: text => {
      const t = new FakeNode('#TEXT');
      t._text = String(text);
      return t;
    },
    createDocumentFragment: () => new FakeNode('#FRAGMENT'),
    root,
  };
}

test('transcript controller: optimistic input settles, tool calls fold & fail, images dedupe, welcome hides', () => {
  const doc = createFakeDoc();
  const transcriptEl = doc.createElement('div');
  transcriptEl.id = 'transcript';
  const historyMoreEl = doc.createElement('button');
  historyMoreEl.id = 'history-more';
  const queueEl = doc.createElement('div');
  queueEl.id = 'queue';
  const jumpEl = doc.createElement('button');
  const statusStateEl = doc.createElement('span');
  statusStateEl.className = 'state idle';
  transcriptEl.append(historyMoreEl, queueEl);
  doc.root.appendChild(transcriptEl);

  const sent = [];
  const notices = [];
  const planEvents = [];
  let reqSeq = 1;

  const state = {
    sid: '1000000000001',
    cur: { sid: '1000000000001', cwd: '/Users/jespern/Work/marlin', model: 'claudecode/claude-opus-4-6', plan_mode: true },
    sessionsCache: [{ sid: '1000000000002', handle: 'abcd1234', title: 'reviewer' }],
    replayed: true,
    marlinVersion: '0.2.3',
    homeDir: '/Users/jespern',
  };

  const tc = createTranscriptController({
    doc,
    transcriptEl,
    queueEl,
    historyMoreEl,
    jumpEl,
    statusStateEl,
    getState: () => state,
    onPlanProposal: ready => planEvents.push(ready),
    onSend: async raw => { sent.push(raw); return { ok: {} }; },
    onNotice: msg => notices.push(msg),
    nextRequestId: () => reqSeq++,
  });

  // Empty replayed session renders welcome card.
  tc.syncWelcome();
  assert.ok(transcriptEl.classList.contains('empty'));
  assert.ok(transcriptEl.querySelector('#welcome'));

  // Optimistic user input settles in place when the durable user_msg arrives.
  const pending = tc.addOptimisticInput(state.sid, 'run tests', false);
  assert.equal(pending.requestId, 1);
  assert.ok(pending.node.classList.contains('optimistic'));
  tc.markOptimisticAccepted(pending);
  assert.ok(pending.node.classList.contains('accepted'));

  tc.addBlock({ seq: 1, body: { user_msg: { text: 'run tests', attachments: [] } } });
  assert.equal(pending.node.className, 'block user');
  assert.equal(pending.node.dataset.requestId, undefined);
  tc.syncWelcome();
  assert.equal(transcriptEl.querySelector('#welcome'), null);

  // Streaming reasoning + text deltas clear cleanly when durable assistant_msg arrives.
  tc.appendReasoningDelta('thinking...');
  tc.appendDelta('```zig\nconst x = 1;');
  const streamingNodes = transcriptEl.querySelectorAll('.md');
  assert.equal(streamingNodes.length, 2);
  assert.match(streamingNodes[0].innerHTML, /<p>thinking\.\.\.<\/p>/);
  assert.match(streamingNodes[1].innerHTML, /<pre><code>const x = 1;<\/code><\/pre>/);
  tc.addBlock({ seq: 2, body: { assistant_msg: { text: 'Done!' } } });
  assert.equal(transcriptEl.querySelectorAll('.md').length, 1);
  assert.deepEqual(planEvents, [false, true]);

  // Consecutive tool calls fold into one `.tool-group` and track failure counts.
  tc.addBlock({ seq: 3, body: { tool_call: { call_id: 'c1', name: 'Read', args_json: '{"file_path":"/Users/jespern/Work/marlin/src/main.zig"}' } } });
  tc.addBlock({ seq: 4, body: { tool_call: { call_id: 'c2', name: 'Bash', args_json: '{"command":"zig build test"}' } } });
  const group = transcriptEl.querySelector('.tool-group');
  assert.ok(group);
  assert.equal(group.classList.contains('single'), false);
  assert.match(group.firstElementChild.textContent, /Running 2 commands/);

  tc.addBlock({ seq: 5, body: { tool_result: { call_id: 'c1', status: 'ok', inline_body: 'ok' } } });
  tc.addBlock({ seq: 6, body: { tool_result: { call_id: 'c2', status: 'error', inline_body: 'failed' } } });
  assert.match(group.firstElementChild.textContent, /Ran 2 commands · 1 failed/);

  // Tool image renders outside the fold and deduplicates identical hashes.
  const hash = 'a'.repeat(64);
  tc.addBlock({ seq: 7, body: { tool_result: { call_id: 'c1', status: 'ok', inline_body: '', attachments: [{ hash, mime: 'image/png', name: 'plot.png' }] } } });
  tc.addBlock({ seq: 8, body: { user_msg: { text: 'same image', attachments: [{ hash, mime: 'image/png', name: 'plot.png' }] } } });
  assert.equal(transcriptEl.querySelectorAll('img').length, 1);

  // ask_user question record marks the chosen option with ✓ on tool_result.
  tc.addBlock({ seq: 9, body: { tool_call: { call_id: 'q1', name: 'mcp__marlin__ask_user', args_json: '{"question":"Ship?","options":["Yes","No"]}' } } });
  tc.addBlock({ seq: 10, body: { tool_result: { call_id: 'q1', status: 'ok', inline_body: 'Yes' } } });
  const qRec = transcriptEl.querySelector('.question-record');
  assert.ok(qRec.classList.contains('done'));
  assert.equal(qRec.querySelector('.chosen').textContent, '✓ 1. Yes');

  // Queued steer card can be cancelled via unqueue button using unquoted u64 sid.
  tc.showQueue([{ id: '9000000000001', sent: false, input: { text: 'wait', attachments: [{ hash: 'h1', mime: 'image/png', name: 'shot.png' }] } }]);
  const queuedCardEl = queueEl.querySelector('.queued');
  assert.ok(queuedCardEl);
  assert.equal(queuedCardEl._text, '↪ wait');
  assert.equal(queuedCardEl.querySelector('.note')?.textContent, ' [1 image]');
  const cancelBtn = queueEl.querySelector('.unqueue');
  assert.ok(cancelBtn);
  cancelBtn.onclick();
  assert.equal(sent.length, 1);
  assert.match(sent[0], /"sid":1000000000001/);
  assert.match(sent[0], /"id":9000000000001/);
});

test('transcript controller: inter-session agentTurn folds messages and unfolds when user speaks', () => {
  const doc = createFakeDoc();
  const transcriptEl = doc.createElement('div');
  const historyMoreEl = doc.createElement('button');
  const queueEl = doc.createElement('div');
  transcriptEl.append(historyMoreEl, queueEl);
  doc.root.appendChild(transcriptEl);

  const state = {
    sid: '10',
    cur: { sid: '10', cwd: '/repo', model: 'codex/default' },
    sessionsCache: [{ sid: '20', handle: 'deadbeef1234', title: 'worker' }],
    replayed: true,
    marlinVersion: '',
    homeDir: '',
  };
  const tc = createTranscriptController({
    doc,
    transcriptEl,
    queueEl,
    historyMoreEl,
    getState: () => state,
    onSend: async () => ({ ok: {} }),
  });

  tc.addBlock({ seq: 1, turn_id: 7, body: { user_msg: { from: 'robin', text: 'check status' } } });
  tc.addBlock({ seq: 2, turn_id: 7, body: { tool_call: { call_id: 'm1', name: 'mcp__marlin__message_session', args_json: '{"handle":"deadbeef","text":"all green"}' } } });
  const folded = transcriptEl.querySelector('.agent-turn');
  assert.ok(folded);
  assert.match(folded.querySelector('summary').textContent, /robin/);
  assert.match(folded.querySelector('.replies').textContent, /worker/);

  // User speaking into the same turn unfolds it into top-level transcript blocks.
  tc.addBlock({ seq: 3, turn_id: 7, body: { steer: { text: 'actually stop' } } });
  assert.equal(transcriptEl.querySelector('.agent-turn'), null);
  assert.ok(transcriptEl.querySelector('.message-in'));
});

test('shell controller: claims grid size, draws alternate SGR frame, routes keys, and handles revocation', () => {
  const doc = createFakeDoc();
  const mainEl = doc.createElement('div');
  const termEl = doc.createElement('div');
  const inputEl = doc.createElement('textarea');
  const attachBtnEl = doc.createElement('button');
  const promptEl = doc.createElement('span');
  const ctrlKeyBtnEl = doc.createElement('button');
  doc.root.append(mainEl, termEl, inputEl);

  const sockets = [];
  class FakeWS {
    constructor(url) {
      this.url = url;
      this.readyState = 1;
      this.sent = [];
      this.closed = false;
      sockets.push(this);
    }
    send(data) {
      this.sent.push(JSON.parse(data));
    }
    close() {
      this.closed = true;
      this.readyState = 3;
    }
  }

  const notices = [];
  const unpaired = [];
  const state = { sid: '42', cur: { sid: '42', state: 'idle', shell_id: 0 } };
  const sc = createShellController({
    doc,
    win: { location: { protocol: 'https:', host: 'marlin.example.com' } },
    WebSocketCtor: FakeWS,
    mainEl,
    termEl,
    inputEl,
    attachBtnEl,
    promptEl,
    ctrlKeyBtnEl,
    getSession: () => state,
    onNotice: m => notices.push(m),
    onUnpaired: m => unpaired.push(m),
    measureGrid: () => ({ cols: 80, rows: 24 }),
  });

  sc.connect({ sid: '42', command: 'htop' });
  assert.equal(sc.isActive(), true);
  assert.ok(mainEl.classList.contains('shell'));
  assert.equal(promptEl.textContent, '$');
  assert.equal(sockets.length, 1);
  assert.match(sockets[0].url, /^wss:\/\/marlin\.example\.com\/shell\?sid=42&command=htop&cols=80&rows=24$/);

  // Server sends opened + frame at a wider size -> client claims its own 80x24 size.
  sockets[0].onmessage({ data: JSON.stringify({ opened: { shell_id: 7 } }) });
  sockets[0].onmessage({
    data: JSON.stringify({
      frame: {
        cols: 120,
        rows: 40,
        alternate: true,
        app_cursor: true,
        history: 0,
        lines: ['\x1b[32mCPU\x1b[0m'],
        cursor: { x: 3, y: 0, visible: true },
      },
    }),
  });
  assert.deepEqual(sockets[0].sent[0], { resize: { cols: 80, rows: 24 } });
  assert.match(termEl.innerHTML, /<span style="color:#73d091">CPU<\/span><span class="cur"> <\/span>/);
  assert.equal(sc.liveKeys(), true);

  // Keybar arrow in app_cursor mode sends ESC O A; Ctrl + C sends \x03.
  sc.handleKeybar('up');
  assert.deepEqual(sockets[0].sent[1], { input: '\x1bOA' });
  sc.handleKeybar('ctrl');
  assert.ok(ctrlKeyBtnEl.classList.contains('on'));
  sc.handleBeforeInput({ data: 'l', preventDefault() {} });
  assert.equal(ctrlKeyBtnEl.classList.contains('on'), false);
  assert.deepEqual(sockets[0].sent[2], { input: '\x0c' });

  // Server revoking device closes shell and triggers pairing callback.
  sockets[0].onmessage({ data: JSON.stringify({ err: { code: 'unpaired', msg: 'this device was unpaired' } }) });
  assert.equal(sc.isActive(), false);
  assert.equal(mainEl.classList.contains('shell'), false);
  assert.equal(promptEl.textContent, '❯');
  assert.deepEqual(unpaired, ['this device was unpaired']);
  assert.deepEqual(notices, ['this device was unpaired']);
});

test('transcript controller: shell_transcript truncation, prependHistory, and optimistic failure modes', () => {
  const doc = createFakeDoc();
  const transcriptEl = doc.createElement('div');
  const historyMoreEl = doc.createElement('button');
  const queueEl = doc.createElement('div');
  transcriptEl.append(historyMoreEl, queueEl);
  doc.root.appendChild(transcriptEl);

  const notices = [];
  const state = { sid: '5', cur: { sid: '5', cwd: '/repo', model: 'codex/default' }, sessionsCache: [], replayed: true, marlinVersion: '', homeDir: '' };
  const tc = createTranscriptController({
    doc,
    transcriptEl,
    queueEl,
    historyMoreEl,
    getState: () => state,
    onNotice: m => notices.push(m),
    onSend: async () => ({ ok: {} }),
  });

  // Optimistic unconfirmed vs rejected styling.
  const u = tc.addOptimisticInput('5', 'maybe', false);
  tc.rejectOptimisticInput(u, 'timeout', true);
  assert.ok(u.node.classList.contains('unconfirmed'));
  const r = tc.addOptimisticInput('5', 'bad', false);
  tc.rejectOptimisticInput(r, 'rejected by daemon', false);
  assert.ok(r.node.classList.contains('rejected'));

  // Shell transcript > 2000 lines shows earlier-lines marker.
  const big = Array.from({ length: 2050 }, (_, i) => `line ${i}`).join('\n');
  tc.addBlock({ seq: 20, body: { shell_transcript: { ran: 'seq 2050', exit_code: 0, text: big } } });
  const sh = transcriptEl.querySelector('.shell pre');
  assert.match(sh.innerHTML, /… 50 earlier lines/);

  // Prepending older history inserts right after #history-more in order.
  tc.prependHistory([
    { seq: 1, body: { user_msg: { text: 'first' } } },
    { seq: 2, body: { assistant_msg: { text: 'second' } } },
  ]);
  assert.equal(historyMoreEl.nextSibling.dataset.seq, '1');
  assert.equal(historyMoreEl.nextSibling.nextSibling.dataset.seq, '2');
});

test('shell controller: disconnect after frame reattaches when visible and closes on exit', () => {
  const doc = createFakeDoc();
  const mainEl = doc.createElement('div');
  const termEl = doc.createElement('div');
  const inputEl = doc.createElement('textarea');
  doc.root.append(mainEl, termEl, inputEl);

  const sockets = [];
  class FakeWS {
    constructor(url) { this.url = url; this.readyState = 1; this.sent = []; sockets.push(this); }
    send(d) { this.sent.push(JSON.parse(d)); }
    close() { this.readyState = 3; }
  }
  const state = { sid: '9', cur: { sid: '9', state: 'idle', shell_id: 11 } };
  const sc = createShellController({
    doc,
    win: { location: { protocol: 'http:', host: '127.0.0.1:8377' } },
    WebSocketCtor: FakeWS,
    mainEl,
    termEl,
    inputEl,
    getSession: () => state,
    measureGrid: () => ({ cols: 100, rows: 30 }),
  });

  sc.sync();
  assert.equal(sockets.length, 1);
  assert.match(sockets[0].url, /ws:\/\/127\.0\.0\.1:8377\/shell\?shell_id=11&cols=100&rows=30/);
  sockets[0].onmessage({ data: JSON.stringify({ frame: { cols: 100, rows: 30, alternate: false, history: 0, lines: ['$ '], cursor: { x: 2, y: 0, visible: true } } }) });

  // Unexpected close triggers automatic reattach while visible.
  sockets[0].onclose();
  assert.equal(sockets.length, 2);

  // Resume forces a fresh socket (iOS wake from sleep).
  sc.resume();
  assert.equal(sockets.length, 3);

  // Exited closes cleanly without reattaching.
  sockets[2].onmessage({ data: JSON.stringify({ exited: { code: 0 } }) });
  assert.equal(sc.isActive(), false);
  assert.equal(sockets.length, 3);
});
