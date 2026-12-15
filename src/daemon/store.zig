//! The store: SQLite. THE ONLY FILE THAT KNOWS SQL.
//!
//! Schema (docs/ARCHITECTURE.md §2). WAL mode for crash safety. Blocks are
//! INSERT-only; the sessions row is the only thing UPDATEd. Blob writes are
//! idempotent (content-hash PK). Searchable block text is projected into a
//! compact side table and, when supported by SQLite, an FTS5 index.
//!
//! DB path: ~/.local/state/marlin/marlin.db (respects XDG_STATE_HOME).

const std = @import("std");
const block = @import("../core/block.zig");
const ApprovalMode = @import("approval.zig").Mode;
const Effort = @import("../core/effort.zig").Effort;
const proto = @import("../core/proto.zig");
const telemetry_ids = @import("../core/telemetry.zig");

pub const c = @import("sqlite3_c");

/// We always sqlite3_step() before the bound Zig slices go out of scope, so
/// SQLITE_STATIC (no copy, null destructor) is safe and avoids the
/// SQLITE_TRANSIENT translate-c problem (it's `(void(*)(void*))-1`, which
/// Zig rejects as an unaligned fn pointer).
const static_destructor: c.sqlite3_destructor_type = null;

pub const Error = error{
    SqliteOpen,
    SqliteExec,
    SqlitePrepare,
    SqliteStep,
    NotFound,
    OutOfMemory,
};

