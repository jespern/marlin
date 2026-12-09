// Transcript DOM controller: block rendering, live deltas, tool-group folding,
// inter-session turns, optimistic/queued inputs, image strips, and sticky scroll.

import { diffHtml, escHtml, isDiff, renderMd } from './markdown.js';
import { displayCwd, encodeClientMsg, shellExitLabel } from './protocol.js';
import { sgrRows } from './sgr.js';
import {
  REHYDRATION_PREFIX,
  clippedNote,
  isAskUserTool,
  isCompactionStatusNote,
  lower,
  marlinTool,
  marlinToolLine,
  questionAnswerText,
  questionArgs,
  rehydrationNote,
  shellDisplayCommand,
  shellFileIntent,
  shellHtml,
  shellSummary,
  toolDisplayArg,
  toolDisplayName,
} from './shell_format.js';

export const SHELL_TRANSCRIPT_LINES = 2000;

export function nearBottom(view) {
  return view.scrollHeight - view.clientHeight - view.scrollTop < 48;
}

export function createSticky(view, { onPin = () => {}, ResizeObserverCtor = globalThis.ResizeObserver, MutationObserverCtor = globalThis.MutationObserver } = {}) {
  const s = { pinned: true, top: 0, height: 0, client: 0 };
  const settle = () => {
    s.top = view.scrollTop;
    s.height = view.scrollHeight;
    s.client = view.clientHeight;
  };
  s.set = pinned => {
    if (s.pinned !== pinned) {
      s.pinned = pinned;
      onPin(pinned);
    }
  };
  s.stick = () => {
    if (s.pinned) view.scrollTop = view.scrollHeight;
    settle();
  };
  view.addEventListener?.('scroll', () => {
    const up = view.scrollTop < s.top - 1 && view.scrollHeight === s.height && view.clientHeight === s.client;
    if (nearBottom(view)) s.set(true);
    else if (up) s.set(false);
    settle();
  }, { passive: true });
  view.addEventListener?.('wheel', e => {
    if (e.deltaY < 0) s.set(false);
  }, { passive: true });
  let touchY = null;
  view.addEventListener?.('touchstart', e => {
    touchY = e.touches[0].clientY;
  }, { passive: true });
  view.addEventListener?.('touchmove', e => {
    const y = e.touches[0].clientY;
    if (touchY !== null && y > touchY + 4) s.set(false);
    touchY = y;
  }, { passive: true });
  if (ResizeObserverCtor) new ResizeObserverCtor(s.stick).observe(view);
  if (MutationObserverCtor) {
    new MutationObserverCtor(s.stick).observe(view, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ['open'],
    });
  }
  view.addEventListener?.('load', s.stick, true);
  return s;
}

