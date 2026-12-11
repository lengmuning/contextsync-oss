export interface Env {
  DB: D1Database;
  SYNC_ROOM: DurableObjectNamespace;
  AUTH_TOKEN: string;
  MAX_MESSAGE_BYTES?: string;
}

// 常量时间比较 token：先各自做 SHA-256 摘要，长度一致后逐字节异或，避免按前缀逐字符猜测。
async function safeEqual(a: string, b: string): Promise<boolean> {
  const enc = new TextEncoder();
  const [da, db] = await Promise.all([crypto.subtle.digest("SHA-256", enc.encode(a)), crypto.subtle.digest("SHA-256", enc.encode(b))]);
  const x = new Uint8Array(da), y = new Uint8Array(db);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

const json = (value: unknown, status = 200) => new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
const rpcResult = (id: unknown, text: string) => json({ jsonrpc: "2.0", id: id ?? null, result: { content: [{ type: "text", text }] } });
const rpcError = (id: unknown, code: number, message: string, status = 200) => json({ jsonrpc: "2.0", id: id ?? null, error: { code, message } }, status);

// ---------------------------------------------------------------------------
// 事件校验与规范化
//
// 所有进入系统的事件（WebSocket 或 /mcp）都先经过这里：类型不对的字段被纠正或拒绝，
// 保证后续写库不会因为某条“毒丸”数据同步抛错、反复重试把整个房间卡死。
// ---------------------------------------------------------------------------

type ContextEvent = {
  type: "context.event";
  event_id: string; project_id: string; machine_id: string; agent_name: string;
  session_id: string | null; thread_id: string | null; parent_session_id: string | null; is_main_thread: number;
  repo_remote: string | null; branch: string | null; commit_sha: string | null;
  summary: string; files_changed: string[]; next_steps: string; created_at: string;
};
type DeleteEvent = {
  type: "context.delete";
  event_id: string; project_id: string; session_id: string | null; scope: "project" | "session"; machine_id: string; created_at: string;
};
type SyncEvent = ContextEvent | DeleteEvent;
type Normalized = { ok: true; event: SyncEvent } | { ok: false; error: string };

const str = (v: unknown, max = 512): string | null => (typeof v === "string" && v.length > 0 ? v.slice(0, max) : null);

// 时间戳上限钳制到服务端当前时间（预留 5 秒容忍轻微时钟漂移）：
// 防止某台系统时间偏快的机器发起删除或写入未来时间戳后，把后续其它正常机器的新事件静默吞掉。
function isoDate(v: unknown): string {
  const maxTime = Date.now() + 5_000;
  if (typeof v === "string" || typeof v === "number") {
    const d = new Date(v);
    if (!Number.isNaN(d.getTime())) return new Date(Math.min(d.getTime(), maxTime)).toISOString();
  }
  return new Date().toISOString();
}

function filesList(v: unknown): string[] {
  let list: unknown = v;
  if (typeof v === "string") { try { list = JSON.parse(v); } catch { list = []; } }
  return Array.isArray(list) ? list.filter((x): x is string => typeof x === "string").map(x => x.slice(0, 1024)).slice(0, 100) : [];
}

export function normalizeEvent(raw: unknown, projectID?: string): Normalized {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return { ok: false, error: "event must be an object" };
  const e = raw as Record<string, unknown>;
  const eventID = str(e.event_id, 128), project = str(e.project_id, 256);
  if (!eventID) return { ok: false, error: "event_id is required" };
  if (!project) return { ok: false, error: "project_id is required" };
  if (projectID !== undefined && project !== projectID) return { ok: false, error: "project_id does not match this room" };
  const sessionID = str(e.session_id, 256);
  const createdAt = isoDate(e.created_at);
  const machineID = str(e.machine_id, 128) ?? "";

  if (e.type === "context.delete") {
    const scope = e.scope === "session" ? "session" : e.scope === "project" ? "project" : null;
    if (!scope) return { ok: false, error: "scope must be project or session" };
    if (scope === "session" && !sessionID) return { ok: false, error: "session_id is required for session deletion" };
    return { ok: true, event: { type: "context.delete", event_id: eventID, project_id: project, session_id: sessionID, scope, machine_id: machineID, created_at: createdAt } };
  }
  if (e.type !== undefined && e.type !== "context.event") return { ok: false, error: "unknown event type" };
  const summary = typeof e.summary === "string" ? e.summary.slice(0, 8192) : "";
  if (!summary) return { ok: false, error: "summary is required" };
  const parent = str(e.parent_session_id, 256);
  const mainRaw = e.is_main_thread;
  const isMain = typeof mainRaw === "boolean" ? (mainRaw ? 1 : 0) : typeof mainRaw === "number" ? (mainRaw ? 1 : 0) : (parent ? 0 : 1);
  return {
    ok: true,
    event: {
      type: "context.event", event_id: eventID, project_id: project, machine_id: machineID,
      agent_name: str(e.agent_name, 128) ?? "unknown",
      session_id: sessionID, thread_id: str(e.thread_id, 256), parent_session_id: parent, is_main_thread: isMain,
      repo_remote: str(e.repo_remote, 1024), branch: str(e.branch, 256), commit_sha: str(e.commit_sha, 64),
      summary, files_changed: filesList(e.files_changed), next_steps: typeof e.next_steps === "string" ? e.next_steps.slice(0, 8192) : "",
      created_at: createdAt,
    },
  };
}

// ---------------------------------------------------------------------------
// D1 读写
//
// 删除使用“水位线”语义：删除只作用于 created_at <= deleted_up_to 的事件，
// 并在 deletion_marks 记录水位线；之后迟到的、比水位线更早的事件不会再写入（不会“复活”）。
// 时间比较统一用 julianday()，避免不同精度的 ISO 字符串按字典序比较出错。
// ---------------------------------------------------------------------------

const initializedDatabases = new WeakSet<D1Database>();
const initializingDatabases = new WeakMap<D1Database, Promise<void>>();

async function ensureSchema(database: D1Database): Promise<void> {
  if (initializedDatabases.has(database)) return;
  let pending = initializingDatabases.get(database);
  if (!pending) {
    pending = (async () => {
      await database.batch([
        database.prepare(
          `CREATE TABLE IF NOT EXISTS context_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            event_id TEXT NOT NULL UNIQUE,
            project_id TEXT NOT NULL,
            machine_id TEXT NOT NULL,
            agent_name TEXT NOT NULL,
            session_id TEXT,
            thread_id TEXT,
            parent_session_id TEXT,
            is_main_thread INTEGER NOT NULL DEFAULT 1,
            repo_remote TEXT,
            branch TEXT,
            commit_sha TEXT,
            summary TEXT NOT NULL,
            files_changed TEXT NOT NULL DEFAULT '[]',
            next_steps TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL,
            deleted_at TEXT,
            deleted_by TEXT
          )`
        ),
        database.prepare("CREATE INDEX IF NOT EXISTS idx_context_project_id ON context_logs(project_id, id DESC)"),
        database.prepare(
          `CREATE TABLE IF NOT EXISTS deletion_marks (
            project_id TEXT NOT NULL,
            session_id TEXT NOT NULL DEFAULT '',
            deleted_up_to TEXT NOT NULL,
            PRIMARY KEY (project_id, session_id)
          )`
        )
      ]);
      initializedDatabases.add(database);
    })().finally(() => {
      initializingDatabases.delete(database);
    });
    initializingDatabases.set(database, pending);
  }
  await pending;
}

function insertStatement(db: D1Database, ev: ContextEvent): D1PreparedStatement {
  return db.prepare(
    `INSERT OR IGNORE INTO context_logs(event_id, project_id, machine_id, agent_name, session_id, thread_id, parent_session_id, is_main_thread,
       repo_remote, branch, commit_sha, summary, files_changed, next_steps, created_at)
     SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15
     WHERE NOT EXISTS (
       SELECT 1 FROM deletion_marks m
       WHERE m.project_id = ?2 AND (m.session_id = '' OR m.session_id = COALESCE(?5, ''))
         AND julianday(?15) <= julianday(m.deleted_up_to))`
  ).bind(ev.event_id, ev.project_id, ev.machine_id, ev.agent_name, ev.session_id, ev.thread_id, ev.parent_session_id, ev.is_main_thread,
    ev.repo_remote, ev.branch, ev.commit_sha, ev.summary, JSON.stringify(ev.files_changed), ev.next_steps, ev.created_at);
}

function deleteStatements(db: D1Database, ev: DeleteEvent): D1PreparedStatement[] {
  const deletedBy = ev.machine_id || "unknown";
  const now = new Date().toISOString();
  const markSession = ev.scope === "session" ? ev.session_id ?? "" : "";
  const update = ev.scope === "project"
    ? db.prepare("UPDATE context_logs SET deleted_at = ?1, deleted_by = ?2 WHERE project_id = ?3 AND deleted_at IS NULL AND julianday(created_at) <= julianday(?4)")
        .bind(now, deletedBy, ev.project_id, ev.created_at)
    : db.prepare("UPDATE context_logs SET deleted_at = ?1, deleted_by = ?2 WHERE project_id = ?3 AND session_id = ?4 AND deleted_at IS NULL AND julianday(created_at) <= julianday(?5)")
        .bind(now, deletedBy, ev.project_id, ev.session_id, ev.created_at);
  const mark = db.prepare(
    `INSERT INTO deletion_marks(project_id, session_id, deleted_up_to) VALUES(?1, ?2, ?3)
     ON CONFLICT(project_id, session_id) DO UPDATE SET deleted_up_to =
       CASE WHEN julianday(excluded.deleted_up_to) > julianday(deletion_marks.deleted_up_to) THEN excluded.deleted_up_to ELSE deletion_marks.deleted_up_to END`
  ).bind(ev.project_id, markSession, ev.created_at);
  return [update, mark];
}

// ---------------------------------------------------------------------------
// Worker 入口
// ---------------------------------------------------------------------------

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    if (!env.AUTH_TOKEN || !(await safeEqual(request.headers.get("authorization") ?? "", `Bearer ${env.AUTH_TOKEN}`))) return json({ error: "unauthorized" }, 401);
    const url = new URL(request.url);
    if (url.pathname === "/ws") {
      if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") return json({ error: "websocket required" }, 426);
      const project = url.searchParams.get("project_id");
      if (!project) return json({ error: "project_id required" }, 400);
      return env.SYNC_ROOM.get(env.SYNC_ROOM.idFromName(project)).fetch(request);
    }
    if (url.pathname !== "/mcp") return json({ error: "not found" }, 404);
    if (request.method !== "POST") return json({ error: "POST required" }, 405);
    let rpc: any;
    try { rpc = await request.json(); } catch { return rpcError(null, -32700, "Parse error", 400); }
    if (!rpc || typeof rpc !== "object" || Array.isArray(rpc) || typeof rpc.method !== "string") return rpcError(rpc?.id, -32600, "Invalid request", 400);
    if (rpc.method === "initialize") return json({ jsonrpc: "2.0", id: rpc.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "ContextSync OSS Cloud", version: "0.1.0" } } });
    if (rpc.method === "tools/list") {
      const tool = (name: string, description: string) => ({ name, description, inputSchema: { type: "object" } });
      return json({ jsonrpc: "2.0", id: rpc.id, result: { tools: [
        tool("sync_push", "Persist a context event"),
        tool("sync_pull", "Read recent context events of a project"),
        tool("deletion_marks", "Read deletion watermarks of a project"),
        tool("project_delete_request", "Soft-delete project context after confirmation"),
        tool("session_delete_request", "Soft-delete session context after confirmation"),
      ] } });
    }
    if (rpc.method === "tools/call") return handleTool(rpc, env);
    return rpcError(rpc.id, -32601, "Method not found");
  },
};

