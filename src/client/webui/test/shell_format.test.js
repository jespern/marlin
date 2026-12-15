import test from 'node:test';
import assert from 'node:assert/strict';
import {
  clippedNote,
  describeShell,
  isAskUserTool,
  isCompactionStatusNote,
  marlinTool,
  marlinToolLine,
  questionAnswerText,
  questionArgs,
  rehydrationNote,
  sedLineRange,
  sedPrintsOnly,
  shellDisplayCommand,
  shellFileIntent,
  shellHtml,
  shellSummary,
  shortenDisplayPath,
  toolDisplayArg,
  toolDisplayName,
} from '../shell_format.js';

test('shellDisplayCommand strips redundant shell -lc wrappers', () => {
  assert.equal(shellDisplayCommand('/bin/zsh -lc "git status"'), 'git status');
  assert.equal(shellDisplayCommand("bash -c 'ls -la'"), 'ls -la');
  assert.equal(shellDisplayCommand('python3 -c "print(1)"'), 'python3 -c "print(1)"');
});

test('shellHtml highlights executables, wrappers, flags, paths, vars, operators, strings, and comments safely', () => {
  const html = shellHtml('FOO=1 sudo rg --line-number "x<y" src/main.zig | head -n 5 # note');
  assert.match(html, /<span class="sh-assign">FOO=1<\/span>/);
  assert.match(html, /<span class="sh-exe">sudo<\/span>/);
  assert.match(html, /<span class="sh-exe">rg<\/span>/);
  assert.match(html, /<span class="sh-flag">--line-number<\/span>/);
  assert.match(html, /<span class="sh-str">&quot;x&lt;y&quot;<\/span>/);
  assert.match(html, /<span class="sh-path">src\/main\.zig<\/span>/);
  assert.match(html, /<span class="sh-op">\|<\/span>/);
  assert.match(html, /<span class="sh-exe">head<\/span>/);
  assert.match(html, /<span class="sh-num">5<\/span>/);
  assert.match(html, /<span class="sh-com"># note<\/span>/);
});

test('shellHtml separates assignments from variable references and paths', () => {
  const html = shellHtml('DIR="/tmp/my work" zig build; export CACHE=/tmp/cache; echo $DIR ./a=b');
  assert.match(html, /<span class="sh-assign">DIR=&quot;\/tmp\/my work&quot;<\/span>/);
  assert.match(html, /<span class="sh-exe">zig<\/span>/);
  assert.match(html, /<span class="sh-assign">CACHE=\/tmp\/cache<\/span>/);
  assert.match(html, /<span class="sh-var">\$DIR<\/span>/);
  assert.match(html, /<span class="sh-path">\.\/a=b<\/span>/);
});

test('shellFileIntent and shellSummary classify cat/head/tail/sed/python heredoc file operations', () => {
  assert.deepEqual(shellFileIntent('cat src/a.zig src/b.zig'), { kind: 'read', paths: ['src/a.zig', 'src/b.zig'] });
  assert.equal(shellSummary('head -n 40 /repo/src/a.zig', '/repo'), 'src/a.zig:1-40');
  assert.equal(shellSummary('tail -n +20 /repo/src/a.zig', '/repo'), 'src/a.zig:20-');
  assert.equal(shellSummary("sed -n '10,30p' /repo/src/a.zig", '/repo'), 'src/a.zig:10-30');
  assert.deepEqual(shellFileIntent("sed -i '' 's/a/b/' src/a.zig"), { kind: 'edit', paths: ['src/a.zig'] });
  assert.deepEqual(shellFileIntent("cat <<'EOF' > out.txt\nhello\nEOF\n"), { kind: 'write', paths: ['out.txt'] });
  assert.deepEqual(shellFileIntent("cat <<'EOF' >> out.txt\nmore\nEOF\n"), { kind: 'edit', paths: ['out.txt'] });

  // Piped read through safe filter stays a read.
  assert.deepEqual(shellFileIntent('cat src/a.zig | grep foo | head -n 5'), { kind: 'read', paths: ['src/a.zig'] });
  // Mixed read + arbitrary command returns null for shellFileIntent but non-null for shellSummary.
  assert.equal(shellFileIntent('cat src/a.zig && zig build test'), null);
  assert.equal(shellSummary('cat src/a.zig && zig build test', ''), 'read src/a.zig · zig build test');

  // Safe python heredoc edit vs risky python heredoc.
  const safePy = "python3 - <<'PY'\np = 'src/a.zig'\nt = open(p).read()\nopen(p, 'w').write(t)\nPY\n";
  assert.deepEqual(shellFileIntent(safePy), { kind: 'edit', paths: ['src/a.zig'] });
  const riskyPy = "python3 - <<'PY'\nimport subprocess\np = 'src/a.zig'\nopen(p).read()\nPY\n";
  assert.equal(shellFileIntent(riskyPy), null);

  // Unknown syntax (subshell / ||) returns null.
  assert.equal(describeShell('cat $(foo)'), null);
  assert.equal(describeShell('a || b'), null);
});

test('sed helpers accept print-only scripts and reject writes/edits', () => {
  assert.equal(sedPrintsOnly('10,20p'), true);
  assert.equal(sedPrintsOnly('/foo/p'), true);
  assert.equal(sedPrintsOnly('1w /tmp/out'), false);
  assert.equal(sedLineRange('10,20p'), '10-20');
  assert.equal(sedLineRange('40,$p'), '40-');
  assert.equal(sedLineRange('5p'), '5');
  assert.equal(sedLineRange('/foo/p'), null);
});

test('tool display helpers shorten paths and format arguments across tool dialects', () => {
  assert.equal(toolDisplayName('read_file'), 'Read');
  assert.equal(toolDisplayName('write_file'), 'Write');
  assert.equal(toolDisplayName('mcp__marlin__task_batch'), 'Tasks');
  assert.equal(toolDisplayName('plan_update'), 'Plan');

  assert.equal(shortenDisplayPath('/repo/src/main.zig', '/repo'), 'src/main.zig');
  assert.equal(shortenDisplayPath('/repo', '/repo'), '.');
  assert.equal(shortenDisplayPath('/other/dir/file.txt', '/repo'), 'file.txt');

  assert.deepEqual(toolDisplayArg('Edit', '{"file_path":"/repo/src/a.zig"}', '/repo'), {
    value: 'src/a.zig',
    isPath: true,
  });
  assert.deepEqual(toolDisplayArg('Bash', '{"command":"zig build test"}', '/repo'), {
    value: 'zig build test',
    isPath: false,
  });
  assert.deepEqual(
    toolDisplayArg(
      'mcp_marlin_task',
      '{"title":"Run mcp_marlin_task","input":{"prompt":"Inspect the test failure"}}',
      '/repo',
    ),
    { value: 'Inspect the test failure', isPath: false },
  );
  assert.equal(toolDisplayArg('Bash', '{bad json', '/repo'), null);
});

test('marlinToolLine resolves shortest unique handle prefix and nested Codex MCP arguments', () => {
  assert.equal(marlinTool('mcp__marlin__message_session'), 'message');
  assert.equal(marlinTool('mcp_marlin_show_image'), 'show_image');
  assert.equal(marlinTool('MCP marlin/show_image'), 'show_image');
  assert.equal(toolDisplayName('mcp_marlin_task_batch'), 'Tasks');
  const sessions = [
    { handle: 'abcdef123456', title: 'alpha' },
    { handle: 'abcdef129999', title: 'beta' },
  ];
  const line = marlinToolLine(
    'mcp__marlin__message_session',
    JSON.stringify({ arguments: { handle: 'abcdef123', text: 'first line\nsecond line' } }),
    false,
    sessions,
  );
  // First 8 chars collide ('abcdef12'), so 9 chars are shown.
  assert.equal(line.verb, 'Message to');
  assert.equal(line.target, 'alpha · abcdef123');
  assert.equal(line.note, 'first line');
  assert.equal(line.text, 'first line\nsecond line');

  const agyRead = marlinToolLine(
    'mcp_marlin_read_session',
    JSON.stringify({ title: 'Run mcp_marlin_read_session', input: { handle: 'abcdef129', last: 8 } }),
    true,
    sessions,
  );
  assert.equal(agyRead.verb, 'Read session');
  assert.equal(agyRead.target, 'beta · abcdef129');

  const img = marlinToolLine('mcp__marlin__show_image', '{"path":"/tmp/plot.png"}', true, sessions);
  assert.equal(img.verb, 'Showed');
  assert.equal(img.target, 'plot.png');
  const agyImg = marlinToolLine(
    'mcp_marlin_show_image',
    '{"title":"Run mcp_marlin_show_image","input":{"path":"/tmp/plot.png"}}',
    true,
    sessions,
  );
  assert.equal(agyImg.verb, 'Showed');
  assert.equal(agyImg.target, 'plot.png');
});

test('question and note helpers parse Codex MCP wrappers and rehydration headers', () => {
  assert.equal(isAskUserTool('mcp__marlin__ask_user'), true);
  assert.equal(isAskUserTool('mcp_marlin_ask_user'), true);
  assert.equal(isAskUserTool('bash'), false);

  assert.deepEqual(
    questionArgs('{"arguments":{"question":"Which?","options":["A","B",42]}}'),
    { question: 'Which?', options: ['A', 'B'] },
  );
  assert.deepEqual(
    questionArgs('{"title":"Run mcp_marlin_ask_user","input":{"question":"Which one?","options":["A","B"]}}'),
    { question: 'Which one?', options: ['A', 'B'] },
  );
  assert.equal(questionAnswerText('{"content":[{"text":"Option A"}]}'), 'Option A');
  assert.equal(questionAnswerText('null'), '');
  assert.equal(questionAnswerText('plain answer'), 'plain answer');

  assert.equal(rehydrationNote('[rehydrated after compaction] src/main.zig:\n...'), 'rehydrated src/main.zig');
  assert.equal(rehydrationNote('[rehydrated after compaction]'), 'rehydrated file context');
  assert.equal(isCompactionStatusNote('context compacted by /compact'), true);
  assert.equal(isCompactionStatusNote('other note'), false);
  assert.equal(clippedNote('x'.repeat(500)).length, 482);
});
