// Shell lexical highlighting, shell intent analysis, and tool-row formatting.
// Mirrors client/render.zig, client/shell_intent.zig, and client/layout.zig.
// Pure ES module — zero DOM dependencies.

import { escHtml } from './markdown.js';

const SHELL_KEYWORDS = new Set(
  'case do done elif else esac fi for function if in select then time until while'.split(' '),
);
const SHELL_COMMAND_KEYWORDS = new Set(
  'do elif else for function if select then time until while'.split(' '),
);
const SHELL_WRAPPERS = new Set('command builtin env exec nohup sudo'.split(' '));
const isShellOp = c => '&|;<>()'.includes(c);
const isDigit = c => c >= '0' && c <= '9';

export function shellOperatorEnd(cmd, start) {
  let at = start;
  while (at < cmd.length && isDigit(cmd[at])) at++;
  if (at === cmd.length || !isShellOp(cmd[at])) return -1;
  if (at > start && cmd[at] !== '<' && cmd[at] !== '>') return -1;
  at++;
  while (at < cmd.length && (isShellOp(cmd[at]) || isDigit(cmd[at]))) at++;
  return at;
}

export function operatorExpectsCommand(op) {
  if (!op || isDigit(op[0]) || op[0] === '<' || op[0] === '>' || op.startsWith('&>')) return false;
  return /[|;&()]/.test(op);
}