async function handleTool(rpc: any, env: Env): Promise<Response> {
  const name = rpc.params?.name;
  const args = rpc.params?.arguments && typeof rpc.params.arguments === "object" ? rpc.params.arguments : {};
  const projectID = str(args.project_id, 256);

  if (name === "sync_pull") {
    if (!projectID) return rpcError(rpc.id, -32602, "project_id is required");
    await ensureSchema(env.DB);
    const parsed = Number.parseInt(String(args.limit ?? "10"), 10);
    const limit = Number.isFinite(parsed) ? Math.min(Math.max(parsed, 1), 100) : 10;
    const rows = await env.DB.prepare("SELECT * FROM context_logs WHERE project_id = ? AND deleted_at IS NULL ORDER BY id DESC LIMIT ?").bind(projectID, limit).all();
    return rpcResult(rpc.id, JSON.stringify(rows.results));
  }
  if (name === "deletion_marks") {
    if (!projectID) return rpcError(rpc.id, -32602, "project_id is required");
    await ensureSchema(env.DB);
    const rows = await env.DB.prepare("SELECT session_id, deleted_up_to FROM deletion_marks WHERE project_id = ?").bind(projectID).all();
    return rpcResult(rpc.id, JSON.stringify(rows.results));
  }
  // 写入与删除都交给该项目的 SyncRoom 执行：与 WebSocket 写入走同一条路径，并实时广播给已连接的客户端。
  let event: unknown;
  if (name === "sync_push") event = { ...args, type: "context.event", event_id: args.event_id ?? crypto.randomUUID() };
  else if (name === "project_delete_request" || name === "session_delete_request") {
    event = { type: "context.delete", event_id: crypto.randomUUID(), project_id: projectID, session_id: args.session_id,
      scope: name === "project_delete_request" ? "project" : "session", machine_id: "mcp", created_at: new Date().toISOString() };
  } else return rpcError(rpc.id, -32602, "Unknown tool");

  const normalized = normalizeEvent(event);
  if (!normalized.ok) return rpcError(rpc.id, -32602, normalized.error);
  const room = env.SYNC_ROOM.get(env.SYNC_ROOM.idFromName(normalized.event.project_id));
  const response = await room.fetch("https://sync-room/internal/apply", { method: "POST", body: JSON.stringify(normalized.event) });
  if (!response.ok) return rpcError(rpc.id, -32603, `apply failed: ${response.status}`);
  return rpcResult(rpc.id, normalized.event.type === "context.delete" ? "deletion applied" : "stored");
}

