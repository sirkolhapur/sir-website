export function createDraftStore(storage, key = "sir-crm-drafts-v1") {
  let owner = null;
  let records = Object.create(null);
  function persist() {
    try {
      if (owner && Object.keys(records).length) storage?.setItem(key, JSON.stringify({ owner, records }));
      else storage?.removeItem(key);
    } catch { /* Drafts remain available in memory if storage is restricted. */ }
  }
  return {
    open(nextOwner) {
      if (owner && owner === nextOwner) return;
      let stored;
      try { stored = JSON.parse(storage?.getItem(key) || "null"); } catch {}
      owner = nextOwner || null;
      records = Object.create(null);
      if (owner && stored?.owner === owner && stored.records) Object.assign(records, stored.records);
      persist();
    },
    get(id) { return owner ? records[id] : undefined; },
    set(id, value) { if (owner && id) { records[id] = value; persist(); } },
    delete(id) { if (owner) { delete records[id]; persist(); } },
    clear() { owner = null; records = Object.create(null); persist(); },
  };
}