const schema_sql =
    \\PRAGMA auto_vacuum=INCREMENTAL;
    \\PRAGMA journal_mode=WAL;
    \\PRAGMA synchronous=NORMAL;
    \\PRAGMA foreign_keys=ON;
    \\CREATE TABLE IF NOT EXISTS kv(
    \\  key TEXT PRIMARY KEY, value TEXT NOT NULL
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS sessions(
    \\  id INTEGER PRIMARY KEY,
    \\  title TEXT NOT NULL DEFAULT '',
    \\  created_at INTEGER NOT NULL,
    \\  cwd TEXT NOT NULL,
    \\  model TEXT NOT NULL,
    \\  effort TEXT NOT NULL DEFAULT 'auto',
    \\  status TEXT NOT NULL DEFAULT 'idle',
    \\  pinned_context TEXT NOT NULL DEFAULT '',
    \\  tokens_in INTEGER NOT NULL DEFAULT 0,
    \\  tokens_out INTEGER NOT NULL DEFAULT 0,
    \\  parent_sid INTEGER REFERENCES sessions(id),
    \\  kind TEXT NOT NULL DEFAULT 'root',
    \\  parent_block_id INTEGER REFERENCES blocks(id),
    \\  max_rounds INTEGER,
    \\  archived_at INTEGER,
    \\  plan_mode INTEGER NOT NULL DEFAULT 0,
    \\  approval_mode TEXT NOT NULL DEFAULT 'default',
    \\  guest_max_runtime_ms INTEGER,
    \\  codex_thread_id TEXT,
    \\  title_locked INTEGER NOT NULL DEFAULT 0,
    \\  muse_session_id TEXT,
    \\  context_used INTEGER,
    \\  guest_context_limit INTEGER,
    \\  draft TEXT NOT NULL DEFAULT '',
    \\  guest_autocompact_tokens INTEGER,
    \\  agy_session_id TEXT,
    \\  tab_order INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE TABLE IF NOT EXISTS permission_changes(
    \\  id INTEGER PRIMARY KEY,
    \\  session_id INTEGER NOT NULL REFERENCES sessions(id),
    \\  at_ms INTEGER NOT NULL,
    \\  model TEXT NOT NULL,
    \\  old_mode TEXT NOT NULL,
    \\  new_mode TEXT NOT NULL,
    \\  last_seq INTEGER,
    \\  approval_id TEXT,
    \\  call_id TEXT,
    \\  tool TEXT
    \\);
    \\CREATE TABLE IF NOT EXISTS live_shells(
    \\  session_id INTEGER PRIMARY KEY,
    \\  command TEXT NOT NULL DEFAULT '',
    \\  text TEXT NOT NULL DEFAULT '',
    \\  styled TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE IF NOT EXISTS session_pauses(
    \\  session_id INTEGER PRIMARY KEY REFERENCES sessions(id),
    \\  restart INTEGER NOT NULL DEFAULT 0,
    \\  approval_mode TEXT NOT NULL DEFAULT 'default',
    \\  queued_text TEXT NOT NULL DEFAULT ''
    \\);
    \\CREATE TABLE IF NOT EXISTS paused_inputs(
    \\  id INTEGER PRIMARY KEY,
    \\  session_id INTEGER NOT NULL REFERENCES session_pauses(session_id) ON DELETE CASCADE,
    \\  body_json TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS pause_media_refs(
    \\  hash TEXT NOT NULL REFERENCES blobs(hash),
    \\  input_id INTEGER NOT NULL REFERENCES paused_inputs(id) ON DELETE CASCADE,
    \\  PRIMARY KEY(hash,input_id)
    \\);
    \\CREATE TABLE IF NOT EXISTS blocks(
    \\  id INTEGER PRIMARY KEY,
    \\  session_id INTEGER NOT NULL REFERENCES sessions(id),
    \\  turn_id INTEGER NOT NULL,
    \\  seq INTEGER NOT NULL,
    \\  kind TEXT NOT NULL,
    \\  ts INTEGER NOT NULL,
    \\  body_json TEXT NOT NULL,
    \\  covers_to_seq INTEGER,
    \\  UNIQUE(session_id, seq)
    \\);
    \\CREATE TABLE IF NOT EXISTS meditation_inputs(
    \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  block_id INTEGER NOT NULL UNIQUE REFERENCES blocks(id) ON DELETE CASCADE,
    \\  scope TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS meditation_sources(
    \\  seq INTEGER NOT NULL REFERENCES meditation_inputs(seq) ON DELETE CASCADE,
    \\  rule TEXT NOT NULL, PRIMARY KEY(seq,rule)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS profile_evidence(
    \\  block_id INTEGER PRIMARY KEY REFERENCES blocks(id) ON DELETE CASCADE,
    \\  scope TEXT NOT NULL, digest TEXT NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS profile_sources ON profile_evidence(scope,digest);
    \\CREATE TABLE IF NOT EXISTS profile_reviews(
    \\  scope TEXT NOT NULL, digest TEXT NOT NULL, decision TEXT NOT NULL,
    \\  PRIMARY KEY(scope,digest)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS blobs(
    \\  hash TEXT PRIMARY KEY,
    \\  bytes BLOB NOT NULL,
    \\  created_at INTEGER NOT NULL DEFAULT 0,
    \\  tombstone INTEGER NOT NULL DEFAULT 0
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS blob_refs(
    \\  hash TEXT NOT NULL,
    \\  block_id INTEGER NOT NULL,
    \\  PRIMARY KEY(hash, block_id)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS search_docs(
    \\  block_id INTEGER PRIMARY KEY REFERENCES blocks(id),
    \\  session_id INTEGER NOT NULL,
    \\  seq INTEGER NOT NULL,
    \\  kind TEXT NOT NULL,
    \\  ts INTEGER NOT NULL,
    \\  text TEXT NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS search_docs_by_session ON search_docs(session_id, seq);
    \\CREATE INDEX IF NOT EXISTS search_docs_recent_inputs_session ON search_docs(session_id, ts DESC, block_id DESC) WHERE kind IN ('user_msg','steer');
    \\CREATE INDEX IF NOT EXISTS search_docs_recent_inputs_global ON search_docs(ts DESC, block_id DESC) WHERE kind IN ('user_msg','steer');
    \\CREATE INDEX IF NOT EXISTS blocks_by_kind ON blocks(session_id, kind, seq);
    \\CREATE INDEX IF NOT EXISTS blocks_by_turn ON blocks(session_id, turn_id, seq);
    \\CREATE INDEX IF NOT EXISTS sessions_by_parent ON sessions(parent_sid);
    \\CREATE TABLE IF NOT EXISTS telemetry_turns(
    \\  session_id INTEGER NOT NULL REFERENCES sessions(id),
    \\  turn_id INTEGER NOT NULL,
    \\  model TEXT NOT NULL,
    \\  session_kind TEXT NOT NULL,
    \\  started_at_ms INTEGER NOT NULL,
    \\  ended_at_ms INTEGER,
    \\  outcome TEXT NOT NULL DEFAULT 'running',
    \\  error_text TEXT NOT NULL DEFAULT '',
    \\  rounds INTEGER NOT NULL DEFAULT 0,
    \\  tool_calls INTEGER NOT NULL DEFAULT 0,
    \\  tokens_in INTEGER NOT NULL DEFAULT 0,
    \\  tokens_out INTEGER NOT NULL DEFAULT 0,
    \\  exported_at_ms INTEGER,
    \\  export_attempts INTEGER NOT NULL DEFAULT 0,
    \\  export_after_ms INTEGER NOT NULL DEFAULT 0,
    \\  export_error TEXT NOT NULL DEFAULT '',
    \\  PRIMARY KEY(session_id, turn_id)
    \\) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS telemetry_turns_export ON telemetry_turns(exported_at_ms, export_after_ms, ended_at_ms);
    \\CREATE INDEX IF NOT EXISTS telemetry_turns_by_session_started ON telemetry_turns(session_id, started_at_ms DESC);
    \\CREATE TABLE IF NOT EXISTS telemetry_rounds(
    \\  session_id INTEGER NOT NULL,
    \\  turn_id INTEGER NOT NULL,
    \\  round_index INTEGER NOT NULL,
    \\  span_id TEXT NOT NULL,
    \\  started_at_ms INTEGER NOT NULL,
    \\  first_byte_at_ms INTEGER NOT NULL DEFAULT 0,
    \\  first_visible_at_ms INTEGER NOT NULL DEFAULT 0,
    \\  ended_at_ms INTEGER NOT NULL,
    \\  status TEXT NOT NULL,
    \\  http_status INTEGER NOT NULL DEFAULT 0,
    \\  response_bytes INTEGER NOT NULL DEFAULT 0,
    \\  provider TEXT NOT NULL DEFAULT '',
    \\  provider_name TEXT NOT NULL DEFAULT '',
    \\  request_model TEXT NOT NULL DEFAULT '',
    \\  response_model TEXT NOT NULL DEFAULT '',
    \\  server_address TEXT NOT NULL DEFAULT '',
    \\  server_port INTEGER NOT NULL DEFAULT 0,
    \\  finish_reason TEXT NOT NULL DEFAULT '',
    \\  reasoning_level TEXT NOT NULL DEFAULT '',
    \\  max_tokens INTEGER NOT NULL DEFAULT 0,
    \\  generation_id TEXT NOT NULL DEFAULT '',
    \\  usage_available INTEGER NOT NULL DEFAULT 0,
    \\  tokens_in INTEGER NOT NULL DEFAULT 0,
    \\  tokens_out INTEGER NOT NULL DEFAULT 0,
    \\  cached_tokens INTEGER NOT NULL DEFAULT 0,
    \\  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    \\  reasoning_tokens INTEGER NOT NULL DEFAULT 0,
    \\  context_load_ms INTEGER NOT NULL DEFAULT 0,
    \\  store_wait_ms INTEGER NOT NULL DEFAULT 0,
    \\  context_rows INTEGER NOT NULL DEFAULT 0,
    \\  context_bytes INTEGER NOT NULL DEFAULT 0,
    \\  context_vm_steps INTEGER NOT NULL DEFAULT 0,
    \\  setup_ms INTEGER NOT NULL DEFAULT 0,
    \\  assemble_ms INTEGER NOT NULL DEFAULT 0,
    \\  body_ms INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY(session_id, turn_id, round_index),
    \\  FOREIGN KEY(session_id, turn_id) REFERENCES telemetry_turns(session_id, turn_id)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS telemetry_tools(
    \\  session_id INTEGER NOT NULL,
    \\  turn_id INTEGER NOT NULL,
    \\  round_index INTEGER NOT NULL,
    \\  call_id TEXT NOT NULL,
    \\  span_id TEXT NOT NULL,
    \\  name TEXT NOT NULL,
    \\  description TEXT NOT NULL DEFAULT '',
    \\  started_at_ms INTEGER NOT NULL,
    \\  ended_at_ms INTEGER NOT NULL,
    \\  status TEXT NOT NULL,
    \\  PRIMARY KEY(session_id, turn_id, call_id),
    \\  FOREIGN KEY(session_id, turn_id) REFERENCES telemetry_turns(session_id, turn_id)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS attention(
    \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  at_ms INTEGER NOT NULL,
    \\  session_id INTEGER NOT NULL,
    \\  kind TEXT NOT NULL,
    \\  detail TEXT NOT NULL DEFAULT '{}'
    \\);
    \\INSERT OR IGNORE INTO kv(key,value) VALUES('schema_version','22');
;

pub const SessionRow = struct {
    id: u64,
    parent_sid: ?u64,
    kind: proto.SessionKind,
    parent_block_id: ?u64,
    max_rounds: u32,
    title: []const u8,
    cwd: []const u8,
    model: []const u8,
    effort: Effort,
    status: []const u8,
    tokens_in: u64,
    tokens_out: u64,
    archived: bool,
    plan_mode: bool,
    approval_mode: ApprovalMode = .default,
    /// Set by an explicit rename; auto-titling never overwrites it.
    title_locked: bool = false,
};

pub const GcReport = struct {
    orphan_blobs: u64,
    expired_blobs: u64,
    bytes_reclaimed: u64,
    pruned_telemetry_turns: u64 = 0,
};

pub const GcOptions = struct {
    /// Demote referenced blobs older than this epoch-ms when their sessions are idle.
    expire_before_ms: ?i64 = null,
    /// Delete finished `telemetry_turns` (plus child rounds/tools) ended before this epoch-ms.
    telemetry_before_ms: ?i64 = null,
    /// When OTLP export is enabled, keep finished turns that have not been exported yet.
    skip_unexported_telemetry: bool = false,
};

pub const TelemetryRound = struct {
    round: u32,
    span_id: []const u8,
    started_at_ms: i64,
    first_byte_at_ms: i64,
    first_visible_at_ms: i64,
    ended_at_ms: i64,
    status: []const u8,
    http_status: u16,
    response_bytes: u64,
    provider: []const u8,
    provider_name: []const u8,
    request_model: []const u8,
    response_model: []const u8,
    server_address: []const u8,
    server_port: u16,
    finish_reason: []const u8,
    reasoning_level: []const u8,
    max_tokens: u64,
    generation_id: []const u8,
    usage_available: bool,
    tokens_in: u64,
    tokens_out: u64,
    cached_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: u64,
    context_load_ms: u64 = 0,
    store_wait_ms: u64 = 0,
    context_rows: u64 = 0,
    context_bytes: u64 = 0,
    context_vm_steps: u64 = 0,
    setup_ms: u64 = 0,
    assemble_ms: u64 = 0,
    body_ms: u64 = 0,
};

pub const ContextLoadStats = struct {
    wait_ms: u64,
    total_ms: u64,
    rows: u64,
    body_bytes: u64,
    vm_steps: u64,
    last_seq: u64,
};

pub const TelemetryTool = struct {
    round: u32,
    call_id: []const u8,
    span_id: []const u8,
    name: []const u8,
    description: []const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
    status: []const u8,
};

pub const TelemetryTrace = struct {
    session_id: u64,
    turn_id: u64,
    model: []const u8,
    session_kind: []const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
    outcome: []const u8,
    error_text: []const u8,
    rounds_count: u32,
    tool_calls: u32,
    tokens_in: u64,
    tokens_out: u64,
    rounds: []const TelemetryRound,
    tools: []const TelemetryTool,
};

pub const Store = struct {
    db: *c.sqlite3,
    gpa: std.mem.Allocator,
    statements: *StatementCache,
    fts5: bool,

    /// Open (creating schema if needed). `path` null → in-memory (tests).
    pub fn open(gpa: std.mem.Allocator, path: ?[:0]const u8) Error!Store {
        var db: ?*c.sqlite3 = null;
        const p: [*c]const u8 = if (path) |pp| pp.ptr else ":memory:";
        // This one connection is shared across threads: turn threads append
        // blocks while the dispatcher answers queries. FULLMUTEX forces
        // sqlite's serialized mode regardless of how the system library was
        // compiled — plain sqlite3_open left that to the library default,
        // and concurrent prepare/step corrupted the heap (observed live:
        // parser segfault dereferencing the SQL text as a pointer the
        // moment a turn start overlapped a session-list broadcast).
        if (c.sqlite3_open_v2(
            p,
            &db,
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX,
            null,
        ) != c.SQLITE_OK) {
            if (db) |d| _ = c.sqlite3_close(d);
            return error.SqliteOpen;
        }
        if (path) |pp| chmodDbFiles(pp);
        // A coordinated reboot deliberately lets the replacement process
        // start as soon as the old daemon has quiesced and acknowledged. The
        // old connection may still be in its final close path, so wait out
        // that short handoff instead of turning SQLITE_BUSY into a failed
        // daemon start. This also protects rapid CLI readers/writers from
        // transient WAL/schema locks.
        if (c.sqlite3_busy_timeout(db.?, 5000) != c.SQLITE_OK) {
            _ = c.sqlite3_close(db.?);
            return error.SqliteOpen;
        }
        const statements = gpa.create(StatementCache) catch {
            _ = c.sqlite3_close(db.?);
            return error.OutOfMemory;
        };
        statements.* = .{};
        var store = Store{ .db = db.?, .gpa = gpa, .statements = statements, .fts5 = false };
        errdefer store.close();
        try store.execAll(schema_sql);
        if (path) |pp| chmodDbFiles(pp);
        try store.migrate();
        try store.initializeSearch();
        return store;
    }

    /// Bring pre-existing DBs up to the current schema. New DBs are created
    /// current by schema_sql (which stamps the version via INSERT OR IGNORE).
    pub fn migrate(self: Store) Error!void {
        const ver = try self.kvGetInt("schema_version");
        if (ver < 2) {
            // v1 → v2: blob GC columns + retroactive auto_vacuum.
            // ALTERs must not re-run, so they are guarded by the version check.
            // VACUUM rewrites the DB so the INCREMENTAL auto_vacuum PRAGMA
            // (set by schema_sql above) actually takes effect on old files.
            try self.execAll(
                \\ALTER TABLE blobs ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE blobs ADD COLUMN tombstone INTEGER NOT NULL DEFAULT 0;
                \\UPDATE kv SET value='2' WHERE key='schema_version';
                \\VACUUM;
            );
        }
        if (ver < 3) {
            // v2 → v3: reasoning effort is durable session state. `auto`
            // preserves the provider/model default for every existing row.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN effort TEXT NOT NULL DEFAULT 'auto';
                \\UPDATE kv SET value='3' WHERE key='schema_version';
            );
        }
        if (ver < 4) {
            // v3 → v4: durable one-level session hierarchy and child budget.
            // Existing sessions become roots through the column defaults.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN parent_sid INTEGER REFERENCES sessions(id);
                \\ALTER TABLE sessions ADD COLUMN kind TEXT NOT NULL DEFAULT 'root';
                \\ALTER TABLE sessions ADD COLUMN parent_block_id INTEGER REFERENCES blocks(id);
                \\ALTER TABLE sessions ADD COLUMN max_rounds INTEGER;
                \\UPDATE kv SET value='4' WHERE key='schema_version';
            );
        }
        if (ver < 5) {
            // v4 → v5: archived sessions remain fully durable but disappear
            // from default navigation and continuation queries.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN archived_at INTEGER;
                \\UPDATE kv SET value='5' WHERE key='schema_version';
            );
        }
        if (ver < 6) {
            // UNIQUE(session_id, seq) already creates the exact covering
            // index used by block scans. The explicit duplicate doubled
            // every block insert's index work and disk footprint.
            try self.execAll(
                \\DROP INDEX IF EXISTS blocks_by_session;
                \\UPDATE kv SET value='6' WHERE key='schema_version';
            );
        }
        if (ver < 7) {
            // The ordinary projection powers a portable slow-scan fallback
            // when the platform SQLite library was compiled without FTS5.
            try self.execAll(
                \\CREATE TABLE IF NOT EXISTS search_docs(
                \\  block_id INTEGER PRIMARY KEY REFERENCES blocks(id),
                \\  session_id INTEGER NOT NULL,
                \\  seq INTEGER NOT NULL,
                \\  kind TEXT NOT NULL,
                \\  ts INTEGER NOT NULL,
                \\  text TEXT NOT NULL
                \\);
                \\CREATE INDEX IF NOT EXISTS search_docs_by_session ON search_docs(session_id, seq);
                \\UPDATE kv SET value='7' WHERE key='schema_version';
            );
        }
        if (ver < 8) {
            // Plan mode is collaboration state, not a client preference. It
            // survives reconnects and daemon restarts with the session.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN plan_mode INTEGER NOT NULL DEFAULT 0;
                \\UPDATE kv SET value='8' WHERE key='schema_version';
            );
        }
        if (ver < 9) {
            // schema_sql creates the additive telemetry tables before this
            // migration runs. Advancing the marker makes the operation
            // idempotent for existing databases without rewriting blocks.
            try self.execAll("UPDATE kv SET value='9' WHERE key='schema_version';");
        }
        if (ver < 10) {
            // Codex app-server threads are durable independently of Marlin's
            // process. Persist the mapping so a guest turn can resume after
            // daemon or client restarts without replaying the transcript.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN codex_thread_id TEXT;
                \\UPDATE kv SET value='10' WHERE key='schema_version';
            );
        }
        if (ver >= 9 and ver < 11) {
            try self.execAll(
                \\ALTER TABLE telemetry_rounds ADD COLUMN provider_name TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_rounds ADD COLUMN request_model TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_rounds ADD COLUMN response_model TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_rounds ADD COLUMN server_address TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_rounds ADD COLUMN server_port INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN finish_reason TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_rounds ADD COLUMN reasoning_level TEXT NOT NULL DEFAULT '';
                \\ALTER TABLE telemetry_tools ADD COLUMN description TEXT NOT NULL DEFAULT '';
                \\UPDATE kv SET value='11' WHERE key='schema_version';
            );
        }
        if (ver >= 9 and ver < 12) {
            try self.execAll(
                \\ALTER TABLE telemetry_rounds ADD COLUMN max_tokens INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN usage_available INTEGER NOT NULL DEFAULT 0;
                \\UPDATE kv SET value='12' WHERE key='schema_version';
            );
        } else if (ver < 9) {
            // schema_sql created the telemetry tables at their current shape.
            try self.execAll("UPDATE kv SET value='12' WHERE key='schema_version';");
        }
        if (ver < 13) {
            try self.execAll(
                \\ALTER TABLE blocks ADD COLUMN covers_to_seq INTEGER;
                \\UPDATE blocks SET covers_to_seq=CAST(json_extract(body_json, '$.compaction.covers_to_seq') AS INTEGER)
                \\ WHERE kind='compaction';
            );
            // v1-v8 databases did not have telemetry tables before schema_sql
            // created them at the current shape during this open.
            if (ver >= 9) try self.execAll(
                \\ALTER TABLE telemetry_rounds ADD COLUMN context_load_ms INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN store_wait_ms INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN context_rows INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN context_bytes INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN context_vm_steps INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN setup_ms INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN assemble_ms INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE telemetry_rounds ADD COLUMN body_ms INTEGER NOT NULL DEFAULT 0;
            );
            try self.execAll(
                \\CREATE INDEX IF NOT EXISTS blocks_by_kind ON blocks(session_id, kind, seq);
                \\CREATE INDEX IF NOT EXISTS blocks_by_turn ON blocks(session_id, turn_id, seq);
                \\CREATE INDEX IF NOT EXISTS sessions_by_parent ON sessions(parent_sid);
                \\CREATE INDEX IF NOT EXISTS telemetry_turns_by_session_started ON telemetry_turns(session_id, started_at_ms DESC);
                \\CREATE INDEX IF NOT EXISTS search_docs_recent_inputs_session ON search_docs(session_id, ts DESC, block_id DESC) WHERE kind IN ('user_msg','steer');
                \\CREATE INDEX IF NOT EXISTS search_docs_recent_inputs_global ON search_docs(ts DESC, block_id DESC) WHERE kind IN ('user_msg','steer');
                \\UPDATE kv SET value='13' WHERE key='schema_version';
            );
        }
        if (ver < 14) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN guest_max_runtime_ms INTEGER;
                \\UPDATE kv SET value='14' WHERE key='schema_version';
            );
        }
        if (ver < 15) {
            try self.execAll(
                \\BEGIN IMMEDIATE;
                \\ALTER TABLE sessions ADD COLUMN approval_mode TEXT NOT NULL DEFAULT 'default';
                \\UPDATE sessions SET approval_mode=(SELECT p.approval_mode FROM session_pauses p WHERE p.session_id=sessions.id)
                \\ WHERE EXISTS (SELECT 1 FROM session_pauses p WHERE p.session_id=sessions.id);
                \\UPDATE kv SET value='15' WHERE key='schema_version';
                \\COMMIT;
            );
        }
        if (ver < 16) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN title_locked INTEGER NOT NULL DEFAULT 0;
                \\UPDATE kv SET value='16' WHERE key='schema_version';
            );
        }
        if (ver < 17) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN muse_session_id TEXT;
                \\UPDATE kv SET value='17' WHERE key='schema_version';
            );
        }
        if (ver < 18) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN context_used INTEGER;
                \\ALTER TABLE sessions ADD COLUMN guest_context_limit INTEGER;
                \\UPDATE kv SET value='18' WHERE key='schema_version';
            );
        }
        if (ver < 19) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN draft TEXT NOT NULL DEFAULT '';
                \\UPDATE kv SET value='19' WHERE key='schema_version';
            );
        }
        if (ver < 20) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN guest_autocompact_tokens INTEGER;
                \\UPDATE kv SET value='20' WHERE key='schema_version';
            );
        }
        if (ver < 21) {
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN agy_session_id TEXT;
                \\UPDATE kv SET value='21' WHERE key='schema_version';
            );
        }
        if (ver < 22) {
            // v21 → v22: a root's place in the tab strip once moved (/move).
            // 0 = never moved: such tabs follow the placed ones by age.
            try self.execAll(
                \\ALTER TABLE sessions ADD COLUMN tab_order INTEGER NOT NULL DEFAULT 0;
                \\UPDATE kv SET value='22' WHERE key='schema_version';
            );
        }
    }

    fn initializeSearch(self: *Store) Error!void {
        if (try self.kvGetInt("search_docs_version") < 1) {
            try self.backfillSearchDocs();
            try self.kvSetInt("search_docs_version", 1);
        }

        self.execAll(
            \\CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
            \\  text,
            \\  content='search_docs',
            \\  content_rowid='block_id',
            \\  tokenize='unicode61 remove_diacritics 2'
            \\);
        ) catch {
            // Some system SQLite builds omit FTS5. search_docs remains fully
            // maintained and search() falls back to a bounded LIKE scan.
            self.fts5 = false;
            return;
        };
        self.fts5 = true;
        if (try self.kvGetInt("search_fts_version") < 1) {
            try self.execAll("INSERT INTO search_fts(search_fts) VALUES('rebuild');");
            try self.kvSetInt("search_fts_version", 1);
        }
    }

    fn backfillSearchDocs(self: Store) Error!void {
        const select = try self.prepare(
            "SELECT id, session_id, turn_id, seq, ts, body_json FROM blocks ORDER BY id",
        );
        defer finalize(select);
        const insert = try self.prepare(
            "INSERT OR IGNORE INTO search_docs(block_id, session_id, seq, kind, ts, text) VALUES(?,?,?,?,?,?)",
        );
        defer finalize(insert);
        try self.execAll("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.execAll("ROLLBACK;") catch {};

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        while (true) {
            const rc = c.sqlite3_step(select);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const body_json = columnText(select, 5);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch continue;
            const blk = block.Block{
                .id = @bitCast(c.sqlite3_column_int64(select, 0)),
                .session_id = @bitCast(c.sqlite3_column_int64(select, 1)),
                .turn_id = @bitCast(c.sqlite3_column_int64(select, 2)),
                .seq = @bitCast(c.sqlite3_column_int64(select, 3)),
                .ts = c.sqlite3_column_int64(select, 4),
                .body = body,
            };
            const text_value = try searchTextAlloc(arena, blk);
            const text = text_value orelse continue;
            bindInt(insert, 1, @bitCast(blk.id));
            bindInt(insert, 2, @bitCast(blk.session_id));
            bindInt(insert, 3, @bitCast(blk.seq));
            bindText(insert, 4, @tagName(blk.kind()));
            bindInt(insert, 5, blk.ts);
            bindText(insert, 6, text);
            try stepDone(insert);
            resetStatement(insert);
        }
        try self.execAll("COMMIT;");
        committed = true;
    }

    pub fn kvGetInt(self: Store, key: []const u8) Error!i64 {
        return self.kvGetIntOr(key, 0);
    }

    fn kvGetIntOr(self: Store, key: []const u8, missing: i64) Error!i64 {
        const stmt = try self.prepare("SELECT value FROM kv WHERE key=?");
        defer finalize(stmt);
        bindText(stmt, 1, key);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return missing;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        const ptr = c.sqlite3_column_text(stmt, 0);
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        return std.fmt.parseInt(i64, ptr[0..len], 10) catch 0;
    }

    pub fn getProjectPermissions(self: Store, project: []const u8) Error!?[]u8 {
        const key = try std.fmt.allocPrint(self.gpa, "project_permissions:{s}", .{project});
        defer self.gpa.free(key);
        const stmt = try self.prepare("SELECT value FROM kv WHERE key=?");
        defer finalize(stmt);
        bindText(stmt, 1, key);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return try self.gpa.dupe(u8, columnText(stmt, 0));
    }

    pub fn setProjectPermissions(self: Store, project: []const u8, value: ?[]const u8) Error!void {
        const key = try std.fmt.allocPrint(self.gpa, "project_permissions:{s}", .{project});
        defer self.gpa.free(key);
        const stmt = if (value != null)
            try self.prepare("INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
        else
            try self.prepare("DELETE FROM kv WHERE key=?");
        defer finalize(stmt);
        bindText(stmt, 1, key);
        if (value) |text| bindText(stmt, 2, text);
        try stepDone(stmt);
    }

    pub fn kvSetInt(self: Store, key: []const u8, value: i64) Error!void {
        var value_buf: [32]u8 = undefined;
        const value_text = std.fmt.bufPrint(&value_buf, "{d}", .{value}) catch return error.OutOfMemory;
        const stmt = try self.prepare(
            "INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        );
        defer finalize(stmt);
        bindText(stmt, 1, key);
        bindText(stmt, 2, value_text);
        try stepDone(stmt);
    }

    /// Caller owns the returned text; null when the key is unset.
    pub fn kvGetText(self: Store, key: []const u8) Error!?[]const u8 {
        const stmt = try self.prepare("SELECT value FROM kv WHERE key=?");
        defer finalize(stmt);
        bindText(stmt, 1, key);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return try self.dupeCol(stmt, 0);
    }

    pub fn kvSetText(self: Store, key: []const u8, value: []const u8) Error!void {
        const stmt = try self.prepare(
            "INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        );
        defer finalize(stmt);
        bindText(stmt, 1, key);
        bindText(stmt, 2, value);
        try stepDone(stmt);
    }

    pub fn close(self: *Store) void {
        self.statements.deinit();
        self.gpa.destroy(self.statements);
        _ = c.sqlite3_close(self.db);
        self.* = undefined;
    }

    fn execAll(self: Store, sql: [:0]const u8) Error!void {
        var errmsg: [*c]u8 = null;
        if (c.sqlite3_exec(self.db, sql.ptr, null, null, &errmsg) != c.SQLITE_OK) {
            if (errmsg != null) c.sqlite3_free(errmsg);
            return error.SqliteExec;
        }
    }

    // ---------------------------------------------------------- sessions --

    pub fn createSession(self: Store, id: u64, created_at: i64, cwd: []const u8, model: []const u8, effort: Effort) Error!void {
        return self.createSessionWithApprovals(id, created_at, cwd, model, effort, .default);
    }

    pub fn createSessionWithApprovals(self: Store, id: u64, created_at: i64, cwd: []const u8, model: []const u8, effort: Effort, mode: ApprovalMode) Error!void {
        const stmt = try self.prepare(
            "INSERT INTO sessions(id, created_at, cwd, model, effort, approval_mode) VALUES(?,?,?,?,?,?)",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        bindInt(stmt, 2, created_at);
        bindText(stmt, 3, cwd);
        bindText(stmt, 4, model);
        bindText(stmt, 5, effort.name());
        bindText(stmt, 6, @tagName(mode));
        try stepDone(stmt);
    }

    /// Snapshot the parked request before the live gate resolves. Keep only
    /// correlation fields, never a second copy of tool arguments or prompts.
    pub fn setSessionApprovals(self: Store, id: u64, mode: ApprovalMode, at_ms: i64, pending: ?[]const u8) Error!void {
        const mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(mutex);
        defer c.sqlite3_mutex_leave(mutex);
        try self.execAll("BEGIN IMMEDIATE");
        errdefer self.execAll("ROLLBACK") catch {};
        const record = try self.prepare(
            \\INSERT INTO permission_changes(session_id,at_ms,model,old_mode,new_mode,last_seq,approval_id,call_id,tool)
            \\SELECT id,?1,model,approval_mode,?2,(SELECT max(seq) FROM blocks WHERE session_id=?3),
            \\       json_extract(?4,'$.approval_request.approval_id'),json_extract(?4,'$.approval_request.call_id'),
            \\       json_extract(?4,'$.approval_request.tool')
            \\FROM sessions WHERE id=?3 AND approval_mode<>?2
        );
        defer finalize(record);
        bindInt(record, 1, at_ms);
        bindText(record, 2, @tagName(mode));
        bindInt(record, 3, @bitCast(id));
        if (pending) |line| bindText(record, 4, line) else bindNull(record, 4);
        try stepDone(record);
        const stmt = try self.prepare("UPDATE sessions SET approval_mode=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, @tagName(mode));
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
        try self.execAll("COMMIT");
    }

    pub fn createChildSession(
        self: Store,
        id: u64,
        created_at: i64,
        parent_sid: u64,
        parent_block_id: ?u64,
        title: []const u8,
        cwd: []const u8,
        model: []const u8,
        effort: Effort,
        max_rounds: u32,
    ) Error!void {
        const stmt = try self.prepare(
            "INSERT INTO sessions(id, title, created_at, cwd, model, effort, parent_sid, kind, parent_block_id, max_rounds) VALUES(?,?,?,?,?,?,?,?,?,?)",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        bindText(stmt, 2, title);
        bindInt(stmt, 3, created_at);
        bindText(stmt, 4, cwd);
        bindText(stmt, 5, model);
        bindText(stmt, 6, effort.name());
        bindInt(stmt, 7, @bitCast(parent_sid));
        bindText(stmt, 8, "task_child");
        if (parent_block_id) |bid| bindInt(stmt, 9, @bitCast(bid)) else bindNull(stmt, 9);
        bindInt(stmt, 10, @intCast(max_rounds));
        try stepDone(stmt);
    }

    pub fn setSessionStatus(self: Store, id: u64, status: []const u8) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.set_session_status,
            "UPDATE sessions SET status=? WHERE id=?",
        );
        defer resetStatement(stmt);
        bindText(stmt, 1, status);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// Archive or restore a session and every descendant as one visible
    /// hierarchy. Blocks and blobs remain untouched.
    pub fn setSessionTreeArchived(self: Store, id: u64, archived_at: ?i64) Error!void {
        const stmt = try self.prepare(
            \\WITH RECURSIVE session_tree(id) AS (
            \\  SELECT id FROM sessions WHERE id=?
            \\  UNION ALL
            \\  SELECT s.id FROM sessions s JOIN session_tree t ON s.parent_sid=t.id
            \\)
            \\UPDATE sessions SET archived_at=? WHERE id IN (SELECT id FROM session_tree)
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        if (archived_at) |ts|
            bindInt(stmt, 2, ts)
        else
            bindNull(stmt, 2);
        try stepDone(stmt);
    }

    /// Sessions as `marlin ls` counts them: durable rows, archived ones only
    /// when asked. Cheap enough to run on every session-list fan-out.
    pub fn countSessions(self: Store, include_archived: bool) Error!u64 {
        const stmt = try self.prepare("SELECT COUNT(*) FROM sessions WHERE (? OR archived_at IS NULL)");
        defer finalize(stmt);
        bindInt(stmt, 1, @intFromBool(include_archived));
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SqliteStep;
        return @intCast(@max(c.sqlite3_column_int64(stmt, 0), 0));
    }

    /// A process restart cannot resume an in-flight provider stream. Preserve
    /// the durable hierarchy but report those sessions as interrupted.
    pub fn recoverInterruptedSessions(self: Store) Error!void {
        try self.execAll("UPDATE sessions SET status=CASE WHEN id IN (SELECT session_id FROM session_pauses) THEN 'idle' ELSE 'err' END WHERE status IN ('running','awaiting_approval');");
    }

    pub const Pause = struct {
        restart: bool,
        approval_mode: []const u8,
        queued_text: []const u8,

        pub fn deinit(self: Pause, gpa: std.mem.Allocator) void {
            gpa.free(self.approval_mode);
            gpa.free(self.queued_text);
        }
    };

    pub fn setPause(self: Store, sid: u64, restart: bool, mode: []const u8) Error!void {
        const stmt = try self.prepare("INSERT INTO session_pauses(session_id,restart,approval_mode) VALUES(?,?,?) ON CONFLICT(session_id) DO UPDATE SET restart=excluded.restart");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        bindInt(stmt, 2, @intFromBool(restart));
        bindText(stmt, 3, mode);
        try stepDone(stmt);
    }

    pub const PausedInput = proto.QueuedInput;

    pub fn checkpointPause(self: Store, sid: u64, restart: bool, mode: []const u8, inputs: []const PausedInput) Error!void {
        const mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(mutex);
        defer c.sqlite3_mutex_leave(mutex);
        try self.execAll("BEGIN IMMEDIATE");
        errdefer self.execAll("ROLLBACK") catch {};
        try self.setPause(sid, restart, mode);
        for (inputs) |input| {
            const json = std.json.Stringify.valueAlloc(self.gpa, input.input, .{}) catch return error.OutOfMemory;
            defer self.gpa.free(json);
            const stmt = try self.prepare("INSERT INTO paused_inputs(id,session_id,body_json) VALUES(?,?,?)");
            defer finalize(stmt);
            bindInt(stmt, 1, @bitCast(input.id));
            bindInt(stmt, 2, @bitCast(sid));
            bindText(stmt, 3, json);
            try stepDone(stmt);
            for (input.input.attachments) |attachment| {
                const ref = try self.prepare("INSERT INTO pause_media_refs(hash,input_id) VALUES(?,?)");
                defer finalize(ref);
                bindText(ref, 1, attachment.hash);
                bindInt(ref, 2, @bitCast(input.id));
                try stepDone(ref);
            }
        }
        try self.execAll("COMMIT");
    }

    pub fn pausedInputs(self: Store, arena: std.mem.Allocator, sid: u64) Error![]PausedInput {
        const stmt = try self.prepare("SELECT id,body_json FROM paused_inputs WHERE session_id=? ORDER BY id");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        var inputs: std.ArrayList(PausedInput) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const input = std.json.parseFromSliceLeaky(block.Input, arena, columnText(stmt, 1), .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch return error.SqliteStep;
            try inputs.append(arena, .{ .id = @bitCast(c.sqlite3_column_int64(stmt, 0)), .input = input });
        }
        return inputs.toOwnedSlice(arena);
    }

    /// False when no such input is held (already restored, or another id).
    pub fn deletePausedInput(self: Store, sid: u64, id: u64) Error!bool {
        const stmt = try self.prepare("DELETE FROM paused_inputs WHERE id=? AND session_id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        bindInt(stmt, 2, @bitCast(sid));
        try stepDone(stmt);
        return c.sqlite3_changes(self.db) > 0;
    }

    pub fn hasPausedInputs(self: Store, sid: u64) Error!bool {
        const stmt = try self.prepare("SELECT 1 FROM paused_inputs WHERE session_id=? LIMIT 1");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteStep,
        };
    }

    pub fn getPause(self: Store, sid: u64) Error!?Pause {
        const stmt = try self.prepare("SELECT restart,approval_mode,queued_text FROM session_pauses WHERE session_id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        const mode = try self.dupeCol(stmt, 1);
        errdefer self.gpa.free(mode);
        return .{ .restart = c.sqlite3_column_int(stmt, 0) != 0, .approval_mode = mode, .queued_text = try self.dupeCol(stmt, 2) };
    }

    pub fn clearPause(self: Store, sid: u64) Error!void {
        const stmt = try self.prepare("DELETE FROM session_pauses WHERE session_id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        try stepDone(stmt);
    }

    /// A running shell as last saved: what a daemon that died with it left.
    pub const LiveShell = struct { sid: u64, session_exists: bool, command: []const u8, text: []const u8, styled: []const u8 };

    /// Record the latest state of session `sid`'s running shell.
    pub fn saveLiveShell(self: Store, sid: u64, command: []const u8, text: []const u8, styled: []const u8) Error!void {
        const stmt = try self.prepare("INSERT INTO live_shells(session_id,command,text,styled) VALUES(?,?,?,?) ON CONFLICT(session_id) DO UPDATE SET command=excluded.command,text=excluded.text,styled=excluded.styled");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        bindText(stmt, 2, command);
        bindText(stmt, 3, text);
        bindText(stmt, 4, styled);
        try stepDone(stmt);
    }

    pub fn clearLiveShell(self: Store, sid: u64) Error!void {
        const stmt = try self.prepare("DELETE FROM live_shells WHERE session_id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        try stepDone(stmt);
    }

    /// Every shell recorded as running.
    pub fn liveShells(self: Store, arena: std.mem.Allocator) Error![]LiveShell {
        const stmt = try self.prepare("SELECT l.session_id,l.command,l.text,l.styled,s.id IS NOT NULL FROM live_shells l LEFT JOIN sessions s ON s.id=l.session_id ORDER BY l.session_id");
        defer finalize(stmt);
        var out: std.ArrayList(LiveShell) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            try out.append(arena, .{
                .sid = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_exists = c.sqlite3_column_int(stmt, 4) != 0,
                .command = try arena.dupe(u8, columnText(stmt, 1)),
                .text = try arena.dupe(u8, columnText(stmt, 2)),
                .styled = try arena.dupe(u8, columnText(stmt, 3)),
            });
        }
        return out.toOwnedSlice(arena);
    }

    pub fn appendPausedSteer(self: Store, sid: u64, text: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE session_pauses SET queued_text=queued_text || char(10) || ? WHERE session_id=?");
        defer finalize(stmt);
        bindText(stmt, 1, text);
        bindInt(stmt, 2, @bitCast(sid));
        try stepDone(stmt);
    }

    pub fn disarmRestartPauses(self: Store) Error!void {
        try self.execAll("UPDATE session_pauses SET restart=0 WHERE restart=1");
    }

    pub fn pausedSessions(self: Store, restart_only: bool) Error![]u64 {
        const stmt = try self.prepare("SELECT p.session_id FROM session_pauses p JOIN sessions s ON s.id=p.session_id WHERE (?=0 OR p.restart=1) AND s.archived_at IS NULL ORDER BY s.created_at,s.id");
        defer finalize(stmt);
        bindInt(stmt, 1, @intFromBool(restart_only));
        var out: std.ArrayList(u64) = .empty;
        errdefer out.deinit(self.gpa);
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            try out.append(self.gpa, @bitCast(c.sqlite3_column_int64(stmt, 0)));
        }
        return out.toOwnedSlice(self.gpa);
    }

    pub fn updateSessionUsage(self: Store, id: u64, tokens_in: u64, tokens_out: u64) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.update_session_usage,
            "UPDATE sessions SET tokens_in=?, tokens_out=? WHERE id=?",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @intCast(tokens_in));
        bindInt(stmt, 2, @intCast(tokens_out));
        bindInt(stmt, 3, @bitCast(id));
        try stepDone(stmt);
    }

    // ------------------------------------------------------- telemetry --

    pub fn telemetryBeginTurn(
        self: Store,
        session_id: u64,
        turn_id: u64,
        model: []const u8,
        session_kind: proto.SessionKind,
        started_at_ms: i64,
    ) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.telemetry_begin_turn,
            "INSERT OR IGNORE INTO telemetry_turns(session_id,turn_id,model,session_kind,started_at_ms) VALUES(?,?,?,?,?)",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        bindText(stmt, 3, model);
        bindText(stmt, 4, @tagName(session_kind));
        bindInt(stmt, 5, started_at_ms);
        try stepDone(stmt);
    }

    pub fn telemetryFinishTurn(
        self: Store,
        session_id: u64,
        turn_id: u64,
        ended_at_ms: i64,
        outcome: []const u8,
        error_text: []const u8,
        tokens_in: u64,
        tokens_out: u64,
    ) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(&self.statements.telemetry_finish_turn,
            \\UPDATE telemetry_turns SET ended_at_ms=?, outcome=?, error_text=?,
            \\ rounds=(SELECT count(*) FROM telemetry_rounds WHERE session_id=? AND turn_id=?),
            \\ tokens_in=CASE WHEN EXISTS(SELECT 1 FROM telemetry_rounds WHERE session_id=? AND turn_id=?)
            \\   THEN (SELECT COALESCE(sum(tokens_in),0) FROM telemetry_rounds WHERE session_id=? AND turn_id=?) ELSE ? END,
            \\ tokens_out=CASE WHEN EXISTS(SELECT 1 FROM telemetry_rounds WHERE session_id=? AND turn_id=?)
            \\   THEN (SELECT COALESCE(sum(tokens_out),0) FROM telemetry_rounds WHERE session_id=? AND turn_id=?) ELSE ? END,
            \\ tool_calls=(SELECT count(*) FROM telemetry_tools WHERE session_id=? AND turn_id=?)
            \\ WHERE session_id=? AND turn_id=?
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, ended_at_ms);
        bindText(stmt, 2, outcome);
        bindText(stmt, 3, error_text);
        bindInt(stmt, 4, @bitCast(session_id));
        bindInt(stmt, 5, @bitCast(turn_id));
        bindInt(stmt, 6, @bitCast(session_id));
        bindInt(stmt, 7, @bitCast(turn_id));
        bindInt(stmt, 8, @bitCast(session_id));
        bindInt(stmt, 9, @bitCast(turn_id));
        bindInt(stmt, 10, @intCast(tokens_in));
        bindInt(stmt, 11, @bitCast(session_id));
        bindInt(stmt, 12, @bitCast(turn_id));
        bindInt(stmt, 13, @bitCast(session_id));
        bindInt(stmt, 14, @bitCast(turn_id));
        bindInt(stmt, 15, @intCast(tokens_out));
        bindInt(stmt, 16, @bitCast(session_id));
        bindInt(stmt, 17, @bitCast(turn_id));
        bindInt(stmt, 18, @bitCast(session_id));
        bindInt(stmt, 19, @bitCast(turn_id));
        try stepDone(stmt);
    }

    pub fn telemetryRecordRound(
        self: Store,
        session_id: u64,
        turn_id: u64,
        row: TelemetryRound,
    ) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(&self.statements.telemetry_record_round,
            \\INSERT OR REPLACE INTO telemetry_rounds(
            \\ session_id,turn_id,round_index,span_id,started_at_ms,first_byte_at_ms,
            \\ first_visible_at_ms,ended_at_ms,status,http_status,response_bytes,provider,
            \\ provider_name,request_model,response_model,server_address,server_port,finish_reason,
            \\ reasoning_level,max_tokens,generation_id,usage_available,tokens_in,tokens_out,cached_tokens,cache_write_tokens,reasoning_tokens,
            \\ context_load_ms,store_wait_ms,context_rows,context_bytes,context_vm_steps,setup_ms,assemble_ms,body_ms
            \\) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        bindInt(stmt, 3, row.round);
        bindText(stmt, 4, row.span_id);
        bindInt(stmt, 5, row.started_at_ms);
        bindInt(stmt, 6, row.first_byte_at_ms);
        bindInt(stmt, 7, row.first_visible_at_ms);
        bindInt(stmt, 8, row.ended_at_ms);
        bindText(stmt, 9, row.status);
        bindInt(stmt, 10, row.http_status);
        bindInt(stmt, 11, @intCast(row.response_bytes));
        bindText(stmt, 12, row.provider);
        bindText(stmt, 13, row.provider_name);
        bindText(stmt, 14, row.request_model);
        bindText(stmt, 15, row.response_model);
        bindText(stmt, 16, row.server_address);
        bindInt(stmt, 17, row.server_port);
        bindText(stmt, 18, row.finish_reason);
        bindText(stmt, 19, row.reasoning_level);
        bindInt(stmt, 20, @intCast(row.max_tokens));
        bindText(stmt, 21, row.generation_id);
        bindInt(stmt, 22, @intFromBool(row.usage_available));
        bindInt(stmt, 23, @intCast(row.tokens_in));
        bindInt(stmt, 24, @intCast(row.tokens_out));
        bindInt(stmt, 25, @intCast(row.cached_tokens));
        bindInt(stmt, 26, @intCast(row.cache_write_tokens));
        bindInt(stmt, 27, @intCast(row.reasoning_tokens));
        bindInt(stmt, 28, @intCast(row.context_load_ms));
        bindInt(stmt, 29, @intCast(row.store_wait_ms));
        bindInt(stmt, 30, @intCast(row.context_rows));
        bindInt(stmt, 31, @intCast(row.context_bytes));
        bindInt(stmt, 32, @intCast(row.context_vm_steps));
        bindInt(stmt, 33, @intCast(row.setup_ms));
        bindInt(stmt, 34, @intCast(row.assemble_ms));
        bindInt(stmt, 35, @intCast(row.body_ms));
        try stepDone(stmt);
    }

    pub fn telemetryRecordTool(
        self: Store,
        session_id: u64,
        turn_id: u64,
        row: TelemetryTool,
    ) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(&self.statements.telemetry_record_tool,
            \\INSERT OR REPLACE INTO telemetry_tools(
            \\ session_id,turn_id,round_index,call_id,span_id,name,description,started_at_ms,ended_at_ms,status
            \\) VALUES(?,?,?,?,?,?,?,?,?,?)
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        bindInt(stmt, 3, row.round);
        bindText(stmt, 4, row.call_id);
        bindText(stmt, 5, row.span_id);
        bindText(stmt, 6, row.name);
        bindText(stmt, 7, row.description);
        bindInt(stmt, 8, row.started_at_ms);
        bindInt(stmt, 9, row.ended_at_ms);
        bindText(stmt, 10, row.status);
        try stepDone(stmt);
    }

    /// Mark unfinished telemetry honestly when daemon recovery marks the
    /// corresponding sessions failed.
    pub fn recoverInterruptedTelemetry(self: Store, now_ms: i64) Error!void {
        const stmt = try self.prepare(
            "UPDATE telemetry_turns SET ended_at_ms=?, outcome='abandoned', error_text='daemon stopped during turn' WHERE ended_at_ms IS NULL",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, now_ms);
        try stepDone(stmt);
    }

    pub fn diagnostics(
        self: Store,
        allocator: std.mem.Allocator,
        session_id: u64,
        turn_limit: u32,
        now_ms: i64,
        otlp_enabled: bool,
    ) Error!proto.Diagnostics {
        const limit = @max(@min(turn_limit, 500), 1);
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);

        var result = proto.Diagnostics{ .sid = session_id, .sample_turns = 0, .successful_turns = 0, .failed_turns = 0, .interrupted_turns = 0, .abandoned_turns = 0, .checkpoint_turns = 0, .provider_requests = 0, .tool_calls = 0, .provider_p50_ms = 0, .provider_p95_ms = 0, .ttft_p50_ms = 0, .ttft_p95_ms = 0, .otlp_enabled = otlp_enabled };

        const counts = try self.prepare(
            \\SELECT count(*),
            \\ sum(CASE WHEN outcome='ok' THEN 1 ELSE 0 END),
            \\ sum(CASE WHEN outcome='error' THEN 1 ELSE 0 END),
            \\ sum(CASE WHEN outcome='interrupted' THEN 1 ELSE 0 END),
            \\ sum(CASE WHEN outcome='abandoned' THEN 1 ELSE 0 END),
            \\ sum(CASE WHEN outcome='checkpoint' THEN 1 ELSE 0 END),
            \\ COALESCE(sum(tool_calls),0)
            \\FROM (SELECT outcome,tool_calls FROM telemetry_turns WHERE session_id=? ORDER BY started_at_ms DESC LIMIT ?)
        );
        defer finalize(counts);
        bindInt(counts, 1, @bitCast(session_id));
        bindInt(counts, 2, limit);
        if (c.sqlite3_step(counts) != c.SQLITE_ROW) return error.SqliteStep;
        result.sample_turns = @intCast(c.sqlite3_column_int64(counts, 0));
        result.successful_turns = @intCast(c.sqlite3_column_int64(counts, 1));
        result.failed_turns = @intCast(c.sqlite3_column_int64(counts, 2));
        result.interrupted_turns = @intCast(c.sqlite3_column_int64(counts, 3));
        result.abandoned_turns = @intCast(c.sqlite3_column_int64(counts, 4));
        result.checkpoint_turns = @intCast(c.sqlite3_column_int64(counts, 5));
        result.tool_calls = @intCast(c.sqlite3_column_int64(counts, 6));

        var provider_durations: std.ArrayList(u64) = .empty;
        defer provider_durations.deinit(allocator);
        var ttft_durations: std.ArrayList(u64) = .empty;
        defer ttft_durations.deinit(allocator);
        var local_prep_durations: std.ArrayList(u64) = .empty;
        defer local_prep_durations.deinit(allocator);
        var pre_provider_durations: std.ArrayList(u64) = .empty;
        defer pre_provider_durations.deinit(allocator);
        const timings = try self.prepare(
            \\SELECT r.started_at_ms,r.ended_at_ms,r.first_visible_at_ms,r.first_byte_at_ms,
            \\ t.started_at_ms,r.round_index,r.context_load_ms,r.setup_ms,r.assemble_ms,r.body_ms
            \\FROM telemetry_rounds r JOIN (
            \\ SELECT turn_id,started_at_ms FROM telemetry_turns WHERE session_id=? ORDER BY started_at_ms DESC LIMIT ?
            \\) t ON t.turn_id=r.turn_id
            \\WHERE r.session_id=? ORDER BY r.started_at_ms
        );
        defer finalize(timings);
        bindInt(timings, 1, @bitCast(session_id));
        bindInt(timings, 2, limit);
        bindInt(timings, 3, @bitCast(session_id));
        while (true) switch (c.sqlite3_step(timings)) {
            c.SQLITE_ROW => {
                const started = c.sqlite3_column_int64(timings, 0);
                const ended = c.sqlite3_column_int64(timings, 1);
                const first_visible = c.sqlite3_column_int64(timings, 2);
                const first_byte = c.sqlite3_column_int64(timings, 3);
                try provider_durations.append(allocator, @intCast(@max(0, ended - started)));
                const first = if (first_visible > 0) first_visible else first_byte;
                if (first > 0) try ttft_durations.append(allocator, @intCast(@max(0, first - started)));
                if (c.sqlite3_column_int64(timings, 5) == 0) {
                    const turn_started = c.sqlite3_column_int64(timings, 4);
                    try pre_provider_durations.append(allocator, @intCast(@max(0, started - turn_started)));
                }
                const local_prep = c.sqlite3_column_int64(timings, 6) +
                    c.sqlite3_column_int64(timings, 7) +
                    c.sqlite3_column_int64(timings, 8) +
                    c.sqlite3_column_int64(timings, 9);
                if (local_prep > 0) try local_prep_durations.append(allocator, @intCast(local_prep));
            },
            c.SQLITE_DONE => break,
            else => return error.SqliteStep,
        };
        result.provider_requests = @intCast(provider_durations.items.len);
        sortDurations(&provider_durations);
        sortDurations(&ttft_durations);
        sortDurations(&local_prep_durations);
        sortDurations(&pre_provider_durations);
        result.provider_p50_ms = percentile(provider_durations.items, 50);
        result.provider_p95_ms = percentile(provider_durations.items, 95);
        result.ttft_p50_ms = percentile(ttft_durations.items, 50);
        result.ttft_p95_ms = percentile(ttft_durations.items, 95);
        result.local_prep_p50_ms = percentile(local_prep_durations.items, 50);
        result.local_prep_p95_ms = percentile(local_prep_durations.items, 95);
        result.pre_provider_p50_ms = percentile(pre_provider_durations.items, 50);
        result.pre_provider_p95_ms = percentile(pre_provider_durations.items, 95);
        result.pre_provider_max_ms = if (pre_provider_durations.items.len > 0) pre_provider_durations.items[pre_provider_durations.items.len - 1] else 0;
        for (pre_provider_durations.items) |duration| if (duration >= 1000) {
            result.pre_provider_slow_turns += 1;
        };

        const latest = try self.prepare(
            \\SELECT turn_id,started_at_ms,COALESCE(ended_at_ms,?),outcome,error_text
            \\FROM telemetry_turns WHERE session_id=? ORDER BY started_at_ms DESC LIMIT 1
        );
        defer finalize(latest);
        bindInt(latest, 1, now_ms);
        bindInt(latest, 2, @bitCast(session_id));
        const latest_rc = c.sqlite3_step(latest);
        if (latest_rc == c.SQLITE_ROW) {
            result.last_turn_id = @bitCast(c.sqlite3_column_int64(latest, 0));
            const started = c.sqlite3_column_int64(latest, 1);
            const ended = c.sqlite3_column_int64(latest, 2);
            result.last_duration_ms = @intCast(@max(0, ended - started));
            result.last_outcome = try dupeColumn(allocator, latest, 3);
            result.last_error = try dupeColumn(allocator, latest, 4);
            const trace = telemetry_ids.traceId(session_id, result.last_turn_id);
            result.last_trace_id = try allocator.dupe(u8, &trace);

            result.last_rounds = try self.diagnosticRounds(allocator, session_id, result.last_turn_id);
            result.last_tools = try self.diagnosticTools(allocator, session_id, result.last_turn_id);
        } else if (latest_rc != c.SQLITE_DONE) return error.SqliteStep;

        const export_status = try self.prepare(
            \\SELECT count(*),COALESCE((SELECT export_error FROM telemetry_turns
            \\ WHERE session_id=? AND export_error<>'' ORDER BY started_at_ms DESC LIMIT 1),'')
            \\FROM telemetry_turns WHERE session_id=? AND ended_at_ms IS NOT NULL AND exported_at_ms IS NULL
        );
        defer finalize(export_status);
        bindInt(export_status, 1, @bitCast(session_id));
        bindInt(export_status, 2, @bitCast(session_id));
        if (c.sqlite3_step(export_status) != c.SQLITE_ROW) return error.SqliteStep;
        result.otlp_pending = @intCast(c.sqlite3_column_int64(export_status, 0));
        result.otlp_last_error = try dupeColumn(allocator, export_status, 1);
        return result;
    }

    fn diagnosticRounds(self: Store, allocator: std.mem.Allocator, session_id: u64, turn_id: u64) Error![]const proto.DiagnosticRound {
        var rows: std.ArrayList(proto.DiagnosticRound) = .empty;
        const stmt = try self.prepare(
            \\SELECT r.round_index,r.started_at_ms,r.ended_at_ms,r.first_visible_at_ms,r.first_byte_at_ms,
            \\ r.response_bytes,r.status,r.provider,r.generation_id,r.tokens_in,r.tokens_out,r.cached_tokens,r.reasoning_tokens,
            \\ r.context_load_ms,r.store_wait_ms,r.context_rows,r.context_bytes,r.context_vm_steps,r.setup_ms,r.assemble_ms,r.body_ms,
            \\ t.started_at_ms
            \\FROM telemetry_rounds r JOIN telemetry_turns t ON t.session_id=r.session_id AND t.turn_id=r.turn_id
            \\WHERE r.session_id=? AND r.turn_id=? ORDER BY r.round_index
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {
                const started = c.sqlite3_column_int64(stmt, 1);
                const ended = c.sqlite3_column_int64(stmt, 2);
                const visible = c.sqlite3_column_int64(stmt, 3);
                const first_byte = c.sqlite3_column_int64(stmt, 4);
                const first = if (visible > 0) visible else first_byte;
                try rows.append(allocator, .{
                    .round = @intCast(c.sqlite3_column_int64(stmt, 0)),
                    .duration_ms = @intCast(@max(0, ended - started)),
                    .ttft_ms = if (first > 0) @intCast(@max(0, first - started)) else 0,
                    .pre_provider_ms = if (c.sqlite3_column_int64(stmt, 0) == 0)
                        @intCast(@max(0, started - c.sqlite3_column_int64(stmt, 21)))
                    else
                        0,
                    .context_load_ms = @intCast(c.sqlite3_column_int64(stmt, 13)),
                    .store_wait_ms = @intCast(c.sqlite3_column_int64(stmt, 14)),
                    .context_rows = @intCast(c.sqlite3_column_int64(stmt, 15)),
                    .context_bytes = @intCast(c.sqlite3_column_int64(stmt, 16)),
                    .context_vm_steps = @intCast(c.sqlite3_column_int64(stmt, 17)),
                    .setup_ms = @intCast(c.sqlite3_column_int64(stmt, 18)),
                    .assemble_ms = @intCast(c.sqlite3_column_int64(stmt, 19)),
                    .body_ms = @intCast(c.sqlite3_column_int64(stmt, 20)),
                    .bytes = @intCast(c.sqlite3_column_int64(stmt, 5)),
                    .status = try dupeColumn(allocator, stmt, 6),
                    .provider = try dupeColumn(allocator, stmt, 7),
                    .generation_id = try dupeColumn(allocator, stmt, 8),
                    .tokens_in = @intCast(c.sqlite3_column_int64(stmt, 9)),
                    .tokens_out = @intCast(c.sqlite3_column_int64(stmt, 10)),
                    .cached_tokens = @intCast(c.sqlite3_column_int64(stmt, 11)),
                    .reasoning_tokens = @intCast(c.sqlite3_column_int64(stmt, 12)),
                });
            },
            c.SQLITE_DONE => break,
            else => return error.SqliteStep,
        };
        return rows.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    fn diagnosticTools(self: Store, allocator: std.mem.Allocator, session_id: u64, turn_id: u64) Error![]const proto.DiagnosticTool {
        var rows: std.ArrayList(proto.DiagnosticTool) = .empty;
        const stmt = try self.prepare(
            "SELECT name,status,started_at_ms,ended_at_ms FROM telemetry_tools WHERE session_id=? AND turn_id=? ORDER BY started_at_ms,call_id",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {
                const started = c.sqlite3_column_int64(stmt, 2);
                const ended = c.sqlite3_column_int64(stmt, 3);
                try rows.append(allocator, .{
                    .name = try dupeColumn(allocator, stmt, 0),
                    .status = try dupeColumn(allocator, stmt, 1),
                    .duration_ms = @intCast(@max(0, ended - started)),
                });
            },
            c.SQLITE_DONE => break,
            else => return error.SqliteStep,
        };
        return rows.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    pub fn nextTelemetryTrace(self: Store, allocator: std.mem.Allocator, now_ms: i64) Error!?TelemetryTrace {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.prepare(
            \\SELECT session_id,turn_id,model,session_kind,started_at_ms,ended_at_ms,outcome,
            \\ error_text,rounds,tool_calls,tokens_in,tokens_out
            \\FROM telemetry_turns
            \\WHERE ended_at_ms IS NOT NULL AND exported_at_ms IS NULL AND export_after_ms<=?
            \\ORDER BY started_at_ms LIMIT 1
        );
        defer finalize(stmt);
        bindInt(stmt, 1, now_ms);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        const session_id: u64 = @bitCast(c.sqlite3_column_int64(stmt, 0));
        const turn_id: u64 = @bitCast(c.sqlite3_column_int64(stmt, 1));
        return .{
            .session_id = session_id,
            .turn_id = turn_id,
            .model = try dupeColumn(allocator, stmt, 2),
            .session_kind = try dupeColumn(allocator, stmt, 3),
            .started_at_ms = c.sqlite3_column_int64(stmt, 4),
            .ended_at_ms = c.sqlite3_column_int64(stmt, 5),
            .outcome = try dupeColumn(allocator, stmt, 6),
            .error_text = try dupeColumn(allocator, stmt, 7),
            .rounds_count = @intCast(c.sqlite3_column_int64(stmt, 8)),
            .tool_calls = @intCast(c.sqlite3_column_int64(stmt, 9)),
            .tokens_in = @intCast(c.sqlite3_column_int64(stmt, 10)),
            .tokens_out = @intCast(c.sqlite3_column_int64(stmt, 11)),
            .rounds = try self.loadTelemetryRounds(allocator, session_id, turn_id),
            .tools = try self.loadTelemetryTools(allocator, session_id, turn_id),
        };
    }

    fn loadTelemetryRounds(self: Store, allocator: std.mem.Allocator, session_id: u64, turn_id: u64) Error![]const TelemetryRound {
        var rows: std.ArrayList(TelemetryRound) = .empty;
        const stmt = try self.prepare(
            \\SELECT round_index,span_id,started_at_ms,first_byte_at_ms,first_visible_at_ms,
            \\ ended_at_ms,status,http_status,response_bytes,provider,provider_name,request_model,
            \\ response_model,server_address,server_port,finish_reason,reasoning_level,max_tokens,generation_id,
            \\ usage_available,tokens_in,tokens_out,cached_tokens,cache_write_tokens,reasoning_tokens
            \\FROM telemetry_rounds WHERE session_id=? AND turn_id=? ORDER BY round_index
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => try rows.append(allocator, .{
                .round = @intCast(c.sqlite3_column_int64(stmt, 0)),
                .span_id = try dupeColumn(allocator, stmt, 1),
                .started_at_ms = c.sqlite3_column_int64(stmt, 2),
                .first_byte_at_ms = c.sqlite3_column_int64(stmt, 3),
                .first_visible_at_ms = c.sqlite3_column_int64(stmt, 4),
                .ended_at_ms = c.sqlite3_column_int64(stmt, 5),
                .status = try dupeColumn(allocator, stmt, 6),
                .http_status = @intCast(c.sqlite3_column_int64(stmt, 7)),
                .response_bytes = @intCast(c.sqlite3_column_int64(stmt, 8)),
                .provider = try dupeColumn(allocator, stmt, 9),
                .provider_name = try dupeColumn(allocator, stmt, 10),
                .request_model = try dupeColumn(allocator, stmt, 11),
                .response_model = try dupeColumn(allocator, stmt, 12),
                .server_address = try dupeColumn(allocator, stmt, 13),
                .server_port = @intCast(c.sqlite3_column_int64(stmt, 14)),
                .finish_reason = try dupeColumn(allocator, stmt, 15),
                .reasoning_level = try dupeColumn(allocator, stmt, 16),
                .max_tokens = @intCast(c.sqlite3_column_int64(stmt, 17)),
                .generation_id = try dupeColumn(allocator, stmt, 18),
                .usage_available = c.sqlite3_column_int64(stmt, 19) != 0,
                .tokens_in = @intCast(c.sqlite3_column_int64(stmt, 20)),
                .tokens_out = @intCast(c.sqlite3_column_int64(stmt, 21)),
                .cached_tokens = @intCast(c.sqlite3_column_int64(stmt, 22)),
                .cache_write_tokens = @intCast(c.sqlite3_column_int64(stmt, 23)),
                .reasoning_tokens = @intCast(c.sqlite3_column_int64(stmt, 24)),
            }),
            c.SQLITE_DONE => break,
            else => return error.SqliteStep,
        };
        return rows.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    fn loadTelemetryTools(self: Store, allocator: std.mem.Allocator, session_id: u64, turn_id: u64) Error![]const TelemetryTool {
        var rows: std.ArrayList(TelemetryTool) = .empty;
        const stmt = try self.prepare(
            \\SELECT round_index,call_id,span_id,name,description,started_at_ms,ended_at_ms,status
            \\FROM telemetry_tools WHERE session_id=? AND turn_id=? ORDER BY started_at_ms,call_id
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => try rows.append(allocator, .{
                .round = @intCast(c.sqlite3_column_int64(stmt, 0)),
                .call_id = try dupeColumn(allocator, stmt, 1),
                .span_id = try dupeColumn(allocator, stmt, 2),
                .name = try dupeColumn(allocator, stmt, 3),
                .description = try dupeColumn(allocator, stmt, 4),
                .started_at_ms = c.sqlite3_column_int64(stmt, 5),
                .ended_at_ms = c.sqlite3_column_int64(stmt, 6),
                .status = try dupeColumn(allocator, stmt, 7),
            }),
            c.SQLITE_DONE => break,
            else => return error.SqliteStep,
        };
        return rows.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    pub fn markTelemetryExported(self: Store, session_id: u64, turn_id: u64, now_ms: i64) Error!void {
        const stmt = try self.prepare(
            "UPDATE telemetry_turns SET exported_at_ms=?,export_error='' WHERE session_id=? AND turn_id=?",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, now_ms);
        bindInt(stmt, 2, @bitCast(session_id));
        bindInt(stmt, 3, @bitCast(turn_id));
        try stepDone(stmt);
    }

    pub fn markTelemetryExportFailed(
        self: Store,
        session_id: u64,
        turn_id: u64,
        retry_at_ms: i64,
        message: []const u8,
    ) Error!void {
        const stmt = try self.prepare(
            \\UPDATE telemetry_turns SET export_attempts=export_attempts+1,export_after_ms=?,export_error=?
            \\WHERE session_id=? AND turn_id=?
        );
        defer finalize(stmt);
        bindInt(stmt, 1, retry_at_ms);
        bindText(stmt, 2, message[0..@min(message.len, 512)]);
        bindInt(stmt, 3, @bitCast(session_id));
        bindInt(stmt, 4, @bitCast(turn_id));
        try stepDone(stmt);
    }

    pub fn setSessionCwd(self: Store, id: u64, cwd: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET cwd=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, cwd);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn setSessionModel(self: Store, id: u64, model: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET model=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, model);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn sessionHasBlocks(self: Store, id: u64) Error!bool {
        const stmt = try self.prepare("SELECT 1 FROM blocks WHERE session_id=? LIMIT 1");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteStep,
        };
    }

    pub fn setSessionTitle(self: Store, id: u64, title: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET title=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, title);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// A user-chosen title, locked against later auto-titling.
    pub fn renameSession(self: Store, id: u64, title: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET title=?, title_locked=1 WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, title);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn setSessionEffort(self: Store, id: u64, effort: Effort) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET effort=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, effort.name());
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn setSessionGuestRuntime(self: Store, id: u64, runtime_ms: ?u64) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET guest_max_runtime_ms=? WHERE id=?");
        defer finalize(stmt);
        bindOptionalInt(stmt, 1, runtime_ms);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// The session's guest autocompact threshold: null uses the configured
    /// default, 0 leaves it to the guest.
    pub fn setSessionGuestAutocompact(self: Store, id: u64, tokens: ?u64) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET guest_autocompact_tokens=? WHERE id=?");
        defer finalize(stmt);
        bindOptionalInt(stmt, 1, tokens);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn getSessionGuestAutocompact(self: Store, id: u64) Error!?u64 {
        const stmt = try self.prepare("SELECT guest_autocompact_tokens FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return @intCast(c.sqlite3_column_int64(stmt, 0));
    }

    pub fn getSessionGuestRuntime(self: Store, id: u64) Error!?u64 {
        const stmt = try self.prepare("SELECT guest_max_runtime_ms FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return @intCast(c.sqlite3_column_int64(stmt, 0));
    }

    /// The status gauge's last figures, so a restarted daemon still knows
    /// them: the context size, and a guest's reported window. Null = unknown.
    pub const SessionContext = struct { used: ?u64 = null, guest_limit: ?u64 = null };

    pub fn setSessionContext(self: Store, id: u64, ctx: SessionContext) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET context_used=?, guest_context_limit=? WHERE id=?");
        defer finalize(stmt);
        if (ctx.used) |v| bindInt(stmt, 1, @bitCast(v)) else bindNull(stmt, 1);
        if (ctx.guest_limit) |v| bindInt(stmt, 2, @bitCast(v)) else bindNull(stmt, 2);
        bindInt(stmt, 3, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn getSessionContext(self: Store, id: u64) Error!SessionContext {
        const stmt = try self.prepare("SELECT context_used, guest_context_limit FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        var out: SessionContext = .{};
        if (c.sqlite3_column_type(stmt, 0) != c.SQLITE_NULL) out.used = @bitCast(c.sqlite3_column_int64(stmt, 0));
        if (c.sqlite3_column_type(stmt, 1) != c.SQLITE_NULL) out.guest_limit = @bitCast(c.sqlite3_column_int64(stmt, 1));
        return out;
    }

    pub fn setSessionPlanMode(self: Store, id: u64, enabled: bool) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET plan_mode=? WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, if (enabled) 1 else 0);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    pub fn setCodexThreadId(self: Store, id: u64, thread_id: ?[]const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET codex_thread_id=? WHERE id=?");
        defer finalize(stmt);
        if (thread_id) |value| bindText(stmt, 1, value) else bindNull(stmt, 1);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// Caller owns the returned thread id.
    pub fn getCodexThreadId(self: Store, id: u64) Error!?[]const u8 {
        const stmt = try self.prepare("SELECT codex_thread_id FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return try self.dupeCol(stmt, 0);
    }

    /// What the user had typed but not sent in a session's composer, kept
    /// so it survives clients exiting (detach, reboot); "" when none.
    pub fn setSessionDraft(self: Store, id: u64, text: []const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET draft=? WHERE id=?");
        defer finalize(stmt);
        bindText(stmt, 1, text);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// The attention log keeps this many newest moments.
    pub const attention_kept: u64 = 1000;

    pub const AttentionRow = struct {
        seq: u64,
        at_ms: i64,
        sid: u64,
        kind: []const u8,
        detail: []const u8,

        pub fn deinit(self: AttentionRow, gpa: std.mem.Allocator) void {
            gpa.free(self.kind);
            gpa.free(self.detail);
        }
    };

    /// Record one moment a session needs its user; returns its sequence
    /// number. Sequence numbers only grow (AUTOINCREMENT), so a reader that
    /// remembers the last one it saw can always catch up. Older moments past
    /// `attention_kept` are dropped.
    pub fn addAttention(self: Store, at_ms: i64, sid: u64, kind: []const u8, detail: []const u8) Error!u64 {
        const insert = try self.prepare("INSERT INTO attention(at_ms, session_id, kind, detail) VALUES(?,?,?,?)");
        defer finalize(insert);
        bindInt(insert, 1, at_ms);
        bindInt(insert, 2, @bitCast(sid));
        bindText(insert, 3, kind);
        bindText(insert, 4, detail);
        try stepDone(insert);
        const seq: u64 = @bitCast(c.sqlite3_last_insert_rowid(self.db));
        if (seq > attention_kept) {
            const prune = try self.prepare("DELETE FROM attention WHERE seq <= ?");
            defer finalize(prune);
            bindInt(prune, 1, @bitCast(seq - attention_kept));
            try stepDone(prune);
        }
        return seq;
    }

    /// Up to `limit` moments after `after`, oldest first. Caller frees each
    /// row and the slice.
    pub fn attentionAfter(self: Store, after: u64, limit: u32) Error![]AttentionRow {
        const stmt = try self.prepare("SELECT seq, at_ms, session_id, kind, detail FROM attention WHERE seq > ? ORDER BY seq LIMIT ?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(after));
        bindInt(stmt, 2, limit);
        var out: std.ArrayList(AttentionRow) = .empty;
        errdefer {
            for (out.items) |row| row.deinit(self.gpa);
            out.deinit(self.gpa);
        }
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const kind = try self.dupeCol(stmt, 3);
            errdefer self.gpa.free(kind);
            const detail = try self.dupeCol(stmt, 4);
            errdefer self.gpa.free(detail);
            try out.append(self.gpa, .{
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .at_ms = c.sqlite3_column_int64(stmt, 1),
                .sid = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .kind = kind,
                .detail = detail,
            });
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// The newest moment's sequence number; 0 before the first.
    pub fn lastAttentionSeq(self: Store) Error!u64 {
        const stmt = try self.prepare("SELECT seq FROM sqlite_sequence WHERE name='attention'");
        defer finalize(stmt);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return 0;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return @bitCast(c.sqlite3_column_int64(stmt, 0));
    }

    /// Caller owns the returned text; "" when there is no draft.
    pub fn getSessionDraft(self: Store, id: u64) Error![]const u8 {
        const stmt = try self.prepare("SELECT draft FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return try self.dupeCol(stmt, 0);
    }

    /// The Muse Code session a Marlin session continues; null to start one.
    pub fn setMuseSessionId(self: Store, id: u64, muse_id: ?[]const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET muse_session_id=? WHERE id=?");
        defer finalize(stmt);
        if (muse_id) |value| bindText(stmt, 1, value) else bindNull(stmt, 1);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// Caller owns the returned id.
    pub fn getMuseSessionId(self: Store, id: u64) Error!?[]const u8 {
        const stmt = try self.prepare("SELECT muse_session_id FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return try self.dupeCol(stmt, 0);
    }

    /// The Antigravity (agy) conversation a Marlin session continues; null
    /// to start one.
    pub fn setAgySessionId(self: Store, id: u64, agy_id: ?[]const u8) Error!void {
        const stmt = try self.prepare("UPDATE sessions SET agy_session_id=? WHERE id=?");
        defer finalize(stmt);
        if (agy_id) |value| bindText(stmt, 1, value) else bindNull(stmt, 1);
        bindInt(stmt, 2, @bitCast(id));
        try stepDone(stmt);
    }

    /// Caller owns the returned id.
    pub fn getAgySessionId(self: Store, id: u64) Error!?[]const u8 {
        const stmt = try self.prepare("SELECT agy_session_id FROM sessions WHERE id=?");
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return try self.dupeCol(stmt, 0);
    }

    pub const SessionListing = struct {
        id: u64,
        parent_sid: ?u64,
        kind: proto.SessionKind,
        parent_block_id: ?u64,
        max_rounds: u32,
        title: []const u8,
        title_locked: bool = false,
        cwd: []const u8,
        model: []const u8,
        effort: Effort,
        status: []const u8,
        created_at: i64,
        archived: bool,
        plan_mode: bool,
        approval_mode: ApprovalMode = .default,
        paused: bool = false,
        /// Place in the tab strip; 0 = never moved (see moveRootTab).
        tab_order: i64 = 0,

        pub fn deinit(self: SessionListing, gpa: std.mem.Allocator) void {
            gpa.free(self.title);
            gpa.free(self.cwd);
            gpa.free(self.model);
            gpa.free(self.status);
        }
    };

    fn sessionListingFromRow(self: Store, stmt: *c.sqlite3_stmt) Error!SessionListing {
        const title = try self.dupeCol(stmt, 5);
        errdefer self.gpa.free(title);
        const cwd = try self.dupeCol(stmt, 6);
        errdefer self.gpa.free(cwd);
        const model = try self.dupeCol(stmt, 7);
        errdefer self.gpa.free(model);
        const status = try self.dupeCol(stmt, 9);
        errdefer self.gpa.free(status);
        return .{
            .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
            .parent_sid = columnOptionalU64(stmt, 1),
            .kind = std.meta.stringToEnum(proto.SessionKind, columnText(stmt, 2)) orelse .root,
            .parent_block_id = columnOptionalU64(stmt, 3),
            .max_rounds = @intCast(c.sqlite3_column_int64(stmt, 4)),
            .title = title,
            .cwd = cwd,
            .model = model,
            .effort = Effort.fromName(columnText(stmt, 8)) orelse .auto,
            .status = status,
            .created_at = c.sqlite3_column_int64(stmt, 10),
            .archived = c.sqlite3_column_int64(stmt, 11) != 0,
            .plan_mode = c.sqlite3_column_int64(stmt, 12) != 0,
            .approval_mode = ApprovalMode.parse(columnText(stmt, 13)),
            .tab_order = c.sqlite3_column_int64(stmt, 14),
            .paused = c.sqlite3_column_int64(stmt, 15) != 0,
            .title_locked = c.sqlite3_column_int64(stmt, 16) != 0,
        };
    }

    pub fn sessionIds(self: Store, arena: std.mem.Allocator) Error![]const u64 {
        const stmt = try self.prepare("SELECT id FROM sessions");
        defer finalize(stmt);
        var ids: std.ArrayList(u64) = .empty;
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => return ids.items,
            c.SQLITE_ROW => try ids.append(arena, @bitCast(c.sqlite3_column_int64(stmt, 0))),
            else => return error.SqliteStep,
        };
    }

    /// Sessions, newest hierarchy first. Archived rows are omitted unless
    /// requested. Caller deinits each entry + frees the returned slice.
    pub fn listSessions(self: Store, include_archived: bool) Error![]SessionListing {
        const stmt = try self.prepare(
            \\SELECT s.id, s.parent_sid, s.kind, s.parent_block_id, COALESCE(s.max_rounds, 0),
            \\       s.title, s.cwd, s.model, s.effort, s.status, s.created_at,
            \\       s.archived_at IS NOT NULL, s.plan_mode, s.approval_mode, s.tab_order,
            \\       EXISTS(SELECT 1 FROM session_pauses p WHERE p.session_id=s.id), s.title_locked
            \\FROM sessions s
            \\WHERE (? OR s.archived_at IS NULL)
            \\ORDER BY COALESCE((SELECT p.created_at FROM sessions p WHERE p.id=s.parent_sid), s.created_at) DESC,
            \\         COALESCE(s.parent_sid, s.id) DESC,
            \\         CASE WHEN s.parent_sid IS NULL THEN 0 ELSE 1 END,
            \\         s.created_at ASC, s.id ASC
        );
        defer finalize(stmt);
        bindInt(stmt, 1, if (include_archived) 1 else 0);
        var out: std.ArrayList(SessionListing) = .empty;
        errdefer {
            for (out.items) |s| s.deinit(self.gpa);
            out.deinit(self.gpa);
        }
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const row = try self.sessionListingFromRow(stmt);
            errdefer row.deinit(self.gpa);
            try out.append(self.gpa, row);
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Put root `id` just before root `before` in the tab strip, or last
    /// when `before` is null. Every open root is renumbered 1..N in the new
    /// order, so tabs never moved (tab_order 0), such as ones opened later,
    /// follow by age. Returns the open roots in their new order; the caller
    /// frees it.
    pub fn moveRootTab(self: Store, id: u64, before: ?u64) Error![]u64 {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.execAll("ROLLBACK;") catch {};

        var order: std.ArrayList(u64) = .empty;
        errdefer order.deinit(self.gpa);
        var found: ?usize = null;
        {
            const stmt = try self.prepare(
                \\SELECT id FROM sessions
                \\WHERE parent_sid IS NULL AND kind='root' AND archived_at IS NULL
                \\ORDER BY tab_order=0, tab_order, created_at, id
            );
            defer finalize(stmt);
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) return error.SqliteStep;
                const row_id: u64 = @bitCast(c.sqlite3_column_int64(stmt, 0));
                if (row_id == id) found = order.items.len else try order.append(self.gpa, row_id);
            }
        }
        const was_at = found orelse return error.NotFound;
        var at = order.items.len;
        if (before) |target| {
            at = if (target == id) was_at else std.mem.indexOfScalar(u64, order.items, target) orelse return error.NotFound;
        }
        try order.insert(self.gpa, at, id);

        try self.writeTabOrder(order.items);
        try self.execAll("COMMIT;");
        committed = true;
        return order.toOwnedSlice(self.gpa);
    }

    pub const RootTab = struct { id: u64, cwd: []const u8 };

    /// Open roots in tab order with their working directories. Free with
    /// freeRootTabs.
    pub fn listRootTabs(self: Store) Error![]RootTab {
        const stmt = try self.prepare(
            \\SELECT id, cwd FROM sessions
            \\WHERE parent_sid IS NULL AND kind='root' AND archived_at IS NULL
            \\ORDER BY tab_order=0, tab_order, created_at, id
        );
        defer finalize(stmt);
        var tabs: std.ArrayList(RootTab) = .empty;
        errdefer self.freeRootTabs(tabs.items);
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const cwd = try self.dupeCol(stmt, 1);
            errdefer self.gpa.free(cwd);
            try tabs.append(self.gpa, .{ .id = @bitCast(c.sqlite3_column_int64(stmt, 0)), .cwd = cwd });
        }
        return tabs.toOwnedSlice(self.gpa);
    }

    pub fn freeRootTabs(self: Store, tabs: []const RootTab) void {
        for (tabs) |tab| self.gpa.free(tab.cwd);
        self.gpa.free(tabs);
    }

    /// Give `ids` tab_order 1..N in that order (see moveRootTab).
    pub fn setRootTabOrder(self: Store, ids: []const u64) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.execAll("ROLLBACK;") catch {};
        try self.writeTabOrder(ids);
        try self.execAll("COMMIT;");
        committed = true;
    }

    fn writeTabOrder(self: Store, ids: []const u64) Error!void {
        const update = try self.prepare("UPDATE sessions SET tab_order=? WHERE id=?");
        defer finalize(update);
        for (ids, 1..) |row_id, rank| {
            resetStatement(update);
            bindInt(update, 1, @intCast(rank));
            bindInt(update, 2, @bitCast(row_id));
            try stepDone(update);
        }
    }

    /// Fetch one catalog row without scanning the durable session table.
    /// The caller owns the returned strings via SessionListing.deinit().
    pub fn getSessionListing(self: Store, id: u64) Error!SessionListing {
        const stmt = try self.prepare(
            \\SELECT s.id, s.parent_sid, s.kind, s.parent_block_id, COALESCE(s.max_rounds, 0),
            \\       s.title, s.cwd, s.model, s.effort, s.status, s.created_at,
            \\       s.archived_at IS NOT NULL, s.plan_mode, s.approval_mode, s.tab_order,
            \\       EXISTS(SELECT 1 FROM session_pauses p WHERE p.session_id=s.id), s.title_locked
            \\FROM sessions s WHERE s.id=?
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return self.sessionListingFromRow(stmt);
    }

    /// Fetch a hierarchy for the rare archive/unarchive catalog mutation.
    /// Ordinary single-session changes use getSessionListing and remain O(1).
    pub fn listSessionTree(self: Store, id: u64) Error![]SessionListing {
        const stmt = try self.prepare(
            \\WITH RECURSIVE session_tree(id) AS (
            \\  SELECT id FROM sessions WHERE id=?
            \\  UNION ALL
            \\  SELECT s.id FROM sessions s JOIN session_tree t ON s.parent_sid=t.id
            \\)
            \\SELECT s.id, s.parent_sid, s.kind, s.parent_block_id, COALESCE(s.max_rounds, 0),
            \\       s.title, s.cwd, s.model, s.effort, s.status, s.created_at,
            \\       s.archived_at IS NOT NULL, s.plan_mode, s.approval_mode, s.tab_order,
            \\       EXISTS(SELECT 1 FROM session_pauses p WHERE p.session_id=s.id), s.title_locked
            \\FROM sessions s JOIN session_tree t ON t.id=s.id
            \\ORDER BY CASE WHEN s.parent_sid IS NULL THEN 0 ELSE 1 END,
            \\         s.created_at ASC, s.id ASC
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        var out: std.ArrayList(SessionListing) = .empty;
        errdefer {
            for (out.items) |row| row.deinit(self.gpa);
            out.deinit(self.gpa);
        }
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const row = try self.sessionListingFromRow(stmt);
            errdefer row.deinit(self.gpa);
            try out.append(self.gpa, row);
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Most recently created session id, if any (for `marlin run --continue`).
    pub fn lastSession(self: Store) Error!?u64 {
        const stmt = try self.prepare(
            "SELECT id FROM sessions WHERE parent_sid IS NULL AND archived_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1",
        );
        defer finalize(stmt);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_ROW) return @bitCast(c.sqlite3_column_int64(stmt, 0));
        if (rc == c.SQLITE_DONE) return null;
        return error.SqliteStep;
    }

    /// Fetch one session row. Strings are allocated with gpa; caller frees.
    pub fn getSession(self: Store, id: u64) Error!SessionRow {
        const stmt = try self.prepare(
            "SELECT parent_sid, kind, parent_block_id, COALESCE(max_rounds, 0), title, cwd, model, effort, status, tokens_in, tokens_out, archived_at IS NOT NULL, plan_mode, approval_mode, title_locked FROM sessions WHERE id=?",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return .{
            .id = id,
            .parent_sid = columnOptionalU64(stmt, 0),
            .kind = std.meta.stringToEnum(proto.SessionKind, columnText(stmt, 1)) orelse .root,
            .parent_block_id = columnOptionalU64(stmt, 2),
            .max_rounds = @intCast(c.sqlite3_column_int64(stmt, 3)),
            .title = try self.dupeCol(stmt, 4),
            .cwd = try self.dupeCol(stmt, 5),
            .model = try self.dupeCol(stmt, 6),
            .effort = Effort.fromName(columnText(stmt, 7)) orelse .auto,
            .status = try self.dupeCol(stmt, 8),
            .tokens_in = @intCast(c.sqlite3_column_int64(stmt, 9)),
            .tokens_out = @intCast(c.sqlite3_column_int64(stmt, 10)),
            .archived = c.sqlite3_column_int64(stmt, 11) != 0,
            .plan_mode = c.sqlite3_column_int64(stmt, 12) != 0,
            .approval_mode = ApprovalMode.parse(columnText(stmt, 13)),
            .title_locked = c.sqlite3_column_int64(stmt, 14) != 0,
        };
    }

    pub fn freeSession(self: Store, row: SessionRow) void {
        self.gpa.free(row.title);
        self.gpa.free(row.cwd);
        self.gpa.free(row.model);
        self.gpa.free(row.status);
    }

    // ------------------------------------------------------------ blocks --

    // Only references to authored messages. Capture scope at append time,
    // before a later /cwd can move the session to a different project.
    fn indexPreference(self: Store, blk: block.Block) Error!void {
        const text = switch (blk.body) {
            .user_msg => |m| if (m.synthetic or m.from != null or m.display_text != null or m.attachments.len != 0) return else m.text,
            .steer => |m| if (m.from != null or m.display_text != null or m.attachments.len != 0) return else m.text,
            else => return,
        };
        if (text.len == 0 or text.len > 2048 or text[0] == '/' or text[0] == '!' or std.mem.indexOfAny(u8, text, "\r\n\x1b") != null) return;
        const session = try self.prepare("SELECT cwd FROM sessions WHERE id=? AND kind='root' AND parent_sid IS NULL");
        defer finalize(session);
        bindInt(session, 1, @bitCast(blk.session_id));
        switch (c.sqlite3_step(session)) {
            c.SQLITE_DONE => return,
            c.SQLITE_ROW => {},
            else => return error.SqliteStep,
        }
        const scope = std.fs.path.basename(columnText(session, 0));
        if (scope.len == 0 or scope.len > 128 or std.mem.eql(u8, scope, ".") or std.mem.eql(u8, scope, "..")) return;
        for (scope) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-", ch) == null) return;
        const input = try self.prepare("INSERT INTO meditation_inputs(block_id,scope) VALUES(?,?)");
        defer finalize(input);
        bindInt(input, 1, @bitCast(blk.id));
        bindText(input, 2, scope);
        try stepDone(input);
        const rule = @import("profile.zig").directive(text) orelse return;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(rule, &digest, .{});
        const key = std.fmt.bytesToHex(digest, .lower);
        const insert = try self.prepare("INSERT INTO profile_evidence(block_id,scope,digest) VALUES(?,?,?)");
        defer finalize(insert);
        bindInt(insert, 1, @bitCast(blk.id));
        bindText(insert, 2, scope);
        bindText(insert, 3, &key);
        try stepDone(insert);
    }

    pub const MeditationInput = struct {
        seq: i64,
        sid: u64,
        turn: u64,
        scope: []const u8,
        text: []const u8,
    };

    pub fn meditationEnabled(self: Store) Error!bool {
        return try self.kvGetIntOr("meditation.auto", 1) == 1;
    }

    // The cursor is an insertion sequence, never a clock or a sortable block ID.
    // Count at most one threshold's worth of records on the dispatcher.
    pub fn meditationDue(self: Store, now: i64) Error!bool {
        if (!try self.meditationEnabled() or try self.kvGetInt("meditation.paused") == 1) return false;
        const cursor = try self.kvGetInt("meditation.cursor");
        const threshold = try self.kvGetInt("meditation.count");
        const hours = try self.kvGetInt("meditation.hours");
        const limit = if (threshold > 0) @min(threshold, 100) else 50;
        const stmt = try self.prepare(
            \\SELECT count(*),min(ts) FROM (SELECT b.ts FROM meditation_inputs m JOIN blocks b ON b.id=m.block_id
            \\ WHERE m.seq>? ORDER BY m.seq LIMIT ?)
        );
        defer finalize(stmt);
        bindInt(stmt, 1, cursor);
        bindInt(stmt, 2, limit);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SqliteStep;
        const count = c.sqlite3_column_int64(stmt, 0);
        const interval = if (hours > 0) @min(hours, 720) else 24;
        return count >= limit or (count > 0 and now -| c.sqlite3_column_int64(stmt, 1) >= interval * std.time.ms_per_hour);
    }

    pub fn meditationBatch(self: Store, a: std.mem.Allocator) Error![]const MeditationInput {
        return self.meditationBatchAfter(a, try self.kvGetInt("meditation.cursor"));
    }

    pub fn meditationBatchAfter(self: Store, a: std.mem.Allocator, cursor: i64) Error![]const MeditationInput {
        const stmt = try self.prepare(
            \\SELECT m.seq,b.session_id,b.turn_id,m.scope,CASE WHEN r.decision IS NULL THEN
            \\ coalesce(json_extract(b.body_json,'$.user_msg.text'),json_extract(b.body_json,'$.steer.text')) ELSE '' END
            \\FROM meditation_inputs m JOIN blocks b ON b.id=m.block_id
            \\LEFT JOIN profile_evidence e ON e.block_id=m.block_id
            \\LEFT JOIN profile_reviews r ON r.scope=e.scope AND r.digest=e.digest
            \\WHERE m.seq>? ORDER BY m.seq LIMIT 100
        );
        defer finalize(stmt);
        bindInt(stmt, 1, cursor);
        var rows: std.ArrayList(MeditationInput) = .empty;
        var bytes: usize = 0;
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => break,
            c.SQLITE_ROW => {
                const text = columnText(stmt, 4);
                bytes += text.len;
                if (bytes > 48 * 1024) break;
                try rows.append(a, .{
                    .seq = c.sqlite3_column_int64(stmt, 0),
                    .sid = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                    .turn = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                    .scope = try a.dupe(u8, columnText(stmt, 3)),
                    .text = try a.dupe(u8, text),
                });
            },
            else => return error.SqliteStep,
        };
        return rows.toOwnedSlice(a);
    }

    pub const MeditationSource = struct { seq: i64, rule: []const u8 };

    pub fn finishMeditation(self: Store, through: i64, sources: []const MeditationSource) Error!void {
        const mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(mutex);
        defer c.sqlite3_mutex_leave(mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        errdefer self.execAll("ROLLBACK;") catch {};
        const stmt = try self.prepare("INSERT OR IGNORE INTO meditation_sources(rule,seq) VALUES(?,?)");
        defer finalize(stmt);
        for (sources) |source| {
            defer resetStatement(stmt);
            bindText(stmt, 1, source.rule);
            bindInt(stmt, 2, source.seq);
            try stepDone(stmt);
        }
        try self.kvSetInt("meditation.cursor", through);
        try self.kvSetInt("meditation.discovery", 1);
        try self.execAll("COMMIT;");
    }

    pub fn meditationWhy(self: Store, a: std.mem.Allocator, filter: []const u8) Error![]const u8 {
        const stmt = try self.prepare(
            \\SELECT m.scope,s.rule,b.session_id,b.seq FROM meditation_sources s JOIN meditation_inputs m ON m.seq=s.seq
            \\JOIN blocks b ON b.id=m.block_id WHERE instr(lower(s.rule),lower(?))>0 ORDER BY m.seq DESC,s.rule LIMIT 20
        );
        defer finalize(stmt);
        bindText(stmt, 1, filter);
        var out: std.ArrayList(u8) = .empty;
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => return out.toOwnedSlice(a),
            c.SQLITE_ROW => {
                const handle = @import("../core/session_handle.zig").full(@bitCast(c.sqlite3_column_int64(stmt, 2)));
                try out.print(a, "{s} · learned from {s} #{d}\n{s}\n", .{ columnText(stmt, 0), handle[0..8], c.sqlite3_column_int64(stmt, 3), columnText(stmt, 1) });
            },
            else => return error.SqliteStep,
        };
    }

    pub const Preference = struct {
        scope: []const u8,
        digest: []const u8,
        rule: []const u8,
        count: i64,
        sid: u64,
        seq: i64,
        decision: []const u8,
    };

    pub fn preferences(self: Store, arena: std.mem.Allocator, include_reviewed: bool, filter: []const u8) Error![]const Preference {
        // The single max() selects the newest supporting block in each group.
        const stmt = try self.prepare(
            \\SELECT e.scope,e.digest,coalesce(json_extract(b.body_json,'$.user_msg.text'),json_extract(b.body_json,'$.steer.text')) AS rule,
            \\count(*),b.session_id,b.seq,coalesce(r.decision,CASE WHEN m.seq<=CAST((SELECT value FROM kv WHERE key='meditation.cursor') AS INTEGER) THEN 'processed' ELSE 'pending' END),max(b.ts)
            \\FROM profile_evidence e JOIN blocks b ON b.id=e.block_id
            \\LEFT JOIN profile_reviews r USING(scope,digest)
            \\LEFT JOIN meditation_inputs m ON m.block_id=b.id
            \\WHERE (? OR (r.decision IS NULL AND (m.seq IS NULL OR m.seq>CAST(coalesce((SELECT value FROM kv WHERE key='meditation.cursor'),0) AS INTEGER)))) AND instr(lower(rule),lower(?))>0
            \\GROUP BY e.scope,e.digest ORDER BY count(*) DESC,max(b.ts) DESC,e.scope,e.digest LIMIT 20
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @intFromBool(include_reviewed));
        bindText(stmt, 2, filter);
        var list: std.ArrayList(Preference) = .empty;
        while (true) switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => return list.toOwnedSlice(arena),
            c.SQLITE_ROW => try list.append(arena, .{
                .scope = try arena.dupe(u8, columnText(stmt, 0)),
                .digest = try arena.dupe(u8, columnText(stmt, 1)),
                .rule = try arena.dupe(u8, std.mem.trim(u8, columnText(stmt, 2), " \t\r\n")),
                .count = c.sqlite3_column_int64(stmt, 3),
                .sid = @bitCast(c.sqlite3_column_int64(stmt, 4)),
                .seq = c.sqlite3_column_int64(stmt, 5),
                .decision = try arena.dupe(u8, columnText(stmt, 6)),
            }),
            else => return error.SqliteStep,
        };
    }

    pub fn reviewPreference(self: Store, item: Preference, decision: []const u8) Error!void {
        const stmt = try self.prepare("INSERT INTO profile_reviews(scope,digest,decision) VALUES(?,?,?)");
        defer finalize(stmt);
        bindText(stmt, 1, item.scope);
        bindText(stmt, 2, item.digest);
        bindText(stmt, 3, decision);
        try stepDone(stmt);
    }

    fn insertSearchDocLocked(self: Store, blk: block.Block, text: ?[]const u8) Error!void {
        const searchable = text orelse return;
        const doc_stmt = try self.cachedStatement(
            &self.statements.append_search_doc,
            "INSERT INTO search_docs(block_id, session_id, seq, kind, ts, text) VALUES(?,?,?,?,?,?)",
        );
        defer resetStatement(doc_stmt);
        bindInt(doc_stmt, 1, @bitCast(blk.id));
        bindInt(doc_stmt, 2, @bitCast(blk.session_id));
        bindInt(doc_stmt, 3, @bitCast(blk.seq));
        bindText(doc_stmt, 4, @tagName(blk.kind()));
        bindInt(doc_stmt, 5, blk.ts);
        bindText(doc_stmt, 6, searchable);
        try stepDone(doc_stmt);

        if (self.fts5) {
            const fts_stmt = try self.cachedStatement(
                &self.statements.append_search_fts,
                "INSERT INTO search_fts(rowid, text) VALUES(?,?)",
            );
            defer resetStatement(fts_stmt);
            bindInt(fts_stmt, 1, @bitCast(blk.id));
            bindText(fts_stmt, 2, searchable);
            try stepDone(fts_stmt);
        }
    }

    /// Append a block. body is serialized to JSON here.
    pub fn appendBlock(self: Store, blk: block.Block) Error!void {
        const body_json = std.json.Stringify.valueAlloc(self.gpa, blk.body, .{}) catch
            return error.OutOfMemory;
        defer self.gpa.free(body_json);
        var search_arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer search_arena_state.deinit();
        const search_text = try searchTextAlloc(search_arena_state.allocator(), blk);

        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.execAll("ROLLBACK;") catch {};
        const stmt = try self.cachedStatement(
            &self.statements.append_block,
            "INSERT INTO blocks(id, session_id, turn_id, seq, kind, ts, body_json, covers_to_seq) VALUES(?,?,?,?,?,?,?,?)",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(blk.id));
        bindInt(stmt, 2, @bitCast(blk.session_id));
        bindInt(stmt, 3, @bitCast(blk.turn_id));
        bindInt(stmt, 4, @bitCast(blk.seq));
        bindText(stmt, 5, @tagName(blk.kind()));
        bindInt(stmt, 6, blk.ts);
        bindText(stmt, 7, body_json);
        bindOptionalInt(stmt, 8, compactionCoversToSeq(blk.body));
        try stepDone(stmt);
        try self.insertSearchDocLocked(blk, search_text);
        try self.indexPreference(blk);
        if (blk.body == .steer) {
            try self.appendPausedSteer(blk.session_id, blk.body.steer.text);
            const pending = try self.prepare("DELETE FROM paused_inputs WHERE id=? AND session_id=?");
            defer finalize(pending);
            bindInt(pending, 1, @bitCast(blk.id));
            bindInt(pending, 2, @bitCast(blk.session_id));
            try stepDone(pending);
            for (blk.body.steer.attachments) |attachment| try self.addBlobRef(attachment.hash, blk.id);
        }
        try self.execAll("COMMIT;");
        committed = true;
    }

    /// Persist one oversized tool result as a single crash-consistent unit.
    /// The database mutex is recursive in FULLMUTEX mode; holding it across
    /// BEGIN..COMMIT prevents another daemon thread from interleaving work on
    /// this shared connection inside our transaction.
    pub fn appendBlockWithBlob(
        self: Store,
        blk: block.Block,
        hash: []const u8,
        bytes: []const u8,
    ) Error!void {
        return self.appendBlockWithBlobs(blk, &.{.{ .hash = hash, .bytes = bytes }});
    }

    pub const BlobPayload = struct {
        hash: []const u8,
        bytes: []const u8,
    };

    /// Persist a block and all binary content it references in one SQLite
    /// transaction. A crash can leave neither dangling attachment metadata
    /// nor an unreferenced just-written media blob.
    pub fn appendBlockWithBlobs(
        self: Store,
        blk: block.Block,
        blobs: []const BlobPayload,
    ) Error!void {
        const body_json = std.json.Stringify.valueAlloc(self.gpa, blk.body, .{}) catch
            return error.OutOfMemory;
        defer self.gpa.free(body_json);
        var search_arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer search_arena_state.deinit();
        const search_text = try searchTextAlloc(search_arena_state.allocator(), blk);

        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.execAll("ROLLBACK;") catch {};

        for (blobs) |blob_value| {
            const stmt = try self.prepare(
                \\INSERT INTO blobs(hash, bytes, created_at) VALUES(?,?,?)
                \\ON CONFLICT(hash) DO UPDATE SET
                \\  bytes=excluded.bytes, created_at=excluded.created_at, tombstone=0
                \\WHERE blobs.tombstone=1
            );
            defer finalize(stmt);
            bindText(stmt, 1, blob_value.hash);
            _ = c.sqlite3_bind_blob(stmt, 2, blob_value.bytes.ptr, @intCast(blob_value.bytes.len), static_destructor);
            bindInt(stmt, 3, blk.ts);
            try stepDone(stmt);
        }
        {
            const stmt = try self.cachedStatement(
                &self.statements.append_block,
                "INSERT INTO blocks(id, session_id, turn_id, seq, kind, ts, body_json, covers_to_seq) VALUES(?,?,?,?,?,?,?,?)",
            );
            defer resetStatement(stmt);
            bindInt(stmt, 1, @bitCast(blk.id));
            bindInt(stmt, 2, @bitCast(blk.session_id));
            bindInt(stmt, 3, @bitCast(blk.turn_id));
            bindInt(stmt, 4, @bitCast(blk.seq));
            bindText(stmt, 5, @tagName(blk.kind()));
            bindInt(stmt, 6, blk.ts);
            bindText(stmt, 7, body_json);
            bindOptionalInt(stmt, 8, compactionCoversToSeq(blk.body));
            try stepDone(stmt);
        }
        try self.insertSearchDocLocked(blk, search_text);
        try self.indexPreference(blk);
        for (blobs) |blob_value| {
            const stmt = try self.prepare("INSERT OR IGNORE INTO blob_refs(hash, block_id) VALUES(?,?)");
            defer finalize(stmt);
            bindText(stmt, 1, blob_value.hash);
            bindInt(stmt, 2, @bitCast(blk.id));
            try stepDone(stmt);
        }
        try self.execAll("COMMIT;");
        committed = true;
    }

    pub const LoadedBlock = struct {
        blk: block.Block,
        /// Arena holding all strings referenced by blk.body.
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *LoadedBlock) void {
            self.arena.deinit();
        }
    };

    /// Load blocks for a session with seq >= from_seq, ascending, up to limit.
    /// Caller deinits each LoadedBlock and frees the returned slice.
    pub fn getBlocks(self: Store, session_id: u64, from_seq: u64, limit: u32) Error![]LoadedBlock {
        const stmt = try self.prepare(
            "SELECT id, turn_id, seq, ts, body_json FROM blocks WHERE session_id=? AND seq>=? ORDER BY seq ASC LIMIT ?",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(from_seq));
        bindInt(stmt, 3, @intCast(limit));

        var out: std.ArrayList(LoadedBlock) = .empty;
        errdefer {
            for (out.items) |*lb| lb.deinit();
            out.deinit(self.gpa);
        }
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;

            var arena = std.heap.ArenaAllocator.init(self.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();

            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            // Copy into the arena: sqlite's column memory dies at finalize,
            // and parseFromSliceLeaky returns strings pointing into its input.
            const body_json = try a.dupe(u8, body_ptr[0..body_len]);

            const body = std.json.parseFromSliceLeaky(block.Body, a, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;

            try out.append(self.gpa, .{
                .blk = .{
                    .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                    .session_id = session_id,
                    .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                    .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                    .ts = c.sqlite3_column_int64(stmt, 3),
                    .body = body,
                },
                .arena = arena,
            });
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Parse a block range directly into one caller-owned arena. Turn loops
    /// use this to load an append-only history once instead of constructing
    /// one heap arena per row on every provider round.
    pub fn loadBlocksInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        from_seq: u64,
        limit: u32,
    ) Error!void {
        const stmt = try self.prepare(
            "SELECT id, turn_id, seq, ts, body_json FROM blocks WHERE session_id=? AND seq>=? ORDER BY seq ASC LIMIT ?",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(from_seq));
        bindInt(stmt, 3, @intCast(limit));

        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
        }
    }

    /// One seek on blocks_by_turn, even for a turn spanning many pages.
    pub fn loadTurnPrompt(self: Store, arena: std.mem.Allocator, sid: u64, turn_id: u64) Error!?block.Block {
        const stmt = try self.prepare(
            \\SELECT id, seq, ts, kind, body_json FROM blocks
            \\WHERE session_id=? AND turn_id=? ORDER BY seq LIMIT 1
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(sid));
        bindInt(stmt, 2, @bitCast(turn_id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (!std.mem.eql(u8, columnText(stmt, 3), "user_msg")) return null;
        const body = std.json.parseFromSliceLeaky(block.Body, arena, columnText(stmt, 4), .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch return error.SqliteStep;
        if (body != .user_msg or body.user_msg.synthetic or body.user_msg.from != null) return null;
        return .{
            .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
            .session_id = sid,
            .turn_id = turn_id,
            .seq = @bitCast(c.sqlite3_column_int64(stmt, 1)),
            .ts = c.sqlite3_column_int64(stmt, 2),
            .body = body,
        };
    }

    /// Load one turn's blocks in seq order (OTLP content capture reads the
    /// conversation of the turn it is exporting, nothing before or after).
    pub fn loadTurnBlocksInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        turn_id: u64,
    ) Error!void {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.load_turn_blocks,
            "SELECT id, seq, ts, body_json FROM blocks WHERE session_id=? AND turn_id=? ORDER BY seq ASC",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));

        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const body_ptr = c.sqlite3_column_text(stmt, 3);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 3));
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = turn_id,
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .ts = c.sqlite3_column_int64(stmt, 2),
                .body = body,
            });
        }
    }

    /// Load one forward replay page without first materializing `limit` large
    /// rows. Returns true when another row exists (or the body-byte budget
    /// stopped this page). One first row may exceed max_body_bytes so every
    /// durable block remains reachable.
    pub fn loadForwardPageInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        from_seq: u64,
        limit: u32,
        max_body_bytes: usize,
    ) Error!bool {
        const stmt = try self.prepare(
            "SELECT id, turn_id, seq, ts, body_json FROM blocks WHERE session_id=? AND seq>=? ORDER BY seq ASC LIMIT ?",
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(from_seq));
        bindInt(stmt, 3, @intCast(limit +| 1));

        var loaded: u32 = 0;
        var body_bytes: usize = 0;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) return false;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            if (loaded >= limit) return true;
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            if (loaded > 0 and body_len > max_body_bytes -| body_bytes) return true;
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
            loaded += 1;
            body_bytes +|= body_len;
        }
    }

    /// Load exactly the context-relevant working set: every compaction record
    /// (needed to resolve nested summaries) plus blocks after the greatest
    /// compacted seq. The durable log remains untouched and full replay still
    /// uses loadBlocksInto; turn threads avoid parsing history they will skip.
    pub fn loadContextBlocksInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        limit: u32,
    ) Error!void {
        _ = try self.loadContextBlocksIntoMeasured(null, arena, out, session_id, limit);
    }

    pub fn loadContextBlocksIntoMeasured(
        self: Store,
        io: ?std.Io,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        limit: u32,
    ) Error!ContextLoadStats {
        return self.loadContextBlocksWithListAllocator(io, arena, arena, out, session_id, limit);
    }

    pub fn loadContextBlocksWithListAllocator(
        self: Store,
        io: ?std.Io,
        arena: std.mem.Allocator,
        list_allocator: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        limit: u32,
    ) Error!ContextLoadStats {
        const begin_ns = if (io) |clock_io| std.Io.Timestamp.now(clock_io, .awake).nanoseconds else 0;
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const locked_ns = if (io) |clock_io| std.Io.Timestamp.now(clock_io, .awake).nanoseconds else begin_ns;
        const stmt = try self.cachedStatement(&self.statements.load_context,
            \\WITH frontier(value) AS MATERIALIZED (
            \\  SELECT COALESCE(MAX(covers_to_seq), 0)
            \\  FROM blocks WHERE session_id=? AND kind='compaction'
            \\), latest_plan(value) AS MATERIALIZED (
            \\  SELECT COALESCE(MAX(seq), 0) FROM blocks WHERE session_id=? AND kind='plan'
            \\)
            \\SELECT id, turn_id, seq, ts, body_json
            \\FROM blocks, frontier, latest_plan
            \\WHERE session_id=? AND (kind='compaction' OR seq>frontier.value OR seq=latest_plan.value)
            \\ORDER BY seq ASC LIMIT ?
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(session_id));
        bindInt(stmt, 3, @bitCast(session_id));
        bindInt(stmt, 4, @intCast(limit));

        var rows: u64 = 0;
        var body_bytes: u64 = 0;
        var last_seq: u64 = 0;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            last_seq = @bitCast(c.sqlite3_column_int64(stmt, 2));
            try out.append(list_allocator, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = last_seq,
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
            rows += 1;
            body_bytes +|= body_len;
        }
        const end_ns = if (io) |clock_io| std.Io.Timestamp.now(clock_io, .awake).nanoseconds else locked_ns;
        return .{
            .wait_ms = nsToMs(locked_ns - begin_ns),
            .total_ms = nsToMs(end_ns - begin_ns),
            .rows = rows,
            .body_bytes = body_bytes,
            .vm_steps = @intCast(c.sqlite3_stmt_status(stmt, c.SQLITE_STMTSTATUS_VM_STEP, 1)),
            .last_seq = last_seq,
        };
    }

    pub const LatestPlan = struct {
        items: []const block.PlanItem,
        /// Only unfinished work belongs in the live panel.
        pinned: bool,
    };

    /// Decode the newest durable plan revision for a freshly subscribed
    /// client. This is independent of its bounded transcript replay window.
    pub fn loadLatestPlan(
        self: Store,
        arena: std.mem.Allocator,
        session_id: u64,
    ) Error!?LatestPlan {
        const stmt = try self.prepare(
            \\SELECT body_json FROM blocks
            \\WHERE session_id=? AND kind='plan'
            \\ORDER BY seq DESC LIMIT 1
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        const body_ptr = c.sqlite3_column_text(stmt, 0);
        const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
        const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
            .ignore_unknown_fields = true,
        }) catch return error.SqliteStep;
        return switch (body) {
            .plan => |plan| blk: {
                var complete = plan.items.len > 0;
                for (plan.items) |item| complete = complete and item.status == .completed;
                break :blk .{
                    .items = plan.items,
                    .pinned = !complete,
                };
            },
            else => error.SqliteStep,
        };
    }

    pub const TurnTimeBounds = struct { start_ms: i64, end_ms: i64 };

    /// Durable active-time boundaries for one turn. Plan timers use these to
    /// exclude the wall-clock gap while a session waits for the next prompt.
    pub fn turnTimeBounds(self: Store, session_id: u64, turn_id: u64) Error!?TurnTimeBounds {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.turn_time_bounds,
            "SELECT MIN(ts), MAX(ts) FROM blocks WHERE session_id=? AND turn_id=?",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(turn_id));
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return null;
        return .{
            .start_ms = c.sqlite3_column_int64(stmt, 0),
            .end_ms = c.sqlite3_column_int64(stmt, 1),
        };
    }

    /// Load the newest block window while returning it in transcript order.
    pub fn loadTailInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        limit: u32,
    ) Error!void {
        const stmt = try self.prepare(
            \\SELECT id, turn_id, seq, ts, body_json FROM (
            \\  SELECT id, turn_id, seq, ts, body_json
            \\  FROM blocks WHERE session_id=? ORDER BY seq DESC LIMIT ?
            \\) ORDER BY seq ASC
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @intCast(limit));
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
        }
    }

    /// Load the newest block window strictly before `before_seq`, returning
    /// it in transcript order. This is the backwards-pagination counterpart
    /// to loadTailInto; every request has bounded DB and protocol work.
    pub fn loadTailBeforeInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        before_seq: u64,
        limit: u32,
    ) Error!void {
        const stmt = try self.prepare(
            \\SELECT id, turn_id, seq, ts, body_json FROM (
            \\  SELECT id, turn_id, seq, ts, body_json
            \\  FROM blocks WHERE session_id=? AND seq<? ORDER BY seq DESC LIMIT ?
            \\) ORDER BY seq ASC
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(before_seq));
        bindInt(stmt, 3, @intCast(limit));
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
        }
    }

    /// Recent authored text for Ctrl+R. Fuzzy ranking remains client-side;
    /// this query only provides a bounded, newest-first durable corpus.
    pub fn recentInputs(
        self: Store,
        arena: std.mem.Allocator,
        current_session_id: u64,
        limit: u32,
    ) Error![]const proto.InputHistoryEntry {
        return self.recentInputsScoped(arena, current_session_id, limit, true);
    }

    pub fn recentSessionInputs(self: Store, arena: std.mem.Allocator, sid: u64, limit: u32) Error![]const proto.InputHistoryEntry {
        return self.recentInputsScoped(arena, sid, limit, false);
    }

    fn recentInputsScoped(self: Store, arena: std.mem.Allocator, current_session_id: u64, limit: u32, include_other_sessions: bool) Error![]const proto.InputHistoryEntry {
        const stmt = try self.prepare(
            \\SELECT session_id, seq, ts, text FROM (
            \\  SELECT session_id, seq, ts, text, block_id, 0 AS bucket FROM (
            \\    SELECT session_id, seq, ts, text, block_id FROM search_docs d
            \\    WHERE session_id=? AND kind IN ('user_msg','steer') AND NOT EXISTS (
            \\      SELECT 1 FROM blocks b WHERE b.id=d.block_id AND
            \\      coalesce(json_extract(b.body_json,'$.user_msg.from'),json_extract(b.body_json,'$.steer.from')) IS NOT NULL)
            \\    AND text NOT LIKE '[Message from another Marlin session: %'
            \\    AND text NOT LIKE '[Message from %, the user''s assistant outside Marlin.%'
            \\    ORDER BY ts DESC, block_id DESC LIMIT ?
            \\  )
            \\  UNION ALL
            \\  SELECT session_id, seq, ts, text, block_id, 1 AS bucket FROM (
            \\    SELECT session_id, seq, ts, text, block_id FROM search_docs d
            \\    WHERE session_id<>? AND kind IN ('user_msg','steer') AND NOT EXISTS (
            \\      SELECT 1 FROM blocks b WHERE b.id=d.block_id AND
            \\      coalesce(json_extract(b.body_json,'$.user_msg.from'),json_extract(b.body_json,'$.steer.from')) IS NOT NULL)
            \\    AND text NOT LIKE '[Message from another Marlin session: %'
            \\    AND text NOT LIKE '[Message from %, the user''s assistant outside Marlin.%'
            \\    ORDER BY ts DESC, block_id DESC LIMIT ?
            \\  )
            \\) ORDER BY bucket, ts DESC, block_id DESC LIMIT ?
        );
        defer finalize(stmt);
        const capped_limit = @min(limit, 1024);
        bindInt(stmt, 1, @bitCast(current_session_id));
        bindInt(stmt, 2, @intCast(capped_limit));
        bindInt(stmt, 3, @bitCast(current_session_id));
        bindInt(stmt, 4, if (include_other_sessions) @intCast(capped_limit) else 0);
        bindInt(stmt, 5, @intCast(capped_limit));
        var entries: std.ArrayList(proto.InputHistoryEntry) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            try entries.append(arena, .{
                .sid = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .ts = c.sqlite3_column_int64(stmt, 2),
                .text = try arena.dupe(u8, columnText(stmt, 3)),
            });
        }
        return entries.items;
    }

    /// Search durable rendered text. FTS5 is preferred; search_docs provides
    /// a portable bounded fallback for system SQLite builds without it.
    pub fn search(
        self: Store,
        arena: std.mem.Allocator,
        query: []const u8,
        session_id: u64,
        limit: u32,
    ) Error![]const proto.SearchHit {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0) return &.{};
        const capped_limit = @min(limit, 200);
        if (capped_limit == 0) return &.{};

        const stmt = if (self.fts5) fts: {
            const expression = try ftsQueryAlloc(arena, trimmed);
            const value = expression orelse return &.{};
            const prepared = try self.prepare(
                \\SELECT d.session_id, d.block_id, d.seq, d.ts, d.kind,
                \\       s.title, s.cwd,
                \\       snippet(search_fts, 0, '[', ']', ' … ', 24)
                \\FROM search_fts
                \\JOIN search_docs d ON d.block_id=search_fts.rowid
                \\JOIN sessions s ON s.id=d.session_id
                \\WHERE search_fts MATCH ? AND (?=0 OR d.session_id=?)
                \\ORDER BY bm25(search_fts), d.ts DESC LIMIT ?
            );
            bindText(prepared, 1, value);
            bindInt(prepared, 2, @bitCast(session_id));
            bindInt(prepared, 3, @bitCast(session_id));
            bindInt(prepared, 4, @intCast(capped_limit));
            break :fts prepared;
        } else fallback: {
            const prepared = try self.prepare(
                \\SELECT d.session_id, d.block_id, d.seq, d.ts, d.kind,
                \\       s.title, s.cwd, substr(d.text, 1, 320)
                \\FROM search_docs d JOIN sessions s ON s.id=d.session_id
                \\WHERE (?=0 OR d.session_id=?) AND d.text LIKE '%' || ? || '%' COLLATE NOCASE
                \\ORDER BY d.ts DESC LIMIT ?
            );
            bindInt(prepared, 1, @bitCast(session_id));
            bindInt(prepared, 2, @bitCast(session_id));
            bindText(prepared, 3, trimmed);
            bindInt(prepared, 4, @intCast(capped_limit));
            break :fallback prepared;
        };
        defer finalize(stmt);

        var hits: std.ArrayList(proto.SearchHit) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            try hits.append(arena, .{
                .sid = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .block_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .kind = std.meta.stringToEnum(block.BlockKind, columnText(stmt, 4)) orelse .system_note,
                .title = try arena.dupe(u8, columnText(stmt, 5)),
                .cwd = try arena.dupe(u8, columnText(stmt, 6)),
                .snippet = try arena.dupe(u8, columnText(stmt, 7)),
            });
        }
        return hits.items;
    }

    /// Load a newest suffix directly in DESC order, stopping before parsing
    /// an over-budget older row, then reverse only the bounded result into
    /// transcript order. `before_seq=0` means the live tail.
    pub fn loadTailPageInto(
        self: Store,
        arena: std.mem.Allocator,
        out: *std.ArrayList(block.Block),
        session_id: u64,
        before_seq: u64,
        limit: u32,
        max_body_bytes: usize,
    ) Error!bool {
        const stmt = try self.prepare(
            \\SELECT id, turn_id, seq, ts, body_json FROM blocks
            \\WHERE session_id=? AND (?=0 OR seq<?)
            \\ORDER BY seq DESC LIMIT ?
        );
        defer finalize(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        bindInt(stmt, 2, @bitCast(before_seq));
        bindInt(stmt, 3, @bitCast(before_seq));
        bindInt(stmt, 4, @intCast(limit +| 1));

        const start = out.items.len;
        var loaded: u32 = 0;
        var body_bytes: usize = 0;
        var has_older = false;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.SqliteStep;
            if (loaded >= limit) {
                has_older = true;
                break;
            }
            const body_ptr = c.sqlite3_column_text(stmt, 4);
            const body_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            if (loaded > 0 and body_len > max_body_bytes -| body_bytes) {
                has_older = true;
                break;
            }
            const body_json = try arena.dupe(u8, body_ptr[0..body_len]);
            const body = std.json.parseFromSliceLeaky(block.Body, arena, body_json, .{
                .ignore_unknown_fields = true,
            }) catch return error.SqliteStep;
            try out.append(arena, .{
                .id = @bitCast(c.sqlite3_column_int64(stmt, 0)),
                .session_id = session_id,
                .turn_id = @bitCast(c.sqlite3_column_int64(stmt, 1)),
                .seq = @bitCast(c.sqlite3_column_int64(stmt, 2)),
                .ts = c.sqlite3_column_int64(stmt, 3),
                .body = body,
            });
            loaded += 1;
            body_bytes +|= body_len;
        }
        std.mem.reverse(block.Block, out.items[start..]);
        return has_older;
    }

    /// Highest seq in a session (0 when empty).
    pub fn lastSeq(self: Store, session_id: u64) Error!u64 {
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        defer c.sqlite3_mutex_leave(db_mutex);
        const stmt = try self.cachedStatement(
            &self.statements.last_seq,
            "SELECT COALESCE(MAX(seq),0) FROM blocks WHERE session_id=?",
        );
        defer resetStatement(stmt);
        bindInt(stmt, 1, @bitCast(session_id));
        const rc = c.sqlite3_step(stmt);
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        return @bitCast(c.sqlite3_column_int64(stmt, 0));
    }

    // ------------------------------------------------------------- blobs --

    /// Store bytes content-addressed; returns hex hash (allocated, caller frees).
    /// `now_ms` stamps created_at on first insert (dedup keeps the original).
    pub fn putBlob(self: Store, bytes: []const u8, now_ms: i64) Error![]const u8 {
        const hex = try blobHashAlloc(self.gpa, bytes);
        errdefer self.gpa.free(hex);

        const stmt = try self.prepare(
            \\INSERT INTO blobs(hash, bytes, created_at) VALUES(?,?,?)
            \\ON CONFLICT(hash) DO UPDATE SET
            \\  bytes=excluded.bytes, created_at=excluded.created_at, tombstone=0
            \\WHERE blobs.tombstone=1
        );
        defer finalize(stmt);
        bindText(stmt, 1, hex);
        _ = c.sqlite3_bind_blob(stmt, 2, bytes.ptr, @intCast(bytes.len), static_destructor);
        bindInt(stmt, 3, now_ms);
        try stepDone(stmt);
        return hex;
    }

    pub fn blobHashAlloc(gpa: std.mem.Allocator, bytes: []const u8) Error![]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.fmt.allocPrint(gpa, "{x}", .{&digest}) catch
            return error.OutOfMemory;
    }

    /// Record that `block_id` references blob `hash` (for GC refcounting).
    pub fn addBlobRef(self: Store, hash: []const u8, block_id: u64) Error!void {
        const stmt = try self.prepare("INSERT OR IGNORE INTO blob_refs(hash, block_id) VALUES(?,?)");
        defer finalize(stmt);
        bindText(stmt, 1, hash);
        bindInt(stmt, 2, @bitCast(block_id));
        try stepDone(stmt);
    }

    pub fn hasUserAttachment(self: Store, sid: u64, hash: []const u8) Error!bool {
        const stmt = try self.prepare(
            \\SELECT 1 FROM blob_refs r JOIN blocks b ON b.id=r.block_id
            \\WHERE r.hash=? AND b.session_id=? AND b.kind IN ('user_msg','steer') LIMIT 1
        );
        defer finalize(stmt);
        bindText(stmt, 1, hash);
        bindInt(stmt, 2, @bitCast(sid));
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteStep,
        };
    }

    pub fn getBlob(self: Store, hash: []const u8) Error![]const u8 {
        return self.getBlobAlloc(self.gpa, hash);
    }

    pub fn getBlobAlloc(self: Store, allocator: std.mem.Allocator, hash: []const u8) Error![]const u8 {
        const stmt = try self.prepare("SELECT bytes, tombstone FROM blobs WHERE hash=?");
        defer finalize(stmt);
        bindText(stmt, 1, hash);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.NotFound;
        if (rc != c.SQLITE_ROW) return error.SqliteStep;
        if (c.sqlite3_column_int(stmt, 1) != 0) return error.NotFound;
        const ptr = c.sqlite3_column_blob(stmt, 0);
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        if (len == 0) return try allocator.dupe(u8, "");
        const bytes: [*]const u8 = @ptrCast(ptr.?);
        return try allocator.dupe(u8, bytes[0..len]);
    }

    /// Reclaim unreferenced blobs and, when explicitly requested, demote old
    /// full bodies whose every durable session is idle. The block/ref rows
    /// remain untouched, so scrollback and causal structure stay complete.
    pub fn gc(self: Store, expire_before_ms: ?i64) Error!GcReport {
        return self.gcWithOptions(.{ .expire_before_ms = expire_before_ms });
    }

    pub fn gcWithOptions(self: Store, opts: GcOptions) Error!GcReport {
        // Same discipline as appendBlock: one connection is shared by every
        // daemon thread, so the (recursive) db mutex is held across
        // BEGIN..COMMIT. Without it a turn's appendBlock lands inside this
        // transaction ("cannot start a transaction within a transaction") and
        // its block is lost, and non-transactional status/usage writes join
        // the transaction and die with our ROLLBACK.
        const db_mutex = c.sqlite3_db_mutex(self.db);
        c.sqlite3_mutex_enter(db_mutex);
        var mutex_held = true;
        defer if (mutex_held) c.sqlite3_mutex_leave(db_mutex);
        try self.execAll("BEGIN IMMEDIATE;");
        errdefer self.execAll("ROLLBACK;") catch {};

        const orphan = try self.blobStats(
            "SELECT count(*), COALESCE(sum(length(bytes)),0) FROM blobs " ++
                "WHERE NOT EXISTS (SELECT 1 FROM blob_refs r WHERE r.hash=blobs.hash) AND NOT EXISTS (SELECT 1 FROM pause_media_refs p WHERE p.hash=blobs.hash)",
            null,
        );
        try self.execAll(
            "DELETE FROM blobs WHERE NOT EXISTS " ++
                "(SELECT 1 FROM blob_refs r WHERE r.hash=blobs.hash) AND NOT EXISTS (SELECT 1 FROM pause_media_refs p WHERE p.hash=blobs.hash);",
        );

        var expired = BlobStats{};
        if (opts.expire_before_ms) |cutoff| {
            const eligible =
                "tombstone=0 AND created_at>0 AND created_at<?1 AND NOT EXISTS (SELECT 1 FROM pause_media_refs p WHERE p.hash=blobs.hash) " ++
                "AND EXISTS (SELECT 1 FROM blob_refs r WHERE r.hash=blobs.hash) " ++
                "AND NOT EXISTS (SELECT 1 FROM blob_refs r " ++
                "JOIN blocks b ON b.id=r.block_id " ++
                "JOIN sessions s ON s.id=b.session_id " ++
                "WHERE r.hash=blobs.hash AND " ++
                "(b.ts>=?1 OR s.status IN ('running','awaiting_approval') OR EXISTS (SELECT 1 FROM session_pauses p WHERE p.session_id=s.id)))";
            expired = try self.blobStats(
                "SELECT count(*), COALESCE(sum(length(bytes)),0) FROM blobs WHERE " ++ eligible,
                cutoff,
            );
            const stmt = try self.prepare(
                "UPDATE blobs SET bytes=X'', tombstone=1 WHERE " ++ eligible,
            );
            defer finalize(stmt);
            bindInt(stmt, 1, cutoff);
            try stepDone(stmt);
        }

        var pruned_telemetry_turns: u64 = 0;
        if (opts.telemetry_before_ms) |cutoff| {
            // Child tables reference telemetry_turns without ON DELETE CASCADE
            // while PRAGMA foreign_keys=ON, so delete rounds and tools first.
            const skip_flag: i64 = if (opts.skip_unexported_telemetry) 1 else 0;
            const filter = "ended_at_ms IS NOT NULL AND ended_at_ms<?1 AND (?2=0 OR exported_at_ms IS NOT NULL)";
            {
                const stmt = try self.prepare(
                    "DELETE FROM telemetry_rounds WHERE EXISTS (" ++
                        "SELECT 1 FROM telemetry_turns t WHERE t.session_id=telemetry_rounds.session_id " ++
                        "AND t.turn_id=telemetry_rounds.turn_id AND " ++ filter ++ ")",
                );
                defer finalize(stmt);
                bindInt(stmt, 1, cutoff);
                bindInt(stmt, 2, skip_flag);
                try stepDone(stmt);
            }
            {
                const stmt = try self.prepare(
                    "DELETE FROM telemetry_tools WHERE EXISTS (" ++
                        "SELECT 1 FROM telemetry_turns t WHERE t.session_id=telemetry_tools.session_id " ++
                        "AND t.turn_id=telemetry_tools.turn_id AND " ++ filter ++ ")",
                );
                defer finalize(stmt);
                bindInt(stmt, 1, cutoff);
                bindInt(stmt, 2, skip_flag);
                try stepDone(stmt);
            }
            {
                const stmt = try self.prepare("DELETE FROM telemetry_turns WHERE " ++ filter);
                defer finalize(stmt);
                bindInt(stmt, 1, cutoff);
                bindInt(stmt, 2, skip_flag);
                try stepDone(stmt);
                const changes = c.sqlite3_changes(self.db);
                if (changes > 0) pruned_telemetry_turns = @intCast(changes);
            }
        }

        try self.execAll("COMMIT;");
        c.sqlite3_mutex_leave(db_mutex);
        mutex_held = false;
        // These maintenance operations are deliberately outside the write
        // transaction so normal daemon work is not held behind them.
        try self.execAll("PRAGMA incremental_vacuum;");
        try self.execAll("PRAGMA wal_checkpoint(PASSIVE);");
        return .{
            .orphan_blobs = orphan.count,
            .expired_blobs = expired.count,
            .bytes_reclaimed = orphan.bytes +| expired.bytes,
            .pruned_telemetry_turns = pruned_telemetry_turns,
        };
    }

    // ----------------------------------------------------------- helpers --

    pub fn prepare(self: Store, comptime sql: [:0]const u8) Error!*c.sqlite3_stmt {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK)
            return error.SqlitePrepare;
        return stmt.?;
    }

    /// Caller holds sqlite3_db_mutex: cached statements are connection-wide
    /// and must never have their bindings interleaved by another turn thread.
    fn cachedStatement(
        self: Store,
        slot: *?*c.sqlite3_stmt,
        comptime sql: [:0]const u8,
    ) Error!*c.sqlite3_stmt {
        if (slot.* == null) slot.* = try self.prepare(sql);
        return slot.*.?;
    }

    fn dupeCol(self: Store, stmt: *c.sqlite3_stmt, col: c_int) Error![]const u8 {
        const ptr = c.sqlite3_column_text(stmt, col);
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
        return self.gpa.dupe(u8, ptr[0..len]);
    }

    const BlobStats = struct { count: u64 = 0, bytes: u64 = 0 };

    fn blobStats(self: Store, comptime sql: [:0]const u8, cutoff: ?i64) Error!BlobStats {
        const stmt = try self.prepare(sql);
        defer finalize(stmt);
        if (cutoff) |value| bindInt(stmt, 1, value);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SqliteStep;
        return .{
            .count = @intCast(c.sqlite3_column_int64(stmt, 0)),
            .bytes = @intCast(c.sqlite3_column_int64(stmt, 1)),
        };
    }
};

