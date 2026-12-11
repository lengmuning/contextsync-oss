import test from "node:test";
import assert from "node:assert/strict";
import worker, { normalizeEvent, SyncRoom } from "../src/index.ts";

type LogRow = {
  id: number;
  event_id: string;
  project_id: string;
  machine_id: string;
  agent_name: string;
  session_id: string | null;
  thread_id: string | null;
  parent_session_id: string | null;
  is_main_thread: number;
  repo_remote: string | null;
  branch: string | null;
  commit_sha: string | null;
  summary: string;
  files_changed: string;
  next_steps: string;
  created_at: string;
  deleted_at: string | null;
  deleted_by: string | null;
};

type MarkRow = {
  project_id: string;
  session_id: string;
  deleted_up_to: string;
};

function createFakeD1(options: { failEventID?: string } = {}) {
  const logs: LogRow[] = [];
  const marks: MarkRow[] = [];
  let nextId = 1;
  let schemaBatchCount = 0;

  function applyStatement(sql: string, params: unknown[]) {
    if (sql.trimStart().startsWith("CREATE TABLE IF NOT EXISTS context_logs")) {
      schemaBatchCount += 1;
      return;
    }
    if (sql.startsWith("INSERT OR IGNORE INTO context_logs")) {
      const [
        event_id, project_id, machine_id, agent_name, session_id, thread_id,
        parent_session_id, is_main_thread, repo_remote, branch, commit_sha,
        summary, files_changed, next_steps, created_at
      ] = params as [string, string, string, string, string | null, string | null, string | null, number, string | null, string | null, string | null, string, string, string, string];

      if (options.failEventID && event_id === options.failEventID) {
        throw new Error("simulated D1 write error");
      }
      if (logs.some(row => row.event_id === event_id)) return;
      const createdMs = Date.parse(created_at);
      const tombstoned = marks.some(m =>
        m.project_id === project_id &&
        (m.session_id === "" || m.session_id === (session_id ?? "")) &&
        createdMs <= Date.parse(m.deleted_up_to)
      );
      if (tombstoned) return;

      logs.push({
        id: nextId++,
        event_id, project_id, machine_id, agent_name, session_id, thread_id,
        parent_session_id, is_main_thread, repo_remote, branch, commit_sha,
        summary, files_changed, next_steps, created_at, deleted_at: null, deleted_by: null
      });
      return;
    }

    if (sql.startsWith("UPDATE context_logs SET deleted_at = ?1, deleted_by = ?2 WHERE project_id = ?3 AND deleted_at IS NULL")) {
      const [now, deleted_by, project_id, upTo] = params as [string, string, string, string];
      const upToMs = Date.parse(upTo);
      for (const row of logs) {
        if (row.project_id === project_id && row.deleted_at === null && Date.parse(row.created_at) <= upToMs) {
          row.deleted_at = now;
          row.deleted_by = deleted_by;
        }
      }
      return;
    }

    if (sql.startsWith("UPDATE context_logs SET deleted_at = ?1, deleted_by = ?2 WHERE project_id = ?3 AND session_id = ?4")) {
      const [now, deleted_by, project_id, session_id, upTo] = params as [string, string, string, string, string];
      const upToMs = Date.parse(upTo);
      for (const row of logs) {
        if (row.project_id === project_id && row.session_id === session_id && row.deleted_at === null && Date.parse(row.created_at) <= upToMs) {
          row.deleted_at = now;
          row.deleted_by = deleted_by;
        }
      }
      return;
    }

    if (sql.startsWith("INSERT INTO deletion_marks")) {
      const [project_id, session_id, deleted_up_to] = params as [string, string, string];
      const existing = marks.find(m => m.project_id === project_id && m.session_id === session_id);
      if (!existing) {
        marks.push({ project_id, session_id, deleted_up_to });
      } else if (Date.parse(deleted_up_to) > Date.parse(existing.deleted_up_to)) {
        existing.deleted_up_to = deleted_up_to;
      }
      return;
    }
  }

  const db = {
    prepare(sql: string) {
      let bound: unknown[] = [];
      return {
        bind(...args: unknown[]) {
          bound = args;
          return this;
        },
        async all() {
          if (sql.startsWith("SELECT * FROM context_logs")) {
            const [project_id, limit] = bound as [string, number];
            const results = logs
              .filter(r => r.project_id === project_id && r.deleted_at === null)
              .sort((a, b) => b.id - a.id)
              .slice(0, limit);
            return { results };
          }
          if (sql.startsWith("SELECT session_id, deleted_up_to FROM deletion_marks")) {
            const [project_id] = bound as [string];
            const results = marks
              .filter(m => m.project_id === project_id)
              .map(m => ({ session_id: m.session_id, deleted_up_to: m.deleted_up_to }));
            return { results };
          }
          return { results: [] };
        },
        _exec() {
          applyStatement(sql, bound);
        }
      };
    },
    async batch(statements: Array<{ _exec: () => void }>) {
      for (const stmt of statements) stmt._exec();
    },
    logs,
    marks,
    getSchemaBatchCount() {
      return schemaBatchCount;
    }
  };

  return db;
}

