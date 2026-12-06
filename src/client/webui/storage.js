// Durable per-session browser state (last session, draft text, reading anchor)
// and in-memory per-session drafts (including image attachments).
// Injectable `storage` makes every persistence path deterministic in unit tests.

export const LAST_SESSION_KEY = 'marlin.session';
export const KEPT_KEY = 'marlin.kept';

export function createPersistence(storage = globalThis.localStorage) {
  function rememberSession(id) {
    try {
      storage?.setItem(LAST_SESSION_KEY, String(id));
    } catch {}
  }

  function rememberedSession() {
    try {
      return storage?.getItem(LAST_SESSION_KEY) ?? null;
    } catch {
      return null;
    }
  }

  function keptState() {
    try {
      const raw = storage?.getItem(KEPT_KEY);
      const parsed = JSON.parse(raw || '{}');
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch {
      return {};
    }
  }

  function updateKept(id, field, value) {
    if (id == null) return;
    const kept = keptState();
    const key = String(id);
    const entry = kept[key] || {};
    if (value) entry[field] = value;
    else delete entry[field];
    if (Object.keys(entry).length) kept[key] = entry;
    else delete kept[key];
    try {
      storage?.setItem(KEPT_KEY, JSON.stringify(kept));
    } catch {}
  }

  function keepDraftText(id, text) {
    if (id != null) updateKept(id, 'text', text);
  }

  function clearSession(id) {
    updateKept(id, 'text', '');
    updateKept(id, 'read', null);
  }

  return {
    rememberSession,
    rememberedSession,
    keptState,
    updateKept,
    keepDraftText,
    clearSession,
  };
}

export function createDraftStore(persistence) {
  const drafts = new Map(); // String(sid) -> { text, attachments }

  function ensure(id) {
    const key = String(id);
    if (!drafts.has(key)) drafts.set(key, { text: '', attachments: [] });
    return drafts.get(key);
  }

  function stash(id, text, attachments) {
    if (id == null) return;
    const key = String(id);
    if (text || (attachments && attachments.length)) {
      drafts.set(key, { text: text || '', attachments: attachments || [] });
    } else {
      drafts.delete(key);
    }
  }

  function restore(id) {
    const key = String(id);
    const saved = drafts.get(key);
    drafts.delete(key);
    if (saved) return saved;
    const keptText = (persistence.keptState()[key] || {}).text || '';
    return { text: keptText, attachments: [] };
  }

  function appendText(id, text) {
    const draft = ensure(id);
    const key = String(id);
    if (!draft.text) draft.text = (persistence.keptState()[key] || {}).text || '';
    draft.text += (draft.text && !/\s$/.test(draft.text) ? ' ' : '') + text;
    persistence.keepDraftText(id, draft.text);
    return draft.text;
  }

  function addAttachment(id, attachment) {
    ensure(id).attachments.push(attachment);
  }

  function attachmentCount(id) {
    const entry = drafts.get(String(id));
    return entry ? entry.attachments.length : 0;
  }

  function remove(id) {
    drafts.delete(String(id));
    persistence.clearSession(id);
  }

  return {
    stash,
    restore,
    appendText,
    addAttachment,
    attachmentCount,
    remove,
  };
}