const max_search_text_bytes: usize = 256 * 1024;

fn ftsQueryAlloc(allocator: std.mem.Allocator, query: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(allocator, ' ');
        try out.append(allocator, '"');
        for (word) |byte| {
            if (byte == '"') try out.append(allocator, '"');
            try out.append(allocator, byte);
        }
        try out.appendSlice(allocator, "\"*");
    }
    return if (out.items.len > 0) out.items else null;
}

fn compactionCoversToSeq(body: block.Body) ?u64 {
    return switch (body) {
        .compaction => |value| value.covers_to_seq,
        else => null,
    };
}

fn appendSearchPart(out: *std.ArrayList(u8), allocator: std.mem.Allocator, part: []const u8) !void {
    if (part.len == 0 or out.items.len >= max_search_text_bytes) return;
    if (out.items.len > 0) try out.append(allocator, '\n');
    const available = max_search_text_bytes - out.items.len;
    try out.appendSlice(allocator, part[0..@min(part.len, available)]);
}

/// Project a durable block into the text users actually saw. Binary payloads,
/// blob bodies, and synthetic compaction rehydration are deliberately absent.
fn searchTextAlloc(allocator: std.mem.Allocator, blk: block.Block) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (blk.body) {
        .user_msg => |user| {
            if (user.synthetic) return null;
            try appendSearchPart(&out, allocator, user.display_text orelse user.text);
            for (user.attachments) |attachment| try appendSearchPart(&out, allocator, attachment.name);
        },
        .assistant_msg => |assistant| try appendSearchPart(&out, allocator, assistant.text),
        .reasoning => |reasoning| try appendSearchPart(&out, allocator, reasoning.text),
        .steer => |steer| {
            try appendSearchPart(&out, allocator, steer.display_text orelse steer.text);
            for (steer.attachments) |attachment| try appendSearchPart(&out, allocator, attachment.name);
        },
        .tool_call => |call| {
            try appendSearchPart(&out, allocator, call.name);
            try appendSearchPart(&out, allocator, call.args_json);
        },
        .tool_result => |result| {
            try appendSearchPart(&out, allocator, result.inline_body);
            for (result.attachments) |attachment| try appendSearchPart(&out, allocator, attachment.name);
        },
        .plan => |plan| for (plan.items) |item| try appendSearchPart(&out, allocator, item.step),
        .compaction => |compaction| try appendSearchPart(&out, allocator, compaction.summary),
        .system_note => |note| try appendSearchPart(&out, allocator, note.text),
        .shell_transcript => |shell| try appendSearchPart(&out, allocator, shell.text),
        .approval => return null,
    }
    return if (out.items.len > 0) out.items else null;
}