// ---------------------------------------------------------------------------
// SyncRoom：每个项目一个 Durable Object
//
// - 使用可休眠 WebSocket（state.acceptWebSocket）：空闲时 DO 可以休眠，不再按连接时长持续计费。
// - flushing 互斥锁保证同一时间只有一个批次在写库，防止 D1 慢响应或逐条重试期间并发重入导致事件乱序。
// - 正常 500ms 批次只走内存（零 DO 存储写入，节省免费额度）；仅在 D1 不可用进入退避重试时，
//   将待重试队列写入 DO 存储并注册 Alarm，防止长退避期间 DO 休眠或驱逐丢失队列。
// - 失败处理：整批失败时逐条重试定位“毒丸”；能单独定位到的坏数据直接拒绝（accepted: false），
//   全部失败视为 D1 暂时不可用，指数退避重试（0.5s → 30s）。
// ---------------------------------------------------------------------------

type Pending = { event: SyncEvent; sourceConnID: string | null; attempts: number };
type SocketAttachment = { projectID?: string; connID?: string };

export class SyncRoom {
  private state: DurableObjectState;
  private env: Env;
  private pending: Pending[] = [];
  private flushTimer?: ReturnType<typeof setTimeout>;
  private flushing = false;
  private persistedRetry = false;
  private retryDelay = 500;

