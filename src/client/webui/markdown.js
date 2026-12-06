// Escape-first Markdown and unified-diff renderer.
// Every user/model byte passes through escHtml() before any HTML tag is added,
// and inline code spans are shielded before emphasis/link transforms run.

export function escHtml(s) {
  return String(s).replace(/[&<>"]/g, c => ({
    '&': '&amp;',
    '<': '&lt;',
    '>': '&gt;',
    '"': '&quot;',
  }[c]));
}

// Bare http(s) URLs become links, mirroring render.zig urlEnd rules:
// trailing sentence punctuation stays outside the link, and a closing bracket
// is kept only when the URL opened a matching one. Existing <a>/<code> spans
// and HTML tags (including quoted attributes) are untouched.
export function autolink(html) {
  return html.replace(
    /<(a|code)\b(?:[^>"']|"[^"]*"|'[^']*')*>[\s\S]*?<\/\1>|<[^>"']*(?:"[^"]*"[^>"']*|'[^']*'[^>"']*)*>|https?:\/\/[^\s<]+/g,
    match => {
      if (match[0] === '<') return match;
      let url = match.split(/&quot;|&#39;|&gt;|&lt;|[`"']/)[0];
      url = url.replace(/[.,;:!?]+$/, '');
      for (const [open, close] of [['(', ')'], ['[', ']'], ['{', '}']]) {
        const count = ch => url.split(ch).length - 1;
        while (url.endsWith(close) && count(close) > count(open)) url = url.slice(0, -1);
      }
      if (url.length <= 'https://'.length) return match;
      return `<a href="${url}" target="_blank" rel="noopener noreferrer">${url}</a>${match.slice(url.length)}`;
    },
  );
}

function formatEmphasis(escaped) {
  return escaped
    .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|\W)\*([^*\s][^*]*)\*/g, '$1<em>$2</em>')
    .replace(/~~([^~]+)~~/g, '<del>$1</del>');
}

export function inlineMd(s) {
  // Strip NUL bytes first so attacker input cannot forge internal placeholders.
  // Escape HTML before extracting inline code spans and markdown links.
  const codeSpans = [];
  const escaped = escHtml(String(s).replace(/\u0000/g, '')).replace(/`([^`]+)`/g, (_, inner) => {
    const token = `\u0000C${codeSpans.length}\u0000`;
    codeSpans.push({ raw: inner, html: `<code>${inner}</code>` });
    return token;
  });

  // Extract markdown links BEFORE emphasis and autolink so HTML tags never
  // enter href/title attributes and autolink never scans attribute values.
  const links = [];
  const restoreCodeRaw = str => str.replace(/\u0000C(\d+)\u0000/g, (_, idx) => `\`${codeSpans[Number(idx)].raw}\``);
  const restoreCodeHtml = str => str.replace(/\u0000C(\d+)\u0000/g, (_, idx) => codeSpans[Number(idx)].html);

  const withoutLinks = escaped.replace(
    /\[([^\]]+)\]\([ \t]*(?:&lt;)?([^)\s]+?)(?:&gt;)?[ \t]*\)/g,
    (_, label, rawTarget) => {
      const target = restoreCodeRaw(rawTarget);
      const labelHtml = restoreCodeHtml(formatEmphasis(label));
      const token = `\u0000L${links.length}\u0000`;
      if (/^https?:\/\/\S+$/.test(target)) {
        links.push(`<a href="${target}" target="_blank" rel="noopener noreferrer">${labelHtml}</a>`);
      } else {
        links.push(`<span class="mdlink" title="${target}">${labelHtml}</span>`);
      }
      return token;
    },
  );

  const linked = autolink(formatEmphasis(withoutLinks));
  return linked
    .replace(/\u0000L(\d+)\u0000/g, (_, idx) => links[Number(idx)])
    .replace(/\u0000C(\d+)\u0000/g, (_, idx) => codeSpans[Number(idx)].html);
}

export function isDiff(text) {
  return typeof text === 'string' && (text.startsWith('@@ ') || text.includes('\n@@ '));
}