const StatementCache = struct {
    append_block: ?*c.sqlite3_stmt = null,
    append_search_doc: ?*c.sqlite3_stmt = null,
    append_search_fts: ?*c.sqlite3_stmt = null,
    set_session_status: ?*c.sqlite3_stmt = null,
    update_session_usage: ?*c.sqlite3_stmt = null,
    load_context: ?*c.sqlite3_stmt = null,
    telemetry_begin_turn: ?*c.sqlite3_stmt = null,
    telemetry_finish_turn: ?*c.sqlite3_stmt = null,
    telemetry_record_round: ?*c.sqlite3_stmt = null,
    telemetry_record_tool: ?*c.sqlite3_stmt = null,
    load_turn_blocks: ?*c.sqlite3_stmt = null,
    turn_time_bounds: ?*c.sqlite3_stmt = null,
    last_seq: ?*c.sqlite3_stmt = null,

    fn deinit(self: *StatementCache) void {
        inline for (.{
            self.append_block,
            self.append_search_doc,
            self.append_search_fts,
            self.set_session_status,
            self.update_session_usage,
            self.load_context,
            self.telemetry_begin_turn,
            self.telemetry_finish_turn,
            self.telemetry_record_round,
            self.telemetry_record_tool,
            self.load_turn_blocks,
            self.turn_time_bounds,
            self.last_seq,
        }) |stmt|
            if (stmt) |value| finalize(value);
        self.* = undefined;
    }
};