  private static readonly maxConnections = 20;
  private static readonly maxAttempts = 5;
  private static readonly maxRetryDelay = 30_000;
  private static readonly retryStorageKey = "retryPending";

  constructor(state: DurableObjectState, env: Env) {
    this.state = state;
    this.env = env;
    this.state.blockConcurrencyWhile(async () => {
      const saved = await this.state.storage.get<Pending[]>(SyncRoom.retryStorageKey);
      if (Array.isArray(saved) && saved.length > 0) {
        this.pending = saved;
        this.persistedRetry = true;
      }
    });
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/internal/apply") return this.applyNow(await request.json());

    const projectID = url.searchParams.get("project_id") ?? "";
    if (this.state.getWebSockets().length >= SyncRoom.maxConnections) return new Response("too many connections", { status: 429 });
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair) as [WebSocket, WebSocket];
    this.state.acceptWebSocket(server);
    server.serializeAttachment({ projectID, connID: crypto.randomUUID() } satisfies SocketAttachment);
    return new Response(null, { status: 101, webSocket: client });
  }

  async alarm() {
    await this.flush();
  }

  async webSocketMessage(ws: WebSocket, data: string | ArrayBuffer) {
    const text = typeof data === "string" ? data : new TextDecoder().decode(data);
    const maxBytes = Number(this.env.MAX_MESSAGE_BYTES ?? 32768);
    if (new TextEncoder().encode(text).byteLength > maxBytes) { ws.close(1009, "message too large"); return; }
    let raw: unknown;
    try { raw = JSON.parse(text); } catch { ws.close(1003, "invalid json"); return; }
    const attachment = ws.deserializeAttachment() as SocketAttachment | null;
    const projectID = attachment?.projectID ?? "";
    const normalized = normalizeEvent(raw, projectID);
    if (!normalized.ok) {
      // 明确拒绝而不是静默丢弃：客户端据此停止重发，并把这条事件转为仅本机保存。
      const eventID = (raw as any)?.event_id;
      if (typeof eventID === "string") this.send(ws, { event_id: eventID, accepted: false, retryable: false, error: normalized.error });
      return;
    }
    this.pending.push({ event: normalized.event, sourceConnID: attachment?.connID ?? null, attempts: 0 });
    this.schedule(500);
  }

  async webSocketClose(ws: WebSocket, code: number, reason: string) {
    try { ws.close(code, reason); } catch { /* 已关闭 */ }
  }

  async webSocketError(ws: WebSocket) {
    try { ws.close(1011, "error"); } catch { /* 已关闭 */ }
  }

  /// /mcp 的写入与删除：先冲刷已入队的内存事件以保持先后顺序，再落库并广播。
  private async applyNow(raw: unknown): Promise<Response> {
    const normalized = normalizeEvent(raw);
    if (!normalized.ok) return json({ error: normalized.error }, 400);
    if (this.pending.length > 0) await this.flush();
    await ensureSchema(this.env.DB);
    const ev = normalized.event;
    await this.env.DB.batch(this.statementsFor(ev));
    this.broadcast(ev, null);
    return json({ ok: true });
  }

  private schedule(delay: number, useAlarm = false) {
    if (this.flushing || this.flushTimer) return;
    this.flushTimer = setTimeout(() => { this.flushTimer = undefined; void this.flush(); }, delay);
    if (useAlarm) void this.state.storage.setAlarm(Date.now() + delay).catch(() => {});
  }

  private statementsFor(ev: SyncEvent): D1PreparedStatement[] {
    return ev.type === "context.delete" ? deleteStatements(this.env.DB, ev) : [insertStatement(this.env.DB, ev)];
  }

  private async flush() {
    if (this.flushing) return;
    if (this.flushTimer) { clearTimeout(this.flushTimer); this.flushTimer = undefined; }
    this.flushing = true;
    let backedOff = false;
    try {
      const batch = this.pending.splice(0, 25);
      if (!batch.length) {
        if (this.persistedRetry) {
          this.persistedRetry = false;
          await this.state.storage.delete(SyncRoom.retryStorageKey).catch(() => {});
        }
        return;
      }
      await ensureSchema(this.env.DB);
      let failed: Pending[] = [];
      try {
        // 按原始顺序整批执行（删除与写入的先后关系保持不变）。
        await this.env.DB.batch(batch.flatMap(item => this.statementsFor(item.event)));
        for (const item of batch) this.deliver(item);
      } catch {
        // 逐条重试，定位导致失败的事件。
        for (const item of batch) {
          try { await this.env.DB.batch(this.statementsFor(item.event)); this.deliver(item); }
          catch { failed.push(item); }
        }
      }

      if (failed.length === 0) {
        this.retryDelay = 500;
      } else if (failed.length < batch.length) {
        // 其它事件都成功了，失败的就是坏数据：直接拒绝，不再放回队列。
        for (const item of failed) this.reject(item, "rejected by database");
        failed = [];
        this.retryDelay = 500;
      } else {
        // 全部失败：大概率是 D1 暂时不可用。累计尝试次数，超过上限的拒绝，其余退避后重试。
        const keep: Pending[] = [];
        for (const item of failed) {
          item.attempts += 1;
          if (item.attempts >= SyncRoom.maxAttempts) this.reject(item, "database unavailable, retry later");
          else keep.push(item);
        }
        this.pending.unshift(...keep);
        if (keep.length > 0) {
          backedOff = true;
          this.retryDelay = Math.min(this.retryDelay * 2, SyncRoom.maxRetryDelay);
          await this.state.storage.put(SyncRoom.retryStorageKey, this.pending).catch(() => {});
          this.persistedRetry = true;
        }
      }

      if (this.persistedRetry && !backedOff) {
        if (this.pending.length === 0) {
          this.persistedRetry = false;
          await this.state.storage.delete(SyncRoom.retryStorageKey).catch(() => {});
        } else {
          await this.state.storage.put(SyncRoom.retryStorageKey, this.pending).catch(() => {});
        }
      }
    } finally {
      this.flushing = false;
    }
    if (this.pending.length) this.schedule(backedOff ? this.retryDelay : 0, backedOff);
  }

  private findSocket(connID: string | null): WebSocket | null {
    if (!connID) return null;
    for (const socket of this.state.getWebSockets()) {
      const attachment = socket.deserializeAttachment() as SocketAttachment | null;
      if (attachment?.connID === connID) return socket;
    }
    return null;
  }

  private deliver(item: Pending) {
    const source = this.findSocket(item.sourceConnID);
    this.broadcast(item.event, source);
    if (source) this.send(source, { event_id: item.event.event_id, accepted: true });
  }

  private reject(item: Pending, error: string) {
    // 数据库暂时不可用时允许客户端稍后重发；坏数据则不可重试。
    const retryable = error.startsWith("database unavailable");
    const source = this.findSocket(item.sourceConnID);
    if (source) this.send(source, { event_id: item.event.event_id, accepted: false, retryable, error });
  }

  private broadcast(event: SyncEvent, source: WebSocket | null) {
    const payload = JSON.stringify(event);
    for (const socket of this.state.getWebSockets()) if (socket !== source) this.send(socket, payload);
  }

  private send(ws: WebSocket, message: unknown) {
    try { ws.send(typeof message === "string" ? message : JSON.stringify(message)); } catch { /* 连接已断开 */ }
  }
}