export function createTranscriptController({
  doc = globalThis.document,
  cssEscape = s => (globalThis.CSS?.escape ? globalThis.CSS.escape(s) : String(s).replace(/(["\\])/g, '\\$1')),
  transcriptEl,
  queueEl,
  historyMoreEl,
  jumpEl,
  statusStateEl,
  getState,
  onOpenImage = () => {},
  onPlanProposal = () => {},
  onSend,
  onNotice = () => {},
  nextRequestId = () => Date.now(),
}) {
  let deltaEl = null;
  let deltaText = '';
  let reasoningEl = null;
  let reasoningText = '';
  let pendingInputs = [];
  let queuedEntries = [];

  const stick = createSticky(transcriptEl, {
    onPin: pinned => {
      if (pinned) jumpEl?.classList.remove('show');
    },
  });

  function el(tag, cls, text) {
    const e = doc.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }

  function scrollBottom(force = false) {
    if (force) stick.set(true);
    if (stick.pinned) {
      transcriptEl.scrollTop = transcriptEl.scrollHeight;
      jumpEl?.classList.remove('show');
    } else {
      jumpEl?.classList.add('show');
    }
  }

  function appendToTranscript(t, node) {
    if (queueEl.parentNode === t) t.insertBefore(node, queueEl);
    else t.appendChild(node);
  }

  function clearDelta() {
    if (deltaEl) {
      deltaEl.remove();
      deltaEl = null;
    }
    deltaText = '';
  }

  function clearReasoning() {
    if (reasoningEl) {
      reasoningEl.remove();
      reasoningEl = null;
    }
    reasoningText = '';
  }

  function appendDelta(text, replace = false) {
    if (!deltaEl) {
      deltaEl = el('div', 'block md');
      appendToTranscript(transcriptEl, deltaEl);
    }
    if (replace) deltaText = '';
    deltaText += text;
    deltaEl.innerHTML = renderMd(deltaText);
  }

  function appendReasoningDelta(text, replace = false) {
    if (!reasoningEl) {
      reasoningEl = el('div', 'block reasoning md');
      appendToTranscript(transcriptEl, reasoningEl);
    }
    if (replace) reasoningText = '';
    reasoningText += text;
    reasoningEl.innerHTML = renderMd(reasoningText);
    scrollBottom();
  }

  function imageStrip(attachments) {
    const shown = hash => transcriptEl.querySelector(`img[data-hash="${cssEscape(hash)}"]`);
    const images = (attachments || []).filter(
      a => a && a.hash && (a.mime || '').startsWith('image/') && !shown(a.hash),
    );
    if (!images.length) return null;
    const strip = el('div', 'images');
    for (const a of images) {
      const src = '/blob?hash=' + encodeURIComponent(a.hash);
      const link = el('a');
      link.href = src;
      link.onclick = e => {
        e.preventDefault();
        onOpenImage(src, a.name || 'image');
      };
      const img = el('img');
      img.src = src;
      img.alt = a.name || 'image';
      img.dataset.hash = a.hash;
      img.loading = 'lazy';
      img.onerror = () => link.replaceWith(el('span', 'note', '[' + (a.name || 'image') + ']'));
      link.appendChild(img);
      strip.appendChild(link);
    }
    return strip;
  }

  function addOptimisticInput(targetSid, text, steer) {
    const requestId = nextRequestId();
    const node = el('div', 'block user optimistic' + (steer ? ' queued' : ''), (steer ? '↪ ' : '') + text);
    node.dataset.requestId = String(requestId);
    if (steer) queueEl.appendChild(node);
    else appendToTranscript(transcriptEl, node);
    const entry = { requestId, sid: targetSid, text, steer, node };
    pendingInputs.push(entry);
    scrollBottom(true);
    return entry;
  }

  function settleOptimisticInput(kind, text, attachments) {
    const { sid } = getState();
    const i = pendingInputs.findIndex(p => String(p.sid) === String(sid) && p.text === text);
    if (i < 0) return false;
    const pending = pendingInputs.splice(i, 1)[0];
    if (!pending.node.isConnected) return false;
    pending.node.className = 'block user';
    pending.node.textContent = (kind === 'steer' ? '↪ ' : '') + text;
    const strip = imageStrip(attachments);
    if (strip) pending.node.appendChild(strip);
    delete pending.node.dataset.requestId;
    appendToTranscript(transcriptEl, pending.node);
    scrollBottom();
    return true;
  }

  function rejectOptimisticInput(pending, message, uncertain) {
    if (!pending.node.isConnected) return;
    if (uncertain) {
      pending.node.classList.add('unconfirmed');
      pending.node.title = 'delivery unconfirmed: ' + message;
    } else {
      const i = pendingInputs.indexOf(pending);
      if (i >= 0) pendingInputs.splice(i, 1);
      pending.node.className = 'block user rejected';
      pending.node.title = message;
    }
    onNotice(message);
  }

  function markOptimisticAccepted(pending) {
    if (pending.node.isConnected && pendingInputs.includes(pending)) {
      pending.node.classList.add('accepted');
    }
  }

  function queuedCard(item) {
    const v = item.input;
    const text = v.display_text || v.text || '';
    const count = Array.isArray(v.attachments) ? v.attachments.length : 0;
    const node = el(
      'div',
      'block user queued' + (item.sent ? ' sent' : ''),
      v.from ? undefined : '↪ ' + text,
    );
    if (v.from) {
      const line = el('span', 'said-line');
      line.append(el('span', 'arrow in', '←'), ' ' + v.from + ' · ' + text);
      if (count) {
        line.appendChild(
          el('span', 'note', (text ? ' ' : '') + '[' + count + (count === 1 ? ' image]' : ' images]')),
        );
      }
      node.appendChild(line);
      node.onclick = e => {
        if (!e.target.closest?.('.unqueue')) node.classList.toggle('open');
      };
    } else if (count) {
      node.appendChild(
        el('span', 'note', (text ? ' ' : '') + '[' + count + (count === 1 ? ' image]' : ' images]')),
      );
    }
    if (item.sent) return node;
    const x = el('button', 'unqueue', '×');
    x.title = 'don’t send';
    x.setAttribute('aria-label', 'don’t send');
    x.onclick = async () => {
      node.classList.add('cancelling');
      const { sid } = getState();
      const r = await onSend(
        encodeClientMsg('unqueue', { sid, id: item.id, request_id: nextRequestId() }),
      );
      if (r && r.err) {
        node.classList.remove('cancelling');
        onNotice(r.err.msg);
      }
    };
    node.appendChild(x);
    return node;
  }

  function showQueue(items) {
    const { sid } = getState();
    queuedEntries = items;
    const listed = items.map(item => item.input.display_text || item.input.text);
    pendingInputs = pendingInputs.filter(p => {
      const i = p.steer && String(p.sid) === String(sid) ? listed.indexOf(p.text) : -1;
      if (i < 0) return true;
      listed.splice(i, 1);
      p.node.remove();
      return false;
    });
    const inFlight = [...queueEl.children].filter(n => n.classList.contains('optimistic'));
    queueEl.replaceChildren(...items.map(queuedCard), ...inFlight);
    scrollBottom();
  }

  function lastToolGroup(t) {
    const last = queueEl.parentNode === t ? queueEl.previousElementSibling : t.lastElementChild;
    return last && last.classList.contains('tool-group') ? last : null;
  }

  function updateToolGroup(g) {
    const calls = [...g.children].filter(c => c.classList.contains('tool'));
    const failed = calls.filter(c => c.classList.contains('err')).length;
    const running = calls.filter(c => c.dataset.call && !c.querySelector('pre')).length;
    const single = calls.length <= 1;
    if (single !== g.classList.contains('single')) {
      g.classList.toggle('single', single);
      g.open = single;
    }
    const s = g.firstElementChild;
    s.replaceChildren(
      '⚙ ' + (running ? 'Running ' : 'Ran ') + calls.length + (calls.length === 1 ? ' command' : ' commands'),
    );
    const said = calls
      .filter(c => c.dataset.call && !c.querySelector('pre'))
      .map(c => c.dataset.said)
      .filter(Boolean)
      .pop();
    if (said) s.appendChild(el('span', 'said', ' · ' + said));
    if (failed) s.appendChild(el('span', 'failed', ' · ' + failed + ' failed'));
  }

  function addToToolGroup(t, node, kind) {
    let g = lastToolGroup(t);
    if (!g) {
      if (kind !== 'tool_call') return false;
      g = el('details', 'block tool-group single');
      g.open = true;
      g.appendChild(el('summary'));
      appendToTranscript(t, g);
    }
    g.appendChild(node);
    updateToolGroup(g);
    return true;
  }

  function marlinToolSummary(summary, line) {
    summary.replaceChildren(
      line.tool === 'message' ? el('span', 'arrow out', '→') : '⚙',
      ' ',
      el('span', 'name', line.verb),
    );
    if (line.target) summary.append(' ', el('span', 'prev', line.target));
    if (line.note) summary.append(el('span', 'said', ': ' + line.note.slice(0, 400)));
  }

  function agentMessage(v) {
    const said = v.display_text || v.text || '';
    const node = el('details', 'block tool message-in');
    const summary = el('summary');
    summary.append(
      el('span', 'arrow in', '←'),
      ' ',
      el('span', 'name', v.from),
      el('span', 'said', ' · ' + said.split('\n', 1)[0].trim().slice(0, 400)),
    );
    node.appendChild(summary);
    node.appendChild(el('div', 'sent', said));
    return node;
  }

  function agentTurn(v, b) {
    const node = el('details', 'block agent-turn message-in');
    node.dataset.turn = String(b.turn_id);
    const said = v.display_text || v.text || '';
    const summary = el('summary');
    summary.append(
      el('span', 'arrow in', '←'),
      ' ',
      el('span', 'name', v.from),
      el('span', 'said', ' · ' + said.split('\n', 1)[0].trim().slice(0, 400)),
      el('span', 'replies'),
    );
    const body = el('div', 'turn-body');
    body.appendChild(el('div', 'block sent-message', said));
    node.append(summary, body);
    node.agentTurn = { v, names: [] };
    return node;
  }

  function noteAgentTurn(node, kind, v) {
    if (kind !== 'tool_call' || marlinTool(v.name) !== 'message') return;
    const { sessionsCache } = getState();
    const line = marlinToolLine(v.name, v.args_json, true, sessionsCache);
    const name = (line.target || '').split(' · ')[0];
    const names = node.agentTurn.names;
    if (!name || names.includes(name)) return;
    names.push(name);
    node
      .querySelector('summary .replies')
      .replaceChildren(' · ', el('span', 'arrow out', '→'), ' ' + names.join(', '));
  }

  function unfoldAgentTurn(node) {
    const message = agentMessage(node.agentTurn.v);
    if (node.dataset.seq) message.dataset.seq = node.dataset.seq;
    const body = node.querySelector('.turn-body');
    body.firstElementChild.remove();
    node.replaceWith(message, ...body.children);
  }

  function questionRecord(v) {
    const node = el('div', 'block question-record');
    node.dataset.call = v.call_id;
    const args = questionArgs(v.args_json);
    node.appendChild(el('div', 'qh', '? ' + (args.question || '(question)')));
    args.options.forEach((option, i) => node.appendChild(el('div', 'opt', '  ' + (i + 1) + '. ' + option)));
    return node;
  }

  function answerQuestionRecord(node, result) {
    node.classList.add('done');
    const answered = result.status === 'ok';
    const answer = questionAnswerText(result.inline_body || '');
    let picked = false;
    for (const row of node.querySelectorAll('.opt')) {
      const option = row.textContent.replace(/^\s*\d+\. /, '');
      const chosen = answered && option.trim() === answer;
      row.classList.toggle('chosen', chosen);
      row.textContent = (chosen ? '✓ ' : '  ') + row.textContent.slice(2);
      picked = picked || chosen;
    }
    if (picked) return;
    if (answered && answer) node.appendChild(el('div', 'ans', '↳ ' + answer));
    else node.appendChild(el('div', 'ans none', '↳ ' + (answer || 'no answer')));
  }

  function shellTranscriptNode(v) {
    const node = el('div', 'block shell');
    const head = el('div', 'head');
    head.appendChild(el('span', 'cmd', '$ ' + (v.ran || 'shell')));
    head.appendChild(el('span', 'status', ' · ' + shellExitLabel(v)));
    node.appendChild(head);
    const rows = v.styled ? sgrRows(v.styled) : (v.text || '').split('\n').map(escHtml);
    while (rows.length && !rows[rows.length - 1]) rows.pop();
    const skip = Math.max(0, rows.length - SHELL_TRANSCRIPT_LINES);
    const pre = el('pre');
    pre.innerHTML =
      (skip ? `<span class="earlier">… ${skip} earlier lines</span>\n` : '') + rows.slice(skip).join('\n');
    node.appendChild(pre);
    return node;
  }

  function syncWelcome() {
    const { cur, replayed, marlinVersion, homeDir } = getState();
    let card = transcriptEl.querySelector('#welcome');
    const content = [...transcriptEl.children].some(
      c => c.id !== 'history-more' && c.id !== 'welcome' && !(c.id === 'queue' && !c.children.length),
    );
    const stateCls = statusStateEl ? statusStateEl.className : '';
    const show = !!cur && replayed && !content && !/running|awaiting_approval|shell/.test(stateCls);
    transcriptEl.classList.toggle('empty', show);
    if (!show) {
      if (card) card.remove();
      return;
    }
    if (!card) {
      card = el('div');
      card.id = 'welcome';
      appendToTranscript(transcriptEl, card);
    }
    const rows = [
      ['marlin', marlinVersion ? 'v' + marlinVersion : '', 'dim'],
      null,
      ['model', cur.model || '', 'v'],
      ['folder', displayCwd(cur.cwd, homeDir), 'path'],
      null,
      ['prompt', 'type below and send', 'dim'],
      ['/', 'slash commands · /model', 'dim'],
      ['!!', 'a shell in this folder', 'dim'],
      ['☰', 'sessions · + new', 'dim'],
    ];
    card.replaceChildren(
      ...rows.flatMap(r => (r ? [el('span', 'k', r[0]), el('span', r[2], r[1])] : [el('span', 'gap')])),
    );
  }

  function addBlock(b, target = transcriptEl, live = true) {
    const t = target;
    const { cur, sessionsCache } = getState();
    const kind = Object.keys(b.body)[0];
    const v = b.body[kind];

    const turn = t.agentTurn;
    if (turn && turn.parentNode === t && b.turn_id && turn.dataset.turn === String(b.turn_id)) {
      if ((kind === 'user_msg' || kind === 'steer') && !v.from) {
        t.agentTurn = null;
        unfoldAgentTurn(turn);
      } else {
        addBlock(b, turn.querySelector('.turn-body'), live);
        noteAgentTurn(turn, kind, v);
        return;
      }
    }

    let node = null;
    if (kind === 'user_msg' && v.from && b.turn_id) {
      node = agentTurn(v, b);
      t.agentTurn = node;
    } else if ((kind === 'user_msg' || kind === 'steer') && v.from) {
      node = agentMessage(v);
    } else if (kind === 'user_msg') {
      const synthetic = v.synthetic || (v.text || '').startsWith(REHYDRATION_PREFIX);
      if (!synthetic && target === transcriptEl) onPlanProposal(false);
      if (synthetic) {
        node = el('div', 'block note', '[' + rehydrationNote(v.text) + ']');
      } else if (live && settleOptimisticInput(kind, v.text || '', v.attachments)) {
        return;
      } else {
        node = el('div', 'block user', v.text);
        const strip = imageStrip(v.attachments);
        if (strip) node.appendChild(strip);
      }
    } else if (kind === 'assistant_msg') {
      if (live) {
        clearDelta();
        clearReasoning();
      }
      if (cur && cur.plan_mode && target === transcriptEl) onPlanProposal(true);
      node = el('div', 'block md');
      node.innerHTML = renderMd(v.text);
    } else if (kind === 'reasoning') {
      if (live) {
        if (v.commentary) clearDelta();
        else clearReasoning();
      }
      node = el('div', 'block reasoning md');
      node.innerHTML = renderMd(v.text);
    } else if (kind === 'tool_call' && isAskUserTool(v.name)) {
      node = questionRecord(v);
    } else if (kind === 'tool_call' && marlinTool(v.name)) {
      const line = marlinToolLine(v.name, v.args_json, false, sessionsCache);
      node = el('details', 'block tool' + (line.tool === 'message' ? ' message-out' : ''));
      const s = el('summary');
      marlinToolSummary(s, line);
      node.appendChild(s);
      if (line.text) node.appendChild(el('div', 'sent', line.text));
      node.dataset.call = v.call_id;
      node.dataset.marlinTool = v.name;
      node.dataset.said = line.verb + (line.target ? ' ' + line.target : '');
    } else if (kind === 'tool_call') {
      node = el('details', 'block tool');
      const s = el('summary', null, '⚙ ');
      const command = lower(v.name) === 'bash' ? toolDisplayArg(v.name, v.args_json, '') : null;
      const shown = command ? shellDisplayCommand(command.value) : '';
      const intent = command ? shellFileIntent(shown) : null;
      const cwd = cur ? cur.cwd : '';
      const summary = command ? shellSummary(shown, cwd) : null;
      s.appendChild(
        el(
          'span',
          'name',
          intent ? { read: 'Read', write: 'Write', edit: 'Edit' }[intent.kind] : toolDisplayName(v.name),
        ),
      );
      const arg = summary ? { value: summary, isPath: !!intent } : toolDisplayArg(v.name, v.args_json, cwd);
      if (arg && intent) {
        s.appendChild(doc.createTextNode(' '));
        s.appendChild(el('span', 'prev', arg.value.slice(0, 400)));
      } else if (arg) {
        s.appendChild(doc.createTextNode(' '));
        const preview = arg.value.slice(0, 400);
        if (lower(v.name) === 'bash') {
          const prev = el('span', 'prev sh');
          prev.innerHTML = shellHtml(shellDisplayCommand(preview));
          s.appendChild(prev);
        } else {
          s.appendChild(el('span', 'prev', preview));
        }
      }
      node.appendChild(s);
      if (summary) {
        const script = el('pre', 'sh');
        script.innerHTML = shellHtml(shellDisplayCommand(command.value));
        node.appendChild(script);
      }
      node.dataset.call = v.call_id;
    } else if (kind === 'tool_result') {
      const pre = el('pre');
      const body = v.inline_body || '';
      if (isDiff(body)) pre.innerHTML = diffHtml(body);
      else pre.textContent = body;
      const call = t.querySelector(`[data-call="${cssEscape(v.call_id || '')}"]`);
      if (call && call.classList.contains('question-record')) {
        answerQuestionRecord(call, v);
        return;
      }
      const strip = imageStrip(v.attachments);
      if (strip) {
        const shown = el('div', 'block tool-images');
        shown.appendChild(strip);
        if (b.seq) shown.dataset.seq = String(b.seq);
        const anchor = call ? call.closest?.('.tool-group') || call : null;
        if (anchor) anchor.after(shown);
        else appendToTranscript(t, shown);
        if (live) scrollBottom();
      }
      if (call) {
        if (v.status && v.status !== 'ok') call.classList.add('err');
        if (call.dataset.marlinTool) {
          const nameEl = call.querySelector('summary .name');
          const done = marlinToolLine(call.dataset.marlinTool, '', true, sessionsCache);
          if (nameEl && done) nameEl.textContent = done.verb;
        }
        call.appendChild(pre);
        const group = call.closest?.('.tool-group');
        if (group) updateToolGroup(group);
        return;
      }
      node = el('details', 'block tool' + (v.status !== 'ok' ? ' err' : ''));
      node.appendChild(el('summary', null, 'result'));
      node.appendChild(pre);
    } else if (kind === 'system_note') {
      if (isCompactionStatusNote(v.text || '')) return;
      node = el('div', 'block note', '[' + clippedNote(v.text || '') + ']');
    } else if (kind === 'shell_transcript') {
      node = shellTranscriptNode(v);
    } else if (kind === 'compaction') {
      node = el('div', 'block note', '≋ context compacted');
    } else if (kind === 'approval') {
      node = el('div', 'block note', 'approval: ' + (v.decision || 'pending'));
    } else if (kind === 'steer') {
      if (live && settleOptimisticInput(kind, v.text || '', v.attachments)) return;
      node = el('div', 'block user', '↪ ' + v.text);
      const strip = imageStrip(v.attachments);
      if (strip) node.appendChild(strip);
    }

    if (node) {
      if (b.seq) node.dataset.seq = String(b.seq);
      const foldable =
        (kind === 'tool_call' &&
          !node.classList.contains('question-record') &&
          !node.classList.contains('message-out')) ||
        kind === 'tool_result' ||
        kind === 'system_note' ||
        kind === 'approval';
      if (!foldable || !addToToolGroup(t, node, kind)) appendToTranscript(t, node);
      if (live) scrollBottom();
    }
  }

  function prependHistory(blocks) {
    const oldHeight = transcriptEl.scrollHeight;
    const fragment = doc.createDocumentFragment();
    for (const b of blocks) addBlock(b, fragment, false);
    transcriptEl.insertBefore(fragment, historyMoreEl.nextSibling);
    transcriptEl.scrollTop += transcriptEl.scrollHeight - oldHeight;
  }

  function readingAnchor() {
    if (stick.pinned) return null;
    const top = transcriptEl.getBoundingClientRect().top;
    for (const node of transcriptEl.querySelectorAll('[data-seq]')) {
      const r = node.getBoundingClientRect();
      if (r.bottom > top + 1) return { seq: node.dataset.seq, offset: Math.round(r.top - top) };
    }
    return null;
  }

  function applyReading(anchor) {
    const node = anchor && transcriptEl.querySelector(`[data-seq="${cssEscape(String(anchor.seq))}"]`);
    if (!node) return false;
    stick.set(false);
    transcriptEl.scrollTop += node.getBoundingClientRect().top - transcriptEl.getBoundingClientRect().top - anchor.offset;
    return true;
  }

  function reset() {
    pendingInputs = [];
    queuedEntries = [];
    transcriptEl.agentTurn = null;
    queueEl.replaceChildren();
    clearDelta();
    clearReasoning();
    stick.set(true);
    jumpEl?.classList.remove('show');
    transcriptEl.replaceChildren(historyMoreEl, queueEl);
  }

  return {
    stick,
    scrollBottom,
    clearDelta,
    clearReasoning,
    appendDelta,
    appendReasoningDelta,
    addOptimisticInput,
    settleOptimisticInput,
    rejectOptimisticInput,
    markOptimisticAccepted,
    showQueue,
    addBlock,
    prependHistory,
    syncWelcome,
    readingAnchor,
    applyReading,
    reset,
    getQueuedEntries: () => queuedEntries,
  };
}