pub fn finalize(stmt: *c.sqlite3_stmt) void {
    _ = c.sqlite3_finalize(stmt);
}

fn resetStatement(stmt: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(stmt);
    _ = c.sqlite3_clear_bindings(stmt);
}

pub fn columnText(stmt: *c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    return ptr[0..len];
}

fn dupeColumn(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) Error![]const u8 {
    const value = columnText(stmt, col);
    return allocator.dupe(u8, value) catch error.OutOfMemory;
}

fn nsToMs(ns: i96) u64 {
    if (ns <= 0) return 0;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn sortDurations(values: *std.ArrayList(u64)) void {
    std.mem.sortUnstable(u64, values.items, {}, struct {
        fn lessThan(_: void, a: u64, b: u64) bool {
            return a < b;
        }
    }.lessThan);
}

fn percentile(sorted: []const u64, p: u64) u64 {
    if (sorted.len == 0) return 0;
    const rank = @divFloor(sorted.len * p + 99, 100);
    return sorted[@max(rank, 1) - 1];
}

fn columnOptionalU64(stmt: *c.sqlite3_stmt, col: c_int) ?u64 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    return @bitCast(c.sqlite3_column_int64(stmt, col));
}

fn bindOptionalInt(stmt: *c.sqlite3_stmt, idx: c_int, value: ?u64) void {
    if (value) |number| {
        bindInt(stmt, idx, @bitCast(number));
    } else {
        bindNull(stmt, idx);
    }
}

