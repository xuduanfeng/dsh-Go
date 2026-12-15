// Tests for the session-folders host service (runtime/bridge/dsh-go-bridge/lib/session-folders.js).
import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createSessionFolders } from "../bridge/dsh-go-bridge/lib/session-folders.js";

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > limit) reject(Object.assign(new Error("body too large"), { status: 413 }));
      else chunks.push(chunk);
    });
    req.on("end", () => resolve(Buffer.concat(chunks)));
    req.on("error", reject);
  });
}
function send(res, status, body) {
  if (body === undefined) { res.writeHead(status); res.end(); return; }
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
}
async function listen(dir) {
  const svc = createSessionFolders({ logger: { warn() {} } }, { readBody, send, dir });
  const server = createServer(async (req, res) => {
    const path = new URL(req.url ?? "/", "http://x.invalid").pathname;
    if (!(await svc.handle(req, res, path))) { res.writeHead(404); res.end(); }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const base = `http://127.0.0.1:${server.address().port}/dsh-go/v1/session-folders`;
  return { base, server, close: () => new Promise((resolve) => server.close(resolve)) };
}
const getJson = async (url) => {
  const r = await fetch(url);
  return { status: r.status, body: await r.json() };
};
const postApply = async (base, body) => {
  const r = await fetch(`${base}/apply`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  return { status: r.status, body: await r.json() };
};

test("session folders: initial state, apply, conflict, dryRun, validation, persistence", async () => {
  const dir = mkdtempSync(join(tmpdir(), "session-folders-"));
  let s = await listen(dir);
  try {
    let r = await getJson(s.base);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body, { revision: 0, view: { folders: [], sort: "activity" } });

    r = await postApply(s.base, {
      baseRevision: 0,
      operations: [
        { op: "createFolder", name: "投资与宏观", tint: 0, sessions: ["session-a", "session-b"] },
        { op: "createFolder", name: "杂项", emoji: "🧩" },
      ],
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.revision, 1);
    assert.equal(r.body.dryRun, false);
    assert.equal(r.body.created.length, 2);
    assert.equal(r.body.view.folders.length, 2);
    const firstId = r.body.created[0];
    const secondId = r.body.created[1];
    assert.deepEqual(r.body.view.folders[0].sessions, ["session-a", "session-b"]);
    assert.equal(r.body.view.folders[0].tint, 0);
    assert.equal(r.body.view.folders[1].emoji, "🧩");

    // optimistic lock
    r = await postApply(s.base, { baseRevision: 0, operations: [{ op: "setSort", sort: "created" }] });
    assert.equal(r.status, 409);
    assert.equal(r.body.error.code, "revision-conflict");
    assert.equal(r.body.error.revision, 1);

    // dryRun does not persist nor bump revision
    r = await postApply(s.base, {
      baseRevision: 1, dryRun: true,
      operations: [{ op: "moveSessions", sessions: ["session-a"], folderId: secondId }],
    });
    assert.equal(r.status, 200);
    assert.equal(r.body.dryRun, true);
    assert.equal(r.body.revision, 1);
    assert.deepEqual(r.body.view.folders[1].sessions, ["session-a"]);
    r = await getJson(s.base);
    assert.equal(r.body.revision, 1);
    assert.deepEqual(r.body.view.folders[0].sessions, ["session-a", "session-b"]);

    // moveSessions moves between folders (each session at most one folder) and null ungroups
    r = await postApply(s.base, {
      baseRevision: 1,
      operations: [
        { op: "moveSessions", sessions: ["session-a"], folderId: secondId },
        { op: "renameFolder", folderId: firstId, name: "宏观" },
        { op: "updateFolder", folderId: secondId, name: "杂项2", tint: 3 },
        { op: "reorder", folderIds: [secondId, firstId] },
        { op: "setSort", sort: "created" },
      ],
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.revision, 2);
    assert.deepEqual(r.body.view.folders.map((f) => f.id), [secondId, firstId]);
    assert.deepEqual(r.body.view.folders[0].sessions, ["session-a"]);
    assert.equal(r.body.view.folders[1].name, "宏观");
    assert.equal(r.body.view.folders[0].name, "杂项2");
    assert.equal(r.body.view.folders[0].tint, 3);
    assert.equal(r.body.view.folders[0].emoji, undefined);
    assert.equal(r.body.view.sort, "created");

    r = await postApply(s.base, {
      baseRevision: 2,
      operations: [{ op: "moveSessions", sessions: ["session-a"], folderId: null }],
    });
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.view.folders[0].sessions, []);

    // validation failures leave state untouched
    const before = (await getJson(s.base)).body;
    for (const op of [
      { op: "createFolder", name: "    " },
      { op: "createFolder", name: "一二三四五六七八九十一二三四五六七八九十一" }, // 21 chars
      { op: "createFolder", name: "宏观" },
      { op: "createFolder", name: "双样式", tint: 1, emoji: "🔥" },
      { op: "createFolder", name: "坏色", tint: 8 },
      { op: "createFolder", name: "占位", sessions: ["session-b"], folderId: undefined },
      { op: "deleteFolder", folderId: "nope" },
      { op: "reorder", folderIds: [firstId] },
      { op: "setSort", sort: "recent" },
      { op: "noSuchOp" },
    ]) {
      const rr = await postApply(s.base, { baseRevision: before.revision, operations: [op] });
      assert.ok(rr.status >= 400, `${JSON.stringify(op)} should fail: ${rr.status}`);
      const after = (await getJson(s.base)).body;
      assert.deepEqual(after, before, `state changed after rejected ${JSON.stringify(op)}`);
    }
    // a create whose session is already in a folder is rejected
    await postApply(s.base, { baseRevision: before.revision, operations: [{ op: "moveSessions", sessions: ["session-b"], folderId: secondId }] });
    const now = (await getJson(s.base)).body;
    const dup = await postApply(s.base, {
      baseRevision: now.revision,
      operations: [{ op: "createFolder", name: "新", sessions: ["session-b"] }],
    });
    assert.equal(dup.status, 422);
    assert.equal(dup.body.error.code, "validation");

    // deleteFolder keeps sessions (they simply fall out of the folder)
    const cur = (await getJson(s.base)).body;
    r = await postApply(s.base, { baseRevision: cur.revision, operations: [{ op: "deleteFolder", folderId: secondId }] });
    assert.equal(r.status, 200);
    assert.equal(r.body.view.folders.some((f) => f.id === secondId), false);

    // persisted across a fresh server instance
    const savedFile = readFileSync(join(dir, "session-folders.json"), "utf8");
    assert.ok(savedFile.includes("宏观"));
    await s.close();
    s = await listen(dir);
    const reloaded = await getJson(s.base);
    assert.equal(reloaded.body.revision, r.body.revision);
    assert.equal(reloaded.body.view.folders.length, 1);
  } finally {
    await s.close();
  }
});

test("session folders: corrupt file is reported and never overwritten", async () => {
  const dir = mkdtempSync(join(tmpdir(), "session-folders-bad-"));
  const file = join(dir, "session-folders.json");
  writeFileSync(file, "{ not json", "utf8");
  const s = await listen(dir);
  try {
    const r = await getJson(s.base);
    assert.equal(r.status, 500);
    assert.equal(r.body.error.code, "unreadable");
    const a = await postApply(s.base, { baseRevision: 0, operations: [] });
    assert.equal(a.status, 500);
    assert.equal(readFileSync(file, "utf8"), "{ not json");
  } finally {
    await s.close();
  }
});

test("session folders: follow stream sends baseline then updates", async () => {
  const dir = mkdtempSync(join(tmpdir(), "session-folders-follow-"));
  const s = await listen(dir);
  try {
    const ac = new AbortController();
    const res = await fetch(`${s.base}/follow`, { signal: ac.signal });
    assert.equal(res.status, 200);
    assert.match(res.headers.get("content-type"), /text\/event-stream/);
    const reader = res.body.getReader();
    const dec = new TextDecoder();
    let buf = "";
    const readUntil = async (needle) => {
      for (let i = 0; i < 200 && !buf.includes(needle); i++) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
      }
      assert.ok(buf.includes(needle), `missing ${needle} in: ${buf}`);
    };
    await readUntil("event: replace");
    assert.ok(buf.includes('"revision":0'));
    buf = "";

    const r = await postApply(s.base, { baseRevision: 0, operations: [{ op: "createFolder", name: "动态" }] });
    assert.equal(r.status, 200);
    await readUntil("动态");
    assert.ok(buf.includes('"revision":1'));
    ac.abort();
  } finally {
    await s.close();
  }
});
