// Wire protocol helpers, session sorting, slash-command parsing, and formatters.
// Pure ES module — zero DOM dependencies so every edge case is unit-tested.

// u64 session/block/queue ids exceed Number.MAX_SAFE_INTEGER (2^53 - 1).
// Quote them in the raw JSON before JSON.parse so precision is never lost.
export function quoteBigIntIds(raw) {
  return String(raw).replace(/"(sid|parent_sid|session_id|id)":(\d{12,})/g, '"$1":"$2"');
}

export function parseDaemonJson(raw) {
  return JSON.parse(quoteBigIntIds(raw));
}

// Keys whose values are serialized as unquoted JSON integers (u64 on the wire).
const RAW_INT_KEYS = new Set(['sid', 'id', 'request_id', 'page_id', 'expire_before_ms']);

function encodeInt(key, value) {
  const s = String(value);
  if (!/^\d+$/.test(s)) throw new RangeError(`invalid integer field ${key}: ${s}`);
  return s;
}

function encodeObject(obj) {
  const parts = [];
  for (const [k, v] of Object.entries(obj)) {
    if (v === undefined) continue;
    const key = JSON.stringify(k);
    if (RAW_INT_KEYS.has(k) && v !== null) {
      parts.push(`${key}:${encodeInt(k, v)}`);
    } else if (v !== null && typeof v === 'object' && !Array.isArray(v)) {
      parts.push(`${key}:${encodeObject(v)}`);
    } else {
      parts.push(`${key}:${JSON.stringify(v)}`);
    }
  }
  return `{${parts.join(',')}}`;
}

// Serialize one ClientMsg (`{ [variant]: payload }`) with safe u64 integer fields.
export function encodeClientMsg(variant, payload = {}) {
  if (!variant || typeof variant !== 'string') throw new TypeError('variant must be a non-empty string');
  return `{${JSON.stringify(variant)}:${encodeObject(payload)}}`;
}

// "claudecode/claude-opus-5-5" -> "opus-5.5": last path segment, no "claude-"
// prefix, trailing "-N-M" version formatted as "-N.M".
export function shortModel(model) {
  return (model || '')
    .split('/')
    .pop()
    .replace(/^claude-/, '')
    .replace(/-(\d+)-(\d+)$/, '-$1.$2');
}

export function displayCwd(cwd, homeDir = '') {
  if (!cwd) return '';
  if (homeDir && (cwd === homeDir || cwd.startsWith(homeDir + '/'))) {
    return '~' + cwd.slice(homeDir.length);
  }
  return cwd;
}

// A shell session is where its shell is (`cd` moves it).
export function sessionCwd(session) {
  if (!session) return '';
  return Number(session.shell_id) && session.shell_cwd ? session.shell_cwd : (session.cwd || '');
}

// Sessions that finished while you looked elsewhere wear ✓ until opened;
// a durable idle/done state alone must not check every old session.
export function sessionMark(session, unreadDone = new Set()) {
  if (session.pause && session.pause !== 'none') return ['‖', 'paused'];
  if (Number(session.shell_id)) return ['$', 'shell'];
  if (session.state === 'running') return ['●', 'running'];
  if (session.state === 'awaiting_approval') return ['!', 'approval'];
  if (session.state === 'err') return ['×', 'err'];
  if (unreadDone.has(String(session.sid))) return ['✓', 'done'];
  return ['·', 'idle'];
}

// Insert or update `changed` in `list` preserving daemon ordering:
// roots descending by (created_at, sid); children grouped right after their
// parent ascending by (created_at, sid).
export function upsertSession(list, changed) {
  const next = list.slice();
  const idx = next.findIndex(s => String(s.sid) === String(changed.sid));
  if (idx >= 0) {
    next[idx] = changed;
    return next;
  }
  if (changed.parent_sid) {
    const parent = next.findIndex(s => String(s.sid) === String(changed.parent_sid));
    let at = parent >= 0 ? parent + 1 : next.length;
    while (at < next.length && next[at].parent_sid) {
      const sibling = next[at];
      if (
        changed.created_at < sibling.created_at ||
        (changed.created_at === sibling.created_at && BigInt(changed.sid) < BigInt(sibling.sid))
      ) {
        break;
      }
      at++;
    }
    next.splice(at, 0, changed);
    return next;
  }
  let at = next.length;
  for (let j = 0; j < next.length; j++) {
    if (next[j].parent_sid) continue;
    if (
      changed.created_at > next[j].created_at ||
      (changed.created_at === next[j].created_at && BigInt(changed.sid) > BigInt(next[j].sid))
    ) {
      at = j;
      break;
    }
  }
  next.splice(at, 0, changed);
  return next;
}

export function shellExitLabel(v) {
  if (v.lost) {
    return v.command
      ? 'ended when Marlin stopped · ' + v.command + ' was running'
      : 'ended when Marlin stopped';
  }
  if (v.signal != null) return 'ended by signal ' + v.signal;
  if (v.exit_code != null) return 'exited ' + v.exit_code;
  return 'exited';
}

export function formatAutocompact(tokens) {
  const n = Number(tokens) || 0;
  if (n === 0) return 'off';
  if (n % 1000000 === 0) return `${n / 1000000}m`;
  if (n % 1000 === 0) return `${n / 1000}k`;
  return String(n);
}

export function formatRuntime(ms) {
  const n = Number(ms) || 0;
  if (n === 0) return 'off';
  if (n % 3600000 === 0) return `${n / 3600000}h`;
  if (n % 60000 === 0) return `${n / 60000}m`;
  return `${Math.round(n / 1000)}s`;
}

export const SLASH_COMMANDS = Object.freeze([
  { name: '/model', usage: ' [name]', desc: 'switch model or open the picker' },
  { name: '/sandbox', usage: ' [on|off]', desc: 'toggle the shell sandbox' },
  { name: '/permissions', usage: ' [full|default]', desc: 'full access or default approvals' },
  { name: '/compact', usage: '', desc: 'compact the current context' },
  { name: '/autocompact', usage: ' [300k|off|default]', desc: 'when Claude Code compacts this session' },
  { name: '/runtime', usage: ' [12h|off|default]', desc: 'show or change this session’s guest runtime limit' },
  { name: '/plan', usage: ' [task|off|clear]', desc: 'enter Plan mode or manage its execution todo' },
  { name: '/rename', usage: ' <title>', desc: 'rename this session' },
  { name: '/archive', usage: '', desc: 'archive this session' },
  { name: '/new', usage: '', desc: 'start a new session' },
  { name: '/interrupt', usage: '', desc: 'interrupt the running turn' },
  { name: '/reboot', usage: ' [--build]', desc: 'restart Marlin; --build rebuilds it first' },
]);

export function slashMatches(value) {
  if (!value || !value.startsWith('/') || value.includes(' ')) return [];
  return SLASH_COMMANDS.filter(c => c.name.startsWith(value));
}

export function parseSlashCommand(raw) {
  const trimmed = (raw || '').trim();
  const space = trimmed.indexOf(' ');
  return {
    cmd: space < 0 ? trimmed : trimmed.slice(0, space),
    arg: space < 0 ? '' : trimmed.slice(space + 1).trim(),
  };
}