pub fn bindInt(stmt: *c.sqlite3_stmt, idx: c_int, v: i64) void {
    _ = c.sqlite3_bind_int64(stmt, idx, v);
}

fn bindNull(stmt: *c.sqlite3_stmt, idx: c_int) void {
    _ = c.sqlite3_bind_null(stmt, idx);
}

fn bindText(stmt: *c.sqlite3_stmt, idx: c_int, s: []const u8) void {
    _ = c.sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), static_destructor);
}

fn stepDone(stmt: *c.sqlite3_stmt) Error!void {
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStep;
}

/// Resolve the default DB path: $XDG_STATE_HOME/marlin/marlin.db or
/// ~/.local/state/marlin/marlin.db. Creates directories. Caller frees.
pub fn defaultDbPath(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) ![:0]u8 {
    var state_home_owned: ?[]u8 = null;
    defer if (state_home_owned) |s| gpa.free(s);
    const state_home: []const u8 = blk: {
        if (environ.get("XDG_STATE_HOME")) |x| {
            if (x.len > 0) break :blk x;
        }
        const home = environ.get("HOME") orelse return error.NoHome;
        state_home_owned = try std.fs.path.join(gpa, &.{ home, ".local", "state" });
        break :blk state_home_owned.?;
    };
    const dir = try std.fs.path.join(gpa, &.{ state_home, "marlin" });
    defer gpa.free(dir);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    chmodPath(dir, 0o700);
    return std.fmt.allocPrintSentinel(gpa, "{s}/marlin.db", .{dir}, 0);
}

fn chmodPath(path: []const u8, mode: std.c.mode_t) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = std.c.chmod(z, mode);
}

fn chmodDbFiles(path: [:0]const u8) void {
    _ = std.c.chmod(path, 0o600);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
        const side = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ path, suffix }, 0) catch continue;
        _ = std.c.chmod(side, 0o600);
    }
}

// ---------------------------------------------------------------- tests --