// Drop a redundant `zsh -lc "…"` launcher when the payload is wholly quoted.
export function shellDisplayCommand(command) {
  const m = String(command || '')
    .trim()
    .match(/^(\S+)((?:\s+-\S*)*?)\s+(--command|-[^-\s]*c[^\s]*)\s+(["'])([\s\S]*)\4$/);
  if (!m || !/^(sh|bash|zsh|dash|ksh|fish)$/.test(m[1].split('/').pop())) return String(command || '');
  return m[5];
}

function shellQuoteEnd(cmd, at) {
  const c = cmd[at];
  let end = at + 1;
  while (end < cmd.length) {
    if (cmd[end] === '\\' && c !== "'") {
      end = Math.min(end + 2, cmd.length);
      continue;
    }
    if (cmd[end] === c) {
      end++;
      break;
    }
    end++;
  }
  return end;
}

export function shellHtml(cmd) {
  let out = '';
  let at = 0;
  let expect = true;
  const span = (cls, a, b) => {
    out += `<span class="sh-${cls}">${escHtml(cmd.slice(a, b))}</span>`;
  };
  while (at < cmd.length) {
    const ws = at;
    while (at < cmd.length && (cmd[at] === ' ' || cmd[at] === '\t')) at++;
    out += escHtml(cmd.slice(ws, at));
    if (at >= cmd.length) break;
    const c = cmd[at];
    if (c === '#') {
      span('com', at, cmd.length);
      break;
    }
    if (c === '"' || c === "'" || c === '`') {
      const end = shellQuoteEnd(cmd, at);
      span('str', at, end);
      expect = false;
      at = end;
      continue;
    }
    if (c === '$') {
      let end = at + 1;
      if (cmd[end] === '{') {
        while (end < cmd.length && cmd[end] !== '}') end++;
        if (end < cmd.length) end++;
      } else {
        while (end < cmd.length && /[A-Za-z0-9_]/.test(cmd[end])) end++;
      }
      span('var', at, end);
      at = end;
      continue;
    }
    const opEnd = shellOperatorEnd(cmd, at);
    if (opEnd !== -1) {
      span('op', at, opEnd);
      if (operatorExpectsCommand(cmd.slice(at, opEnd))) expect = true;
      at = opEnd;
      continue;
    }
    let end = at + 1;
    while (end < cmd.length && !' \t"\'`'.includes(cmd[end]) && !isShellOp(cmd[end])) end++;
    const word = cmd.slice(at, end);
    if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(word)) {
      while (end < cmd.length && !' \t'.includes(cmd[end]) && !isShellOp(cmd[end])) {
        end = '"\'`'.includes(cmd[end]) ? shellQuoteEnd(cmd, end) : end + 1;
      }
      span('assign', at, end);
    } else if (SHELL_KEYWORDS.has(word)) {
      span('kw', at, end);
      expect = SHELL_COMMAND_KEYWORDS.has(word);
    } else if (expect) {
      span('exe', at, end);
      expect = SHELL_WRAPPERS.has(word);
    } else if (word.length > 1 && word[0] === '-') span('flag', at, end);
    else if (/^[.~/]/.test(word) || word.includes('/')) span('path', at, end);
    else if (/^\d+$/.test(word)) span('num', at, end);
    else out += escHtml(word);
    at = end;
  }
  return out;
}

// ---- shell_intent.zig port ----

export function shellSteps(src) {
  const steps = [];
  let at = 0;
  const blanks = () => {
    while (
      at < src.length &&
      (src[at] === ' ' || src[at] === '\t' || (src[at] === '\\' && src[at + 1] === '\n'))
    ) {
      at += src[at] === '\\' ? 2 : 1;
    }
  };
  const word = () => {
    let out = '';
    let any = false;
    while (at < src.length) {
      const c = src[at];
      if (' \t\n;|&<>()'.includes(c)) break;
      if (c === '$' || c === '`') return null;
      if (c === "'") {
        const end = src.indexOf("'", at + 1);
        if (end < 0) return null;
        out += src.slice(at + 1, end);
        at = end + 1;
      } else if (c === '"') {
        const end = src.indexOf('"', at + 1);
        if (end < 0) return null;
        const inner = src.slice(at + 1, end);
        if (/[$`\\]/.test(inner)) return null;
        out += inner;
        at = end + 1;
      } else if (c === '\\') {
        if (at + 1 >= src.length) return null;
        out += src[at + 1];
        at += 2;
      } else {
        out += c;
        at++;
      }
      any = true;
    }
    return any ? out : null;
  };

  while (at < src.length) {
    blanks();
    if (at >= src.length) break;
    const step = { words: [], redirect: null, heredoc: null, pipe: false, start: at, end: at };
    let delimiter = null;
    for (;;) {
      blanks();
      if (at >= src.length) break;
      const c = src[at];
      const rest = src.slice(at);
      if (c === '\n' || c === ';') {
        at++;
        break;
      }
      if (rest.startsWith('&&')) {
        at += 2;
        break;
      }
      if (c === '|') {
        if (rest.startsWith('||') || rest.startsWith('|&')) return null;
        at++;
        step.pipe = true;
        break;
      }
      if ('&`()'.includes(c)) return null;
      if (rest.startsWith('2>&1')) {
        at += 4;
        step.end = at;
        continue;
      }
      if (rest.startsWith('2>')) {
        at += 2;
        blanks();
        if (word() !== '/dev/null') return null;
        step.end = at;
        continue;
      }
      if (rest.startsWith('<<')) {
        at += 2;
        if (src[at] === '-') at++;
        blanks();
        delimiter = word();
        if (delimiter === null) return null;
        step.end = at;
        continue;
      }
      if (c === '<') return null;
      if (c === '>') {
        const append = rest.startsWith('>>');
        at += append ? 2 : 1;
        blanks();
        const target = word();
        if (target === null || step.redirect) return null;
        step.redirect = { path: target, append };
        step.end = at;
        continue;
      }
      const w = word();
      if (w === null) return null;
      step.words.push(w);
      step.end = at;
    }
    if (delimiter !== null) {
      if (at === 0 || src[at - 1] !== '\n') return null;
      let consumed = 0;
      let found = false;
      for (const line of src.slice(at).split('\n')) {
        if (line.trim() === delimiter) {
          step.heredoc = src.slice(at, at + consumed);
          at += consumed + line.length + 1;
          found = true;
          break;
        }
        consumed += line.length + 1;
      }
      if (!found) return null;
    }
    steps.push(step);
  }
  return steps;
}

export function sedLineRange(script) {
  const body = script.trim().replace(/p+$/, '');
  if (!body || /[\/;+!p]/.test(body)) return null;
  const parts = body.split(',');
  if (parts.length > 2 || !/^\d+$/.test(parts[0])) return null;
  if (parts.length === 1) return parts[0];
  if (parts[1] === '$') return parts[0] + '-';
  return /^\d+$/.test(parts[1]) ? parts[0] + '-' + parts[1] : null;
}

export function sedPrintsOnly(script) {
  let printed = false;
  for (let i = 0; i < script.length; i++) {
    const c = script[i];
    if (c === '/') {
      i++;
      while (i < script.length && script[i] !== '/') {
        if (script[i] === '\\') i++;
        i++;
      }
      if (i >= script.length) return false;
    } else if (c === 'p') {
      printed = true;
    } else if (!/[\d,$; +!]/.test(c)) {
      return false;
    }
  }
  return printed;
}

export function isShellFilter(step) {
  if (step.redirect || step.heredoc != null) return false;
  const w = step.words;
  const name = w[0].split('/').pop();
  let operands = 0;
  for (let i = 1; i < w.length; i++) {
    const a = w[i];
    if (a.length > 1 && a[0] === '-') {
      if (a.startsWith('-i') || a === '-f' || a.startsWith('--file') || a === '-o') return false;
      if (a.length === 2 && i + 1 < w.length && 'nceABCmkt'.includes(a[1])) i++;
      continue;
    }
    operands++;
  }
  if (['grep', 'rg', 'sed'].includes(name)) return operands <= 1;
  if (['head', 'tail', 'cat', 'nl', 'wc', 'sort', 'uniq', 'cut'].includes(name)) return operands === 0;
  return false;
}

export function pythonFileIntent(step) {
  const body = step.heredoc;
  if (body == null || step.words.slice(1).some(a => a !== '-' && !/^-[IuBEsS]+$/.test(a))) return null;
  const risky = [
    'subprocess', 'os.system', 'socket', 'urllib', 'requests', 'rmtree',
    'remove(', 'unlink(', 'rename(', 'replace(p', 'exec(', 'eval(', 'shutil', 'popen', 'chmod',
  ];
  for (const token of risky) if (body.includes(token)) return null;
  const writes = body.includes('.write(') || body.includes('write_text(');
  const reads = body.includes('.read()') || body.includes('read_text(') || body.includes('readlines(');
  if (!writes && !reads) return null;

  const looksLikePath = t => {
    if (!t || t.length > 300 || t[0] === '-' || /[ \n\t\\{%]/.test(t)) return false;
    const base = t.split('/').pop();
    const dot = base.lastIndexOf('.');
    return dot > 0 && dot + 1 < base.length && base.length - dot <= 9;
  };
  const paths = [];
  let i = 0;
  while (i < body.length) {
    const c = body[i];
    if (c === '#') {
      const nl = body.indexOf('\n', i);
      i = nl < 0 ? body.length : nl;
      continue;
    }
    if (c !== "'" && c !== '"') {
      i++;
      continue;
    }
    if (body[i + 1] === c && body[i + 2] === c) {
      const end = body.indexOf(c + c + c, i + 3);
      if (end < 0) return null;
      i = end + 3;
      continue;
    }
    const end = body.indexOf(c, i + 1);
    if (end < 0) return null;
    const literal = body.slice(i + 1, end);
    const before = body.slice(0, i).replace(/[ \t]+$/, '');
    const assigned = before.endsWith('=') && !before.endsWith('==');
    const firstArg = before.endsWith('(') && body[i - 1] !== 'f';
    if ((assigned || firstArg) && looksLikePath(literal) && !paths.includes(literal)) paths.push(literal);
    i = end + 1;
  }
  if (!paths.length) return null;
  return { kind: writes && reads ? 'edit' : writes ? 'write' : 'read', paths };
}

export function shellStepIntent(step) {
  const w = step.words;
  const name = w[0].split('/').pop();
  const digits = s => /^\d+$/.test(s);

  if (name === 'cat') {
    if (step.redirect) {
      if (w.length !== 1 || step.heredoc == null) return null;
      return { kind: step.redirect.append ? 'edit' : 'write', paths: [step.redirect.path] };
    }
    if (step.heredoc != null || w.slice(1).some(a => !a || a === '-')) return null;
    const files = w.slice(1).filter(a => a[0] !== '-');
    return files.length ? { kind: 'read', paths: files } : null;
  }
  if (step.redirect) return null;
  if (name === 'head' || name === 'tail') {
    if (step.heredoc != null) return null;
    const files = [];
    let lines = null;
    for (let i = 1; i < w.length; i++) {
      const a = w[i];
      if (a === '-n' || a === '-c') {
        i++;
        if (i >= w.length || !digits(w[i].replace(/^[+-]+/, ''))) return null;
        if (a === '-n') lines = w[i];
      } else if (a.length > 1 && a[0] === '-') {
        if (!digits(a.slice(1))) return null;
        lines = a.slice(1);
      } else {
        files.push(a);
      }
    }
    if (!files.length) return null;
    const n = lines && lines.replace(/^[+-]+/, '');
    const range = !lines ? null : name === 'head' ? '1-' + n : lines[0] === '+' ? n + '-' : 'last ' + n;
    return { kind: 'read', paths: files, range };
  }
  if (name === 'sed') {
    if (step.heredoc != null) return null;
    let inPlace = false;
    let quiet = false;
    let script = null;
    const files = [];
    for (let i = 1; i < w.length; i++) {
      const a = w[i];
      if (a === '-n') quiet = true;
      else if (a.startsWith('-i')) {
        inPlace = true;
        if (a.length === 2 && i + 1 < w.length && (w[i + 1] === '' || w[i + 1][0] === '.')) i++;
      } else if (a === '-E' || a === '-r') continue;
      else if (a === '-e') {
        i++;
        if (i >= w.length) return null;
        script = w[i];
      } else if (a.length > 1 && a[0] === '-') return null;
      else if (script === null) script = a;
      else files.push(a);
    }
    if (!files.length || script === null) return null;
    if (inPlace) return { kind: 'edit', paths: files };
    if (!quiet || !sedPrintsOnly(script)) return null;
    return { kind: 'read', paths: files, range: sedLineRange(script) };
  }
  if (name.startsWith('python')) return pythonFileIntent(step);
  return null;
}

export function describeShell(command) {
  const steps = shellSteps(command);
  if (!steps) return null;
  const actions = [];
  let dir = null;
  for (let i = 0; i < steps.length;) {
    let last = i;
    while (steps[last].pipe) {
      if (last + 1 >= steps.length) return null;
      last++;
    }
    const pipeline = steps.slice(i, last + 1);
    i = last + 1;
    const head = pipeline[0];
    const firstLine = t => t.split('\n')[0].trim();
    const whole = firstLine(command.slice(head.start, pipeline[pipeline.length - 1].end));
    if (!head.words.length) {
      if (head.redirect || head.heredoc != null || pipeline.length > 1) {
        actions.push({ kind: null, text: whole });
      }
      continue;
    }
    const name = head.words[0].split('/').pop();
    const plain = pipeline.length === 1 && !head.redirect && head.heredoc == null;
    if (plain && name === 'cd' && head.words.length === 2) {
      dir = head.words[1];
      continue;
    }
    if (plain && (name === 'echo' || name === 'printf')) continue;
    const found = shellStepIntent(head);
    const filtered = pipeline.slice(1).every(isShellFilter);
    if (found && (pipeline.length === 1 || (found.kind === 'read' && filtered))) {
      const paths = found.paths.map(raw =>
        dir && dir.startsWith('/') && raw && !raw.startsWith('/') && !raw.startsWith('~')
          ? dir.replace(/\/+$/, '') + '/' + raw
          : raw,
      );
      actions.push({
        kind: found.kind,
        paths,
        range: found.range || null,
        text: pipeline.length > 1 ? firstLine(command.slice(pipeline[1].start, pipeline[pipeline.length - 1].end)) : '',
      });
    } else {
      actions.push({ kind: null, text: whole });
    }
  }
  return actions;
}

export function shellFileIntent(command) {
  const actions = describeShell(command);
  if (!actions) return null;
  const paths = [];
  let reads = false;
  let writes = false;
  for (const a of actions) {
    if (!a.kind) return null;
    if (a.kind !== 'write') reads = true;
    if (a.kind !== 'read') writes = true;
    for (const p of a.paths) if (!paths.includes(p)) paths.push(p);
  }
  if (!paths.length) return null;
  return { kind: !writes ? 'read' : !reads ? 'write' : 'edit', paths };
}

export function shortenDisplayPath(path, cwd) {
  const root = cwd === '/' ? cwd : (cwd || '').replace(/\/+$/, '');
  if (root && path.startsWith(root)) {
    if (path.length === root.length) return '.';
    if (root === '/') return path.slice(1);
    if (path[root.length] === '/') return path.slice(root.length + 1);
  }
  return path.split('/').pop();
}

export function shellSummary(command, cwd) {
  const actions = describeShell(command);
  if (!actions) return null;
  const files = actions.filter(a => a.kind).length;
  if (!files) return null;
  const place = (p, range) => (p.startsWith('/') ? shortenDisplayPath(p, cwd) : p) + (range ? ':' + range : '');
  if (files === actions.length) {
    const seen = [];
    for (const a of actions) {
      for (const p of a.paths) {
        const item = place(p, a.range);
        if (!seen.includes(item)) seen.push(item);
      }
    }
    return seen.join(', ');
  }
  return actions
    .map(a =>
      !a.kind
        ? a.text
        : a.kind + ' ' + a.paths.map(p => place(p, a.range)).join(', ') + (a.text ? ' | ' + a.text : ''),
    )
    .join(' · ');
}

// ---- Tool display & inter-session / question helpers ----

export const lower = n => (n || '').toLowerCase();
const isReadTool = n => lower(n) === 'read' || n === 'read_file';
const isFileTool = n => isReadTool(n) || lower(n) === 'write' || n === 'write_file' || lower(n) === 'edit';
const isFileEditTool = n => ['edit', 'write_file', 'Edit', 'Write', 'MultiEdit', 'NotebookEdit'].includes(n);

export function toolDisplayName(name) {
  const n = lower(name);
  if (n === 'sleep') return 'Sleep';
  if (isReadTool(name)) return 'Read';
  if (n === 'write' || name === 'write_file') return 'Write';
  const names = {
    edit: 'Edit',
    bash: 'Bash',
    grep: 'Grep',
    glob: 'Glob',
    fetch: 'Fetch',
    webfetch: 'Fetch',
    websearch: 'Search',
    task: 'Task',
  };
  if (names[n]) return names[n];
  const bare = (name || '').replace(/^mcp__marlin__|^mcp_marlin_|^MCP marlin\//, '');
  if (bare === 'task') return 'Task';
  if (bare === 'task_batch') return 'Tasks';
  if (name === 'plan_update') return 'Plan';
  return name;
}

function extractDisplayArg(name, a, cwd) {
  if (!a || typeof a !== 'object') return null;
  const str = v => (typeof v === 'string' ? v : null);
  const path = v => (v === null ? null : { value: v.startsWith('/') ? shortenDisplayPath(v, cwd) : v, isPath: true });
  const n = lower(name);
  if (isFileTool(name) || isFileEditTool(name)) {
    return path(str(a.path) ?? str(a.file_path) ?? str(a.filePath) ?? str(a.notebook_path));
  }
  const plain = v => (v === null ? null : { value: v, isPath: false });
  if (n === 'bash') return plain(str(a.command));
  if (n === 'grep' || n === 'glob') return plain(str(a.pattern));
  if (n === 'fetch' || n === 'webfetch') return plain(str(a.url));
  if (n === 'websearch') return plain(str(a.query));
  if (n === 'task') return plain(str(a.description) ?? str(a.prompt));
  if (name === 'plan_update') return plain(str(a.explanation));
  for (const [key, isPath] of [
    ['path', true],
    ['file_path', true],
    ['command', false],
    ['pattern', false],
    ['url', false],
    ['query', false],
    ['description', false],
    ['prompt', false],
  ]) {
    const v = str(a[key]);
    if (v !== null) return isPath ? path(v) : plain(v);
  }
  return null;
}

export function toolDisplayArg(name, argsJson, cwd) {
  let a;
  try {
    a = JSON.parse(argsJson || '{}');
  } catch {
    return null;
  }
  const direct = extractDisplayArg(name, a, cwd);
  if (direct !== null) return direct;
  if (a && a.input && typeof a.input === 'object') return extractDisplayArg(name, a.input, cwd);
  return null;
}

export function marlinTool(name) {
  const bare = (name || '').replace(/^mcp__marlin__|^mcp_marlin_|^MCP marlin\//, '');
  return (
    {
      sessions: 'list',
      read_session: 'read',
      message_session: 'message',
      wait_for_session: 'wait',
      show_image: 'show_image',
    }[bare] || null
  );
}

export function marlinToolLine(name, argsJson, done, sessionsCache = []) {
  const tool = marlinTool(name);
  if (!tool) return null;
  const verb = {
    list: done ? 'Listed sessions' : 'Listing sessions',
    read: done ? 'Read session' : 'Reading session',
    message: 'Message to',
    wait: done ? 'Waited on' : 'Waiting on',
    show_image: done ? 'Showed' : 'Showing',
  }[tool];
  let root = {};
  try {
    root = JSON.parse(argsJson || '{}') || {};
  } catch {}
  let a = root;
  if (root.arguments && typeof root.arguments === 'object') a = root.arguments;
  else if (typeof root.arguments === 'string') {
    try {
      a = JSON.parse(root.arguments) || {};
    } catch {}
  } else if (root.input && typeof root.input === 'object') {
    a = root.input;
  }
  if (tool === 'show_image') {
    const p = typeof a.path === 'string' ? a.path : typeof root.path === 'string' ? root.path : '';
    return { tool, verb, target: p ? p.split('/').pop() : '', note: '', text: '' };
  }
  const query = tool !== 'list' && typeof a.handle === 'string' ? a.handle : '';
  const text = typeof a.text === 'string' ? a.text : '';
  const note = text.split('\n', 1)[0].trim();
  if (!query) return { tool, verb, target: '', note, text };
  const q = query.toLowerCase();
  const s = q.length >= 4 && sessionsCache.find(x => (x.handle || '').startsWith(q));
  if (!s) return { tool, verb, target: query, note, text };
  let len = 8;
  for (const o of sessionsCache) {
    if (o === s || !o.handle) continue;
    let common = 0;
    while (common < o.handle.length && o.handle[common] === s.handle[common]) common++;
    if (common >= len) len = common + 1;
  }
  return { tool, verb, target: (s.title || '(untitled)') + ' · ' + s.handle.slice(0, len), note, text };
}

export function isAskUserTool(name) {
  return (
    name === 'ask_user' ||
    name === 'mcp__marlin__ask_user' ||
    name === 'mcp_marlin_ask_user' ||
    name === 'MCP marlin/ask_user'
  );
}

export function questionArgs(argsJson) {
  let a;
  try {
    a = JSON.parse(argsJson || '{}');
  } catch {
    return { question: '', options: [] };
  }
  if (a && typeof a.question !== 'string') {
    if (a.arguments && typeof a.arguments === 'object') a = a.arguments;
    else if (a.input && typeof a.input === 'object') a = a.input;
  }
  return {
    question: typeof a.question === 'string' ? a.question : '',
    options: Array.isArray(a.options) ? a.options.filter(o => typeof o === 'string') : [],
  };
}

export function questionAnswerText(body) {
  const t = (body || '').trim();
  if (t === 'null') return '';
  if (!t.startsWith('{')) return t;
  try {
    const r = JSON.parse(t);
    if (!Array.isArray(r.content)) return t;
    const text = r.content
      .filter(c => c && typeof c.text === 'string')
      .map(c => c.text)
      .join('\n')
      .trim();
    return text || t;
  } catch {
    return t;
  }
}

export const REHYDRATION_PREFIX = '[rehydrated after compaction]';

export function rehydrationNote(text) {
  const first = (text || '').slice(REHYDRATION_PREFIX.length).trimStart().split('\n', 1)[0];
  const path = first.replace(/:\s*$/, '').trim();
  return path ? 'rehydrated ' + path : 'rehydrated file context';
}

export function isCompactionStatusNote(text) {
  return (
    text.startsWith('context compacted automatically') ||
    text.startsWith('context compacted by /compact')
  );
}

export function clippedNote(text) {
  return text.length <= 480 ? text : text.slice(0, 480) + ' …';
}
