// ANSI SGR terminal-row renderer and key-sequence helpers for live shells (`!!`)
// and stored shell transcripts. Pure ES module.

import { escHtml } from './markdown.js';

export const ANSI_PALETTE = Object.freeze([
  '#2c313a', '#f07178', '#73d091', '#e8c765', '#82aaff', '#c792ea', '#89ddff', '#c8ccd4',
  '#676e7b', '#ff8b92', '#9be7b0', '#ffe08a', '#a8c4ff', '#ddb3f5', '#b0ebff', '#ffffff',
]);

export function xterm256(n) {
  if (!(n >= 0 && n <= 255)) return null;
  if (n < 16) return ANSI_PALETTE[n];
  if (n >= 232) {
    const v = 8 + (n - 232) * 10;
    return `rgb(${v},${v},${v})`;
  }
  const c = v => (v ? 55 + v * 40 : 0);
  const idx = n - 16;
  return `rgb(${c(Math.floor(idx / 36))},${c(Math.floor(idx / 6) % 6)},${c(idx % 6)})`;
}

export function applySgr(pen, params) {
  const p = params === '' ? [[0]] : params.split(';').map(x => x.split(':').map(Number));
  for (let k = 0; k < p.length; k++) {
    const [n, ...sub] = p[k];
    if (!n) {
      for (const key in pen) delete pen[key];
    } else if (n === 1) pen.b = 1;
    else if (n === 2) pen.d = 1;
    else if (n === 3) pen.i = 1;
    else if (n === 4) {
      if (sub.length && sub[0] === 0) delete pen.u;
      else pen.u = 1;
    } else if (n === 7) pen.inv = 1;
    else if (n === 8) pen.hid = 1;
    else if (n === 9) pen.s = 1;
    else if (n === 21 || n === 22) {
      delete pen.b;
      delete pen.d;
    } else if (n === 23) delete pen.i;
    else if (n === 24) delete pen.u;
    else if (n === 27) delete pen.inv;
    else if (n === 28) delete pen.hid;
    else if (n === 29) delete pen.s;
    else if (n >= 30 && n <= 37) pen.fg = ANSI_PALETTE[n - 30];
    else if (n >= 90 && n <= 97) pen.fg = ANSI_PALETTE[n - 82];
    else if (n >= 40 && n <= 47) pen.bg = ANSI_PALETTE[n - 40];
    else if (n >= 100 && n <= 107) pen.bg = ANSI_PALETTE[n - 92];
    else if (n === 39) delete pen.fg;
    else if (n === 49) delete pen.bg;
    else if (n === 38 || n === 48 || n === 58) {
      // 38;5;N and 38;2;R;G;B, or colon forms (38:5:N, 38:2::R:G:B).
      const args = sub.length ? sub : p.slice(k + 1).map(x => x[0]);
      let color = null;
      if (args[0] === 5) {
        color = xterm256(args[1]);
        if (!sub.length) k += 2;
      } else if (args[0] === 2) {
        const rgb = sub.length ? args.slice(-3) : args.slice(1, 4);
        if (rgb.length === 3 && rgb.every(v => v >= 0 && v <= 255)) {
          color = `rgb(${rgb.join(',')})`;
        }
        if (!sub.length) k += 4;
      }
      if (n === 38) {
        if (color) pen.fg = color;
      } else if (n === 48) {
        if (color) pen.bg = color;
      }
    }
  }
}

export function penStyle(pen) {
  let fg = pen.fg;
  let bg = pen.bg;
  if (pen.inv) [fg, bg] = [bg || 'var(--bg)', fg || 'var(--fg)'];
  const out = [];
  if (fg) out.push('color:' + fg);
  if (bg) out.push('background:' + bg);
  if (pen.b) out.push('font-weight:700');
  if (pen.d) out.push('opacity:.6');
  if (pen.i) out.push('font-style:italic');
  if (pen.u || pen.s) {
    out.push('text-decoration:' + [pen.u && 'underline', pen.s && 'line-through'].filter(Boolean).join(' '));
  }
  if (pen.hid) out.push('visibility:hidden');
  return out.join(';');
}

// Convert SGR-styled text (rows separated by LF or CRLF) to one HTML string per
// row. Styles carry across rows as in a terminal; other CSI/OSC escapes drop.
// With `cursor` ({row, col}), that cell is wrapped in `<span class="cur">`.
export function sgrRows(text, cursor = null) {
  const rows = [];
  const pen = {};
  let out = '';
  let run = '';
  let col = 0;
  let row = 0;

  const flush = () => {
    if (!run) return;
    const st = penStyle(pen);
    out += st ? `<span style="${st}">${escHtml(run)}</span>` : escHtml(run);
    run = '';
  };

  const endRow = () => {
    flush();
    if (cursor && row === cursor.row && col <= cursor.col) {
      out += ' '.repeat(cursor.col - col) + '<span class="cur"> </span>';
    }
    rows.push(out);
    out = '';
    col = 0;
    row++;
  };

  for (let i = 0; i < text.length;) {
    const c = text[i];
    if (c === '\x1b') {
      const n = text[i + 1];
      if (n === '[') {
        let j = i + 2;
        while (j < text.length && !(text.charCodeAt(j) >= 0x40 && text.charCodeAt(j) <= 0x7e)) j++;
        if (text[j] === 'm') {
          flush();
          applySgr(pen, text.slice(i + 2, j));
        }
        i = j + 1;
      } else if (n === ']') {
        let j = i + 2;
        while (j < text.length && text[j] !== '\x07' && !(text[j] === '\x1b' && text[j + 1] === '\\')) j++;
        i = text[j] === '\x07' ? j + 1 : j + 2;
      } else {
        i += 2;
      }
      continue;
    }
    if (c === '\r') {
      i++;
      continue;
    }
    if (c === '\n') {
      endRow();
      i++;
      continue;
    }
    const ch = String.fromCodePoint(text.codePointAt(i));
    if (cursor && row === cursor.row && col === cursor.col) {
      flush();
      out += `<span class="cur">${escHtml(ch)}</span>`;
    } else {
      run += ch;
    }
    col++;
    i += ch.length;
  }
  endRow();
  return rows;
}

export function arrowSeq(dir, appCursor = false) {
  const code = { up: 'A', down: 'B', right: 'C', left: 'D' }[dir];
  if (!code) return '';
  return '\x1b' + (appCursor ? 'O' : '[') + code;
}

export function ctrlChar(ch) {
  if (!ch) return '';
  return String.fromCharCode(ch.toUpperCase().charCodeAt(0) & 0x1f);
}
