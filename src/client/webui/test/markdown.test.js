import test from 'node:test';
import assert from 'node:assert/strict';
import { autolink, diffHtml, escHtml, inlineMd, isDiff, renderMd } from '../markdown.js';

test('escHtml escapes all HTML control characters', () => {
  assert.equal(escHtml('<script>"a&b"</script>'), '&lt;script&gt;&quot;a&amp;b&quot;&lt;/script&gt;');
});

test('inlineMd protects code spans from emphasis and link formatting', () => {
  const html = inlineMd('Use `foo*bar*baz` and `[a](https://x.test)` with **bold** and *italics* and ~~strike~~');
  assert.match(html, /<code>foo\*bar\*baz<\/code>/);
  assert.match(html, /<code>\[a\]\(https:\/\/x\.test\)<\/code>/);
  assert.match(html, /<strong>bold<\/strong>/);
  assert.match(html, /<em>italics<\/em>/);
  assert.match(html, /<del>strike<\/del>/);
});

test('inlineMd renders http(s) links safely and turns file paths into non-executable spans', () => {
  const web = inlineMd('See [Marlin]( https://marlin.wtf ) and [spec](<https://example.com/a>)');
  assert.match(web, /<a href="https:\/\/marlin\.wtf" target="_blank" rel="noopener noreferrer">Marlin<\/a>/);
  assert.match(web, /<a href="https:\/\/example\.com\/a" target="_blank" rel="noopener noreferrer">spec<\/a>/);

  const file = inlineMd('Edit [web.zig](/Users/jespern/Work/marlin/src/client/web.zig:42)');
  assert.match(file, /<span class="mdlink" title="\/Users\/jespern\/Work\/marlin\/src\/client\/web\.zig:42">web\.zig<\/span>/);
  assert.doesNotMatch(file, /<a /);
});

test('inlineMd and renderMd block XSS, attribute breakouts, and javascript: URLs', () => {
  const payloads = [
    '<script>alert(1)</script>',
    '<img src=x onerror=alert(1)>',
    '[click](javascript:alert(1))',
    '[click](data:text/html,<script>alert(1)</script>)',
    '[x](https://x.test/" onmouseover="alert(1))',
    'https://x.test/" onclick="alert(1)',
    '[x](**a**https://a/style=color:red/onclick=x)',
    '[x](`a`https://a/onanimationstart=alert(1))',
    '[x](~~a~~https://a/onmouseover=alert(1))',
    '\u0000L0\u0000[x](https://x.test)',
  ];
  for (const p of payloads) {
    const out = renderMd(p);
    assert.doesNotMatch(out, /<script/i, `raw script tag leaked for ${p}`);
    assert.doesNotMatch(out, /<img/i, `raw img tag leaked for ${p}`);
    assert.doesNotMatch(out, /href="javascript:/i, `javascript href leaked for ${p}`);
    assert.doesNotMatch(out, /href="data:/i, `data href leaked for ${p}`);
    assert.doesNotMatch(out, /<[^>]*\son(?:error|click|mouseover|animationstart)=/i, `event handler attribute leaked for ${p}`);
    // Ensure autolink never injected an <a href= inside another tag's attribute.
    assert.doesNotMatch(out, /title="[^"]*<a\b/i, `nested anchor inside title attribute for ${p}`);
  }
});

test('autolink trims trailing sentence punctuation and unbalanced closing parens', () => {
  assert.equal(
    autolink('Check (https://example.com/a_(b)).'),
    'Check (<a href="https://example.com/a_(b)" target="_blank" rel="noopener noreferrer">https://example.com/a_(b)</a>).',
  );
  // Existing <code> and <a> tags are never double-linked.
  assert.equal(autolink('<code>https://example.com</code>'), '<code>https://example.com</code>');
});

test('renderMd handles headings, lists, blockquotes, hr, tables, code fences, and diffs', () => {
  const md = [
    '# Title',
    '## Sub',
    'Paragraph line 1',
    'Paragraph line 2',
    '',
    '> quoted note',
    '---',
    '- one',
    '- two',
    '1. first',
    '2. second',
    '',
    '| Col A | Col B |',
    '| --- | --- |',
    '| a | `b` |',
    '',
    '```js',
    'const x = 1 < 2;',
    '```',
  ].join('\n');
  const html = renderMd(md);
  assert.match(html, /<h1>Title<\/h1>/);
  assert.match(html, /<h2>Sub<\/h2>/);
  assert.match(html, /<p>Paragraph line 1<br>Paragraph line 2<\/p>/);
  assert.match(html, /<blockquote>quoted note<\/blockquote>/);
  assert.match(html, /<hr>/);
  assert.match(html, /<ul><li>one<\/li><li>two<\/li><\/ul>/);
  assert.match(html, /<ol><li>first<\/li><li>second<\/li><\/ol>/);
  assert.match(html, /<table><tr><th>Col A<\/th><th>Col B<\/th><\/tr><tr><td>a<\/td><td><code>b<\/code><\/td><\/tr><\/table>/);
  assert.match(html, /<pre><code>const x = 1 &lt; 2;<\/code><\/pre>/);
});

test('renderMd flushes unclosed streaming fenced code blocks instead of dropping them', () => {
  const partial = 'Before\n```zig\nconst a = 1;\nconst b = 2;';
  const html = renderMd(partial);
  assert.match(html, /<p>Before<\/p>/);
  assert.match(html, /<pre><code>const a = 1;\nconst b = 2;<\/code><\/pre>/);
});

test('diff detection and diffHtml color meta, hunk, additions, and deletions', () => {
  const diff = [
    'diff --git a/x b/x',
    '--- a/x',
    '+++ b/x',
    '@@ -1,2 +1,2 @@',
    '-old <tag>',
    '+new <tag>',
    ' context',
  ].join('\n');
  assert.equal(isDiff(diff), true);
  assert.equal(isDiff('plain text'), false);
  const html = diffHtml(diff);
  assert.match(html, /<span class="d-meta">diff --git a\/x b\/x<\/span>/);
  assert.match(html, /<span class="d-hunk">@@ -1,2 \+1,2 @@<\/span>/);
  assert.match(html, /<span class="d-del">-old &lt;tag&gt;<\/span>/);
  assert.match(html, /<span class="d-add">\+new &lt;tag&gt;<\/span>/);
  // Also auto-detected inside unlabeled code fences.
  assert.match(renderMd('```\n' + diff + '\n```'), /<span class="d-add">/);
});