function createFakeRoomState() {
  const storageMap = new Map<string, unknown>();
  const sockets: any[] = [];
  return {
    sockets,
    storage: {
      async get<T>(key: string): Promise<T | undefined> {
        return storageMap.get(key) as T | undefined;
      },
      async put(key: string, val: unknown) {
        storageMap.set(key, val);
      },
      async delete(key: string) {
        storageMap.delete(key);
      },
      async setAlarm() {}
    },
    blockConcurrencyWhile(fn: () => Promise<void>) {
      return fn();
    },
    acceptWebSocket(ws: any) {
      sockets.push(ws);
    },
    getWebSockets() {
      return sockets;
    }
  };
}

function createMockSocket(attachment: { projectID: string; connID: string }) {
  const sent: any[] = [];
  return {
    sent,
    deserializeAttachment() { return attachment; },
    serializeAttachment() {},
    send(msg: string) { sent.push(JSON.parse(msg)); },
    close() {}
  };
}

test("normalizeEvent validates fields, clamps future timestamps, and handles deletions", () => {
  assert.equal(normalizeEvent(null).ok, false);
  assert.equal(normalizeEvent({ project_id: "p1", summary: "x" }).ok, false);
  assert.equal(normalizeEvent({ event_id: "e1", project_id: "p1", summary: "x" }, "other-room").ok, false);

  const farFuture = new Date(Date.now() + 3_600_000).toISOString();
  const res = normalizeEvent({
    event_id: "e1",
    project_id: "p1",
    summary: "hello",
    created_at: farFuture
  });
  assert.equal(res.ok, true);
  if (res.ok && res.event.type === "context.event") {
    assert.ok(Date.parse(res.event.created_at) <= Date.now() + 6_000);
    assert.equal(res.event.agent_name, "unknown");
  }

  const badDel = normalizeEvent({ type: "context.delete", event_id: "d1", project_id: "p1", scope: "session" });
  assert.equal(badDel.ok, false);

  const goodDel = normalizeEvent({ type: "context.delete", event_id: "d2", project_id: "p1", scope: "project" });
  assert.equal(goodDel.ok, true);
});

test("Worker enforces Bearer auth and routes /mcp push, pull, and deletion_marks watermark", async () => {
  const db = createFakeD1();
  const roomState = createFakeRoomState();
  const env: any = {
    DB: db,
    AUTH_TOKEN: "secret-token",
    SYNC_ROOM: {
      idFromName(name: string) { return name; },
      get() {
        const room = new SyncRoom(roomState as any, env);
        return { fetch: (url: string, init?: RequestInit) => room.fetch(new Request(url, init)) };
      }
    }
  };

  // Unauthorized rejected with 401.
  const unauthResp = await worker.fetch(new Request("https://worker.test/mcp", { method: "POST" }), env);
  assert.equal(unauthResp.status, 401);

  async function callMCP(name: string, args: Record<string, unknown>) {
    const req = new Request("https://worker.test/mcp", {
      method: "POST",
      headers: {
        authorization: "Bearer secret-token",
        "content-type": "application/json"
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } })
    });
    const resp = await worker.fetch(req, env);
    assert.equal(resp.status, 200);
    const body = await resp.json() as any;
    return body.result.content[0].text as string;
  }

  const tOld = new Date(Date.now() - 60_000).toISOString();
  const tNew = new Date(Date.now() - 5_000).toISOString();

  await callMCP("sync_push", {
    event_id: "ev-1",
    project_id: "proj-1",
    agent_name: "Claude",
    summary: "Old summary",
    created_at: tOld
  });
  await callMCP("sync_push", {
    event_id: "ev-2",
    project_id: "proj-1",
    agent_name: "Codex",
    summary: "Recent summary",
    created_at: tNew
  });

  // Delete project up to (now): hides ev-1 and ev-2, records watermark.
  await callMCP("project_delete_request", { project_id: "proj-1" });
  const afterDelete = JSON.parse(await callMCP("sync_pull", { project_id: "proj-1", limit: 10 }));
  assert.equal(afterDelete.length, 0);

  // Late arrival older than watermark must stay hidden and not resurrect.
  await callMCP("sync_push", {
    event_id: "ev-late-old",
    project_id: "proj-1",
    agent_name: "Claude",
    summary: "Late old",
    created_at: tOld
  });
  const afterLate = JSON.parse(await callMCP("sync_pull", { project_id: "proj-1", limit: 10 }));
  assert.equal(afterLate.length, 0);

  const marks = JSON.parse(await callMCP("deletion_marks", { project_id: "proj-1" }));
  assert.equal(marks.length, 1);
  assert.equal(marks[0].session_id, "");
});