export function diffHtml(text) {
  return String(text)
    .split('\n')
    .map(l => {
      const e = escHtml(l);
      if (/^\+\+\+|^--- |^diff --git|^index /.test(l)) return `<span class="d-meta">${e}</span>`;
      if (l.startsWith('+')) return `<span class="d-add">${e}</span>`;
      if (l.startsWith('-')) return `<span class="d-del">${e}</span>`;
      if (l.startsWith('@@')) return `<span class="d-hunk">${e}</span>`;
      return e;
    })
    .join('\n');
}

function renderCodeBlock(lines, lang) {
  const body = lines.join('\n');
  const inner = lang === 'diff' || isDiff(body) ? diffHtml(body) : `<code>${escHtml(body)}</code>`;
  return `<pre>${inner}</pre>`;
}

export function renderMd(text) {
  const out = [];
  const lines = String(text || '').split('\n');
  let i = 0;
  let code = null;
  let codeLang = '';
  let para = [];
  let list = null;
  let table = null;

  const flushPara = () => {
    if (!para.length) return;
    out.push(`<p>${para.map(inlineMd).join('<br>')}</p>`);
    para = [];
  };
  const flushList = () => {
    if (!list) return;
    out.push(`<${list.tag}>${list.items.map(x => `<li>${inlineMd(x)}</li>`).join('')}</${list.tag}>`);
    list = null;
  };
  const flushTable = () => {
    if (!table) return;
    const row = (cells, tag) =>
      `<tr>${cells.map(c => `<${tag}>${inlineMd(c.trim())}</${tag}>`).join('')}</tr>`;
    out.push(`<table>${row(table.head, 'th')}${table.rows.map(r => row(r, 'td')).join('')}</table>`);
    table = null;
  };
  const flushCode = () => {
    if (code === null) return;
    out.push(renderCodeBlock(code, codeLang));
    code = null;
    codeLang = '';
  };
  const flushAll = () => {
    flushPara();
    flushList();
    flushTable();
  };
  const splitCells = l => l.replace(/^\||\|$/g, '').split('|');

  while (i < lines.length) {
    const l = lines[i];
    if (code !== null) {
      if (/^```/.test(l)) {
        flushCode();
      } else {
        code.push(l);
      }
      i++;
      continue;
    }
    if (/^```/.test(l)) {
      flushAll();
      code = [];
      codeLang = l.slice(3).trim();
      i++;
      continue;
    }
    const h = l.match(/^(#{1,4})\s+(.*)/);
    if (h) {
      flushAll();
      const n = Math.min(h[1].length, 4);
      out.push(`<h${n}>${inlineMd(h[2])}</h${n}>`);
      i++;
      continue;
    }
    if (/^(---+|\*\*\*+)\s*$/.test(l)) {
      flushAll();
      out.push('<hr>');
      i++;
      continue;
    }
    if (/^>\s?/.test(l)) {
      flushAll();
      out.push(`<blockquote>${inlineMd(l.replace(/^>\s?/, ''))}</blockquote>`);
      i++;
      continue;
    }
    const li = l.match(/^\s*[-*]\s+(.*)/);
    const oli = l.match(/^\s*\d+[.)]\s+(.*)/);
    if (li || oli) {
      flushPara();
      flushTable();
      const tag = li ? 'ul' : 'ol';
      if (!list || list.tag !== tag) {
        flushList();
        list = { tag, items: [] };
      }
      list.items.push((li || oli)[1]);
      i++;
      continue;
    }
    if (/^\s*\|.*\|\s*$/.test(l)) {
      flushPara();
      flushList();
      if (!table) {
        if (i + 1 < lines.length && /^\s*\|[\s:|-]+\|\s*$/.test(lines[i + 1])) {
          table = { head: splitCells(l), rows: [] };
          i += 2;
          continue;
        }
      } else {
        table.rows.push(splitCells(l));
        i++;
        continue;
      }
    }
    if (l.trim() === '') {
      flushAll();
      i++;
      continue;
    }
    flushList();
    flushTable();
    para.push(l);
    i++;
  }
  // Flush any unclosed streaming code fence so live deltas stay visible.
  flushCode();
  flushAll();
  return out.join('');
}
