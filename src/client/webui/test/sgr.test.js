import test from 'node:test';
import assert from 'node:assert/strict';
import { applySgr, arrowSeq, ctrlChar, penStyle, sgrRows, xterm256 } from '../sgr.js';

test('xterm256 maps standard 16, 6x6x6 cube, and grayscale ramp', () => {
  assert.equal(xterm256(1), '#f07178');
  assert.equal(xterm256(16), 'rgb(0,0,0)');
  assert.equal(xterm256(196), 'rgb(255,0,0)');
  assert.equal(xterm256(232), 'rgb(8,8,8)');
  assert.equal(xterm256(255), 'rgb(238,238,238)');
  assert.equal(xterm256(-1), null);
  assert.equal(xterm256(256), null);
});

test('applySgr and penStyle support 16-color, 256-color, truecolor (semicolon and colon), and inverse', () => {
  const pen = {};
  applySgr(pen, '1;3;4;38;5;196;48;2;10;20;30');
  assert.equal(
    penStyle(pen),
    'color:rgb(255,0,0);background:rgb(10,20,30);font-weight:700;font-style:italic;text-decoration:underline',
  );

  // Colon truecolor + inverse swap.
  const pen2 = {};
  applySgr(pen2, '38:2::1:2:3;7');
  assert.equal(penStyle(pen2), 'color:var(--bg);background:rgb(1,2,3)');

  // Reset clears everything.
  applySgr(pen2, '0');
  assert.equal(penStyle(pen2), '');
});

test('sgrRows carries styles across rows, strips OSC, escapes HTML, and draws cursor', () => {
  const rows = sgrRows('\x1b]2;vim\x07\x1b[31mred <1>\r\nstill red\x1b[0m ok', { row: 1, col: 14 });
  assert.equal(rows.length, 2);
  assert.equal(rows[0], '<span style="color:#f07178">red &lt;1&gt;</span>');
  assert.equal(
    rows[1],
    '<span style="color:#f07178">still red</span> ok  <span class="cur"> </span>',
  );

  // Cursor directly on a character highlights that character.
  const onChar = sgrRows('abc', { row: 0, col: 1 });
  assert.equal(onChar[0], 'a<span class="cur">b</span>c');
});

test('arrowSeq and ctrlChar produce expected terminal escape sequences', () => {
  assert.equal(arrowSeq('up', false), '\x1b[A');
  assert.equal(arrowSeq('up', true), '\x1bOA');
  assert.equal(arrowSeq('left', true), '\x1bOD');
  assert.equal(ctrlChar('c'), '\x03');
  assert.equal(ctrlChar('D'), '\x04');
});