test("SyncRoom rejects poisoned event individually without blocking valid events in same batch", async () => {
  const db = createFakeD1({ failEventID: "ev-poison" });
  const roomState = createFakeRoomState();
  const env: any = { DB: db, AUTH_TOKEN: "secret-token", MAX_MESSAGE_BYTES: "32768" };
  const room = new SyncRoom(roomState as any, env);

  const sockA = createMockSocket({ projectID: "proj-batch", connID: "conn-a" });
  const sockB = createMockSocket({ projectID: "proj-batch", connID: "conn-b" });
  roomState.sockets.push(sockA, sockB);

  await room.webSocketMessage(sockA as any, JSON.stringify({
    event_id: "ev-good",
    project_id: "proj-batch",
    agent_name: "Claude",
    summary: "Valid event"
  }));
  await room.webSocketMessage(sockA as any, JSON.stringify({
    event_id: "ev-poison",
    project_id: "proj-batch",
    agent_name: "Claude",
    summary: "Poison event"
  }));

  await (room as any).flush();

  assert.equal(db.logs.map(l => l.event_id).join(","), "ev-good");
  assert.ok(sockA.sent.some(m => m.event_id === "ev-good" && m.accepted === true));
  assert.ok(sockA.sent.some(m => m.event_id === "ev-poison" && m.accepted === false && m.retryable === false));
  assert.ok(sockB.sent.some(m => m.event_id === "ev-good" && m.summary === "Valid event"));
  assert.ok(!sockB.sent.some(m => m.event_id === "ev-poison"));
});

test("Worker and SyncRoom auto-initialize D1 schema once per database instance", async () => {
  const database = createFakeD1();
  const roomInstances = new Map<string, SyncRoom>();
  const environment: any = {
    DB: database,
    AUTH_TOKEN: "secret-token",
    SYNC_ROOM: {
      idFromName(roomName: string) { return roomName; },
      get(roomId: string) {
        let existingRoom = roomInstances.get(roomId);
        if (!existingRoom) {
          existingRoom = new SyncRoom(createFakeRoomState() as any, environment);
          roomInstances.set(roomId, existingRoom);
        }
        return {
          fetch: (requestUrl: string, requestInit?: RequestInit) =>
            existingRoom!.fetch(new Request(requestUrl, requestInit))
        };
      }
    }
  };

  assert.equal(database.getSchemaBatchCount(), 0);
  const pullResponse = await worker.fetch(
    new Request("https://worker.example/mcp", {
      method: "POST",
      headers: { authorization: "Bearer secret-token", "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "sync_pull", arguments: { project_id: "proj-init" } } })
    }),
    environment
  );
  assert.equal(pullResponse.status, 200);
  assert.equal(database.getSchemaBatchCount(), 1);

  const pushResponse = await worker.fetch(
    new Request("https://worker.example/mcp", {
      method: "POST",
      headers: { authorization: "Bearer secret-token", "content-type": "application/json" },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: { name: "sync_push", arguments: { project_id: "proj-init", summary: "first event" } }
      })
    }),
    environment
  );
  assert.equal(pushResponse.status, 200);
  assert.equal(database.getSchemaBatchCount(), 1);
  assert.equal(database.logs.length, 1);
});
