import test from 'node:test';
import assert from 'node:assert/strict';
import { createDraftStore, createPersistence, KEPT_KEY, LAST_SESSION_KEY } from '../storage.js';

function memoryStorage() {
  const map = new Map();
  return {
    getItem: k => (map.has(k) ? map.get(k) : null),
    setItem: (k, v) => map.set(k, String(v)),
    removeItem: k => map.delete(k),
    dump: () => Object.fromEntries(map),
  };
}

test('persistence remembers last session and recovers cleanly from corrupt JSON', () => {
  const mem = memoryStorage();
  const p = createPersistence(mem);
  assert.equal(p.rememberedSession(), null);
  p.rememberSession('1874397504305914847');
  assert.equal(p.rememberedSession(), '1874397504305914847');
  assert.equal(mem.getItem(LAST_SESSION_KEY), '1874397504305914847');

  mem.setItem(KEPT_KEY, '{not json');
  assert.deepEqual(p.keptState(), {});
});

test('persistence tracks draft text and reading anchor per session and prunes empty entries', () => {
  const mem = memoryStorage();
  const p = createPersistence(mem);
  p.keepDraftText('10', 'hello draft');
  p.updateKept('10', 'read', { seq: '42', offset: -12 });
  assert.deepEqual(p.keptState()['10'], { text: 'hello draft', read: { seq: '42', offset: -12 } });

  p.keepDraftText('10', '');
  assert.deepEqual(p.keptState()['10'], { read: { seq: '42', offset: -12 } });

  p.clearSession('10');
  assert.deepEqual(p.keptState(), {});
});

test('draft store stashes/restores drafts, falls back to localStorage, and appends background dictation', () => {
  const mem = memoryStorage();
  const p = createPersistence(mem);
  const drafts = createDraftStore(p);

  // Persisted draft text restores when no in-memory stash exists.
  p.keepDraftText('1', 'saved earlier');
  assert.deepEqual(drafts.restore('1'), { text: 'saved earlier', attachments: [] });

  // Stash with attachments preserves both text and image attachments across session switches.
  drafts.stash('1', 'with pic', [{ name: 'a.jpg' }]);
  assert.equal(drafts.attachmentCount('1'), 1);
  assert.deepEqual(drafts.restore('1'), { text: 'with pic', attachments: [{ name: 'a.jpg' }] });
  assert.equal(drafts.attachmentCount('1'), 0);

  // Background dictation landing on an inactive session appends with clean spacing and persists.
  p.keepDraftText('2', 'first part');
  assert.equal(drafts.appendText('2', 'second part'), 'first part second part');
  assert.equal(p.keptState()['2'].text, 'first part second part');

  drafts.addAttachment('2', { name: 'b.jpg' });
  assert.equal(drafts.attachmentCount('2'), 1);

  drafts.remove('2');
  assert.equal(drafts.attachmentCount('2'), 0);
  assert.equal(p.keptState()['2'], undefined);
});
