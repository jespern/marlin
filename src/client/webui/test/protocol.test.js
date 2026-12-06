import test from 'node:test';
import assert from 'node:assert/strict';
import {
  displayCwd,
  encodeClientMsg,
  formatAutocompact,
  formatRuntime,
  parseDaemonJson,
  parseSlashCommand,
  quoteBigIntIds,
  sessionCwd,
  sessionMark,
  shellExitLabel,
  shortModel,
  slashMatches,
  upsertSession,
} from '../protocol.js';

test('parseDaemonJson preserves u64 ids above Number.MAX_SAFE_INTEGER as exact strings', () => {
  const raw = '{"blk":{"sid":1874397504305914847,"b":{"id":1874397504305914899,"seq":7}}}';
  const parsed = parseDaemonJson(raw);
  assert.equal(parsed.blk.sid, '1874397504305914847');
  assert.equal(parsed.blk.b.id, '1874397504305914899');
  assert.equal(parsed.blk.b.seq, 7);
});

test('quoteBigIntIds quotes parent_sid and session_id >= 12 digits without touching short ids', () => {
  const raw = '{"sid":42,"parent_sid":1234567890123456789,"session_id":999999999999}';
  const parsed = parseDaemonJson(raw);
  assert.equal(parsed.sid, 42);
  assert.equal(parsed.parent_sid, '1234567890123456789');
  assert.equal(parsed.session_id, '999999999999');
});

test('encodeClientMsg emits u64 ids unquoted and escapes strings safely', () => {
  const wire = encodeClientMsg('input', {
    sid: '1874397504305914847',
    text: 'hello "world"\nline 2',
    request_id: 99,
    attachments: [{ name: 'a.jpg', mime: 'image/jpeg', data_base64: 'AA==' }],
  });
  assert.match(wire, /"sid":1874397504305914847/);
  assert.match(wire, /"request_id":99/);
  assert.doesNotMatch(wire, /"sid":"1874397504305914847"/);
  const roundtrip = parseDaemonJson(wire);
  assert.equal(roundtrip.input.sid, '1874397504305914847');
  assert.equal(roundtrip.input.text, 'hello "world"\nline 2');
  assert.equal(roundtrip.input.attachments.length, 1);
});

test('encodeClientMsg emits sid unquoted for autocompact and runtime too', () => {
  const a = encodeClientMsg('session_autocompact', { sid: '1874397504305914847', value: '300k' });
  const r = encodeClientMsg('session_runtime', { sid: '1874397504305914847', value: null });
  assert.equal(a, '{"session_autocompact":{"sid":1874397504305914847,"value":"300k"}}');
  assert.equal(r, '{"session_runtime":{"sid":1874397504305914847,"value":null}}');
});

test('encodeClientMsg rejects non-numeric integer fields to prevent JSON injection', () => {
  assert.throws(() => encodeClientMsg('input', { sid: '1},"evil":1,"x":{"a":1', text: 'hi' }), RangeError);
  assert.throws(() => encodeClientMsg('unqueue', { sid: 1, id: '-5', request_id: 1 }), RangeError);
  assert.throws(() => encodeClientMsg('', {}), TypeError);
});

test('shortModel formats vendor prefixes and Claude hyphenated version numbers', () => {
  assert.equal(shortModel('claudecode/claude-opus-4-6'), 'opus-4.6');
  assert.equal(shortModel('openrouter/anthropic/claude-sonnet-4.5'), 'sonnet-4.5');
  assert.equal(shortModel('codex/gpt-5.4'), 'gpt-5.4');
  assert.equal(shortModel(''), '');
});

test('displayCwd abbreviates homeDir prefix and sessionCwd prefers live shell_cwd', () => {
  assert.equal(displayCwd('/Users/jespern/Work/marlin', '/Users/jespern'), '~/Work/marlin');
  assert.equal(displayCwd('/Users/jespern', '/Users/jespern'), '~');
  assert.equal(displayCwd('/Users/jespern2/foo', '/Users/jespern'), '/Users/jespern2/foo');
  assert.equal(displayCwd('/tmp', ''), '/tmp');
  assert.equal(sessionCwd({ cwd: '/a', shell_id: 5, shell_cwd: '/b' }), '/b');
  assert.equal(sessionCwd({ cwd: '/a', shell_id: 0, shell_cwd: '/b' }), '/a');
});

test('sessionMark prioritizes pause > shell > running > approval > err > unreadDone > idle', () => {
  const unread = new Set(['10']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'idle', pause: 'user' }, unread), ['‖', 'paused']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'idle', shell_id: 2 }, unread), ['$', 'shell']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'running' }, unread), ['●', 'running']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'awaiting_approval' }, unread), ['!', 'approval']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'err' }, unread), ['×', 'err']);
  assert.deepEqual(sessionMark({ sid: '10', state: 'idle' }, unread), ['✓', 'done']);
  assert.deepEqual(sessionMark({ sid: '11', state: 'idle' }, unread), ['·', 'idle']);
});

test('upsertSession orders roots descending and groups children ascending under their parent', () => {
  let list = [];
  list = upsertSession(list, { sid: '100', created_at: 1000, title: 'older' });
  list = upsertSession(list, { sid: '200', created_at: 2000, title: 'newer' });
  list = upsertSession(list, { sid: '201', created_at: 2000, title: 'newer-tie' });
  assert.deepEqual(list.map(s => s.sid), ['201', '200', '100']);

  // Children attach right after their parent in ascending order.
  list = upsertSession(list, { sid: '2002', parent_sid: '200', created_at: 2050 });
  list = upsertSession(list, { sid: '2001', parent_sid: '200', created_at: 2020 });
  assert.deepEqual(list.map(s => s.sid), ['201', '200', '2001', '2002', '100']);

  // Updating an existing session replaces it in place.
  list = upsertSession(list, { sid: '200', created_at: 2000, title: 'renamed' });
  assert.equal(list[1].title, 'renamed');
  assert.equal(list.length, 5);
});

test('formatters and slash command helpers cover all formats and prefixes', () => {
  assert.equal(formatAutocompact(0), 'off');
  assert.equal(formatAutocompact(300000), '300k');
  assert.equal(formatAutocompact(1000000), '1m');
  assert.equal(formatAutocompact(12345), '12345');

  assert.equal(formatRuntime(0), 'off');
  assert.equal(formatRuntime(4 * 3600000), '4h');
  assert.equal(formatRuntime(15 * 60000), '15m');
  assert.equal(formatRuntime(45000), '45s');

  assert.equal(shellExitLabel({ lost: true, command: 'vim' }), 'ended when Marlin stopped · vim was running');
  assert.equal(shellExitLabel({ lost: true }), 'ended when Marlin stopped');
  assert.equal(shellExitLabel({ signal: 15 }), 'ended by signal 15');
  assert.equal(shellExitLabel({ exit_code: 0 }), 'exited 0');
  assert.equal(shellExitLabel({}), 'exited');

  assert.deepEqual(slashMatches('/re').map(c => c.name), ['/rename', '/reboot']);
  assert.deepEqual(slashMatches('/rename foo'), []);
  assert.deepEqual(slashMatches('hello'), []);
  assert.deepEqual(parseSlashCommand('  /model   codex/default  '), { cmd: '/model', arg: 'codex/default' });
  assert.deepEqual(parseSlashCommand('/compact'), { cmd: '/compact', arg: '' });
});
