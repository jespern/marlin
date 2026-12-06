// Live `/shell` WebSocket view (`!!`): terminal grid measurement, SGR frame
// rendering, reconnect/resume across iOS sleep, keybar & full-screen key routing.

import { arrowSeq, ctrlChar, sgrRows } from './sgr.js';
import { createSticky } from './transcript.js';

export const TERM_FONT_PX = 13;

export function createShellController({
  doc = globalThis.document,
  win = globalThis.window,
  WebSocketCtor = globalThis.WebSocket,
  mainEl,
  termEl,
  inputEl,
  attachBtnEl,
  promptEl,
  ctrlKeyBtnEl,
  getSession,
  hasKeyboard = () => false,
  onGrowInput = () => {},
  onNotice = () => {},
  onStateSync = () => {},
  onUnpaired = () => {},
  measureGrid = null,
}) {
  let ws = null;
  let view = null;
  let lostShellId = 0;
  let ctrlArmed = false;

  const termStick = createSticky(termEl);

  function termGrid() {
    if (measureGrid) return measureGrid();
    const probe = doc.createElement('span');
    probe.textContent = 'M'.repeat(20);
    probe.style.cssText = `font-size:${TERM_FONT_PX}px;position:absolute;visibility:hidden`;
    termEl.appendChild(probe);
    const cell = probe.getBoundingClientRect().width / 20 || 8;
    const line = TERM_FONT_PX * 1.25;
    probe.remove();
    const style = win.getComputedStyle(termEl);
    const width = termEl.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
    const height = termEl.clientHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
    return {
      cols: Math.max(10, Math.floor(width / cell)),
      rows: Math.max(4, Math.floor(height / line)),
    };
  }

  function setShellComposer(on) {
    inputEl.placeholder = on ? 'command…' : 'message marlin…';
    inputEl.setAttribute('autocapitalize', on ? 'off' : 'sentences');
    inputEl.setAttribute('autocorrect', on ? 'off' : 'on');
    inputEl.setAttribute('autocomplete', on ? 'off' : 'on');
    inputEl.spellcheck = !on;
    if (doc.activeElement === inputEl) {
      inputEl.blur();
      inputEl.focus();
    }
    if (attachBtnEl) attachBtnEl.hidden = on;
    if (promptEl) promptEl.textContent = on ? '$' : '❯';
  }

  function drawFrame(f) {
    if (!view) return;
    view.frame = f;
    if (!view.drawn) termStick.set(true);
    termEl.style.fontSize = TERM_FONT_PX * Math.min(1, view.grid.cols / f.cols) + 'px';
    const cursor = f.cursor && f.cursor.visible ? { row: f.history + f.cursor.y, col: f.cursor.x } : null;
    const lines = f.lines.slice();
    const want = f.alternate ? f.history + f.rows : cursor ? cursor.row + 1 : 0;
    while (lines.length < want) lines.push('');
    termEl.innerHTML = sgrRows(lines.join('\n'), cursor)
      .map(r => `<div class="row">${r}</div>`)
      .join('');
    view.drawn = true;
  }

  function openSocket(target) {
    const grid = view.grid;
    const query = new URLSearchParams({ ...target, cols: String(grid.cols), rows: String(grid.rows) });
    if (!target.command) query.delete('command');
    const proto = win.location.protocol === 'https:' ? 'wss://' : 'ws://';
    const socket = new WebSocketCtor(proto + win.location.host + '/shell?' + query.toString());
    ws = socket;
    view.claimed = false;
    let framed = false;

    socket.onmessage = e => {
      if (socket !== ws || !view) return;
      const m = JSON.parse(e.data);
      if (m.frame) {
        framed = true;
        if (!view.claimed) {
          view.claimed = view.typed = true;
          const g = view.grid;
          if (m.frame.cols !== g.cols || m.frame.rows !== g.rows) {
            socket.send(JSON.stringify({ resize: g }));
          }
        }
        drawFrame(m.frame);
      } else if (m.opened) {
        view.shellId = m.opened.shell_id;
      } else if (m.exited) {
        close();
      } else if (m.err) {
        lostShellId = view.shellId;
        const code = m.err.code;
        onNotice(m.err.msg);
        close();
        if (code === 'unpaired') onUnpaired(m.err.msg);
      }
    };

    socket.onclose = () => {
      if (socket !== ws) return;
      ws = null;
      if (framed) reattach();
    };
  }

  function connect(target) {
    close();
    mainEl.classList.add('shell');
    setShellComposer(true);
    const { sid } = getSession();
    view = { sid, shellId: Number(target.shell_id) || 0, grid: termGrid(), frame: null, typed: false };
    onStateSync();
    openSocket(target);
  }

  function reattach() {
    if (!view || ws || !view.shellId || doc.visibilityState !== 'visible') return;
    openSocket({ shell_id: view.shellId });
  }

  function close() {
    if (!view) return;
    const socket = ws;
    ws = null;
    view = null;
    ctrlArmed = false;
    ctrlKeyBtnEl?.classList.remove('on');
    if (socket && socket.readyState <= 1) socket.close();
    mainEl.classList.remove('shell');
    termEl.replaceChildren();
    setShellComposer(false);
    onStateSync();
  }

  function sync() {
    const { sid, cur } = getSession();
    if (!cur || String(cur.sid) !== String(sid)) return;
    const id = Number(cur.shell_id) || 0;
    if (view && !ws && id !== view.shellId) {
      if (!view.shellId && id) {
        view.shellId = id;
        reattach();
        return;
      }
      close();
    }
    if (id && !view && id !== lostShellId) connect({ shell_id: id });
  }

  function resume() {
    if (!view) return;
    const socket = ws;
    ws = null;
    if (socket && socket.readyState <= 1) socket.close();
    reattach();
  }

  function resetLost() {
    lostShellId = 0;
  }

  function send(data) {
    if (!ws || ws.readyState !== 1 || !data || !view) return;
    view.typed = true;
    ws.send(JSON.stringify({ input: data }));
  }

  function liveKeys() {
    return !!(view && view.frame && view.frame.alternate);
  }

  function submit() {
    const text = inputEl.value;
    inputEl.value = '';
    onGrowInput();
    send(text + '\r');
  }

  function sendKey(seq) {
    if (inputEl.value) {
      send(inputEl.value);
      inputEl.value = '';
      onGrowInput();
    }
    send(seq);
  }

  function arrow(dir) {
    return arrowSeq(dir, !!(view && view.frame && view.frame.app_cursor));
  }

  function handleKeybar(key) {
    if (key === 'ctrl') {
      ctrlArmed = !ctrlArmed;
      ctrlKeyBtnEl?.classList.toggle('on', ctrlArmed);
      return;
    }
    if (key === 'bs' && inputEl.value && !liveKeys()) {
      inputEl.value = inputEl.value.slice(0, -1);
      onGrowInput();
      return;
    }
    if (key === '^C') {
      inputEl.value = '';
      onGrowInput();
      send('\x03');
      return;
    }
    const seq = {
      esc: '\x1b',
      tab: '\t',
      '^D': '\x04',
      bs: '\x7f',
      up: arrow('up'),
      down: arrow('down'),
      left: arrow('left'),
      right: arrow('right'),
    }[key];
    if (seq) sendKey(seq);
  }

  function handleBeforeInput(e) {
    if (!view) return;
    if (ctrlArmed && e.data) {
      e.preventDefault();
      ctrlArmed = false;
      ctrlKeyBtnEl?.classList.remove('on');
      sendKey(ctrlChar(e.data.slice(-1)));
    }
  }

  function handleInput(e) {
    if (!liveKeys()) return;
    const v = e.target.value;
    if (v) {
      e.target.value = '';
      send(v.replace(/\n/g, '\r'));
    }
  }

  function handleKeydown(e) {
    if (!view || e.target !== inputEl || e.isComposing) return;
    const keys = {
      Enter: '\r',
      Tab: '\t',
      Escape: '\x1b',
      Backspace: '\x7f',
      ArrowUp: arrow('up'),
      ArrowDown: arrow('down'),
      ArrowLeft: arrow('left'),
      ArrowRight: arrow('right'),
    };
    let seq = null;
    if (e.ctrlKey && !e.metaKey && !e.altKey && e.key.length === 1 && /[a-z@\[\\\]^_]/i.test(e.key)) {
      seq = ctrlChar(e.key);
    } else if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault();
      e.stopImmediatePropagation?.();
      if (liveKeys()) send('\r');
      else submit();
      return;
    } else if (liveKeys() && keys[e.key]) {
      seq = keys[e.key];
    } else if (liveKeys() && hasKeyboard() && e.key.length === 1 && !e.metaKey) {
      seq = e.key;
    } else if (!liveKeys() && ['Tab', 'ArrowUp', 'ArrowDown'].includes(e.key)) {
      seq = keys[e.key];
    } else if (!liveKeys() && e.key === 'Escape') {
      e.preventDefault();
      e.stopImmediatePropagation?.();
      return;
    }
    if (seq == null) return;
    e.preventDefault();
    e.stopImmediatePropagation?.();
    if (liveKeys()) send(seq);
    else sendKey(seq);
  }

  function handleResize() {
    if (!view) return;
    const grid = termGrid();
    if (grid.cols === view.grid.cols && grid.rows === view.grid.rows) return;
    view.grid = grid;
    if (view.typed && ws && ws.readyState === 1) ws.send(JSON.stringify({ resize: grid }));
    if (view.frame) drawFrame(view.frame);
  }

  return {
    isActive: () => !!view,
    getView: () => view,
    connect,
    reattach,
    close,
    sync,
    resume,
    resetLost,
    drawFrame,
    send,
    submit,
    sendKey,
    liveKeys,
    handleKeybar,
    handleBeforeInput,
    handleInput,
    handleKeydown,
    handleResize,
  };
}
