// Session folders host service (dsh-go-bridge): the drawer's folders and sort
// order live on the host, in $DSH_HOME/storages/session-folders.json, so the
// App drawer, the agent plugins and host backups share one source of truth.
//
//   GET  /dsh-go/v1/session-folders                -> { revision, view }
//   POST /dsh-go/v1/session-folders/apply          -> { revision, view, created, warnings, dryRun }
//   GET  /dsh-go/v1/session-folders/follow         -> SSE: `event: replace` + { revision, view }
//
// apply takes { baseRevision, dryRun?, operations: [...] } and refuses when
// baseRevision differs from the current revision (optimistic lock: the App's
// manual edits and an agent's batch never overwrite each other silently).
//
// View shape matches the App's DrawerView:
//   { folders: [{ id, name, tint?, emoji?, collapsed?, sessions: [sessionId] }], sort: 'activity' | 'created' }
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const ROOT = "/dsh-go/v1/session-folders";
const MAX_BODY = 512 * 1024;
const MAX_FOLDERS = 200;
const MAX_NAME = 20;
const MAX_FOLDER_ID = 64;
const MAX_SESSION_ID = 256;
const MAX_EMOJI = 16;
const MAX_SESSIONS_PER_FOLDER = 2000;
const MAX_OPERATIONS = 1000;
const MARK_TINTS = 8;
const SORTS = ["activity", "created"];
const ERROR_STATUS = { "bad-request": 400, "too-large": 413, "revision-conflict": 409, validation: 422, unreadable: 500, failed: 500 };

const errorBody = (code, message, extra) => ({ error: { code, message, ...extra } });
const isObject = (v) => typeof v === "object" && v !== null && !Array.isArray(v);
const cleanString = (v, max) =>
  typeof v === "string" && v.length > 0 && v.length <= max && !/[\u0000-\u001f\u007f]/.test(v) ? v : undefined;

/** Where the folders file lives. DSH_HOME override keeps tests hermetic. */
export function sessionFoldersDir() {
  const home = process.env.DSH_HOME?.trim() || join(homedir(), ".dsh");
  return join(home, "storages");
}

function defaultState() {
  return { version: 1, revision: 0, folders: [], sort: "activity" };
}

function validateFolderName(name, folders, exceptId) {
  if (typeof name !== "string") throw Object.assign(new Error("Folder name must be a string."), { code: "validation" });
  const trimmed = name.trim();
  if (trimmed.length === 0 || trimmed.length > MAX_NAME) {
    throw Object.assign(new Error(`Folder name must be 1-${MAX_NAME} characters after trim.`), { code: "validation" });
  }
  if (folders.some((f) => f.id !== exceptId && f.name === trimmed)) {
    throw Object.assign(new Error(`A folder named "${trimmed}" already exists.`), { code: "validation" });
  }
  return trimmed;
}

function validateStyle(tint, emoji) {
  let outTint;
  let outEmoji;
  if (tint !== undefined && tint !== null) {
    if (typeof tint !== "number" || !Number.isInteger(tint) || tint < 0 || tint >= MARK_TINTS) {
      throw Object.assign(new Error("tint must be an integer 0-7."), { code: "validation" });
    }
    outTint = tint;
  }
  if (emoji !== undefined && emoji !== null) {
    if (typeof emoji !== "string" || emoji.length === 0 || emoji.length > MAX_EMOJI || /[\u0000-\u001f\u007f]/.test(emoji)) {
      throw Object.assign(new Error("emoji must be a short non-empty string."), { code: "validation" });
    }
    outEmoji = emoji;
  }
  if (outTint !== undefined && outEmoji !== undefined) {
    throw Object.assign(new Error("A folder picks either a tint or an emoji, not both."), { code: "validation" });
  }
  return { tint: outTint, emoji: outEmoji };
}

function validateSessionList(list) {
  if (!Array.isArray(list)) throw Object.assign(new Error("sessions must be an array of session ids."), { code: "validation" });
  if (list.length > MAX_SESSIONS_PER_FOLDER) throw Object.assign(new Error("Too many sessions in one folder."), { code: "validation" });
  const seen = new Set();
  const out = [];
  for (const sid of list) {
    const id = cleanString(sid, MAX_SESSION_ID);
    if (id === undefined) throw Object.assign(new Error("Invalid session id."), { code: "validation" });
    if (!seen.has(id)) { seen.add(id); out.push(id); }
  }
  return out;
}

function cloneState(state) {
  return {
    version: 1,
    revision: state.revision,
    folders: state.folders.map((f) => ({ ...f, sessions: [...f.sessions] })),
    sort: state.sort,
  };
}

function folderIndex(state, folderId) {
  if (typeof folderId !== "string" || folderId.length === 0 || folderId.length > MAX_FOLDER_ID) {
    throw Object.assign(new Error("Invalid folderId."), { code: "validation" });
  }
  const index = state.folders.findIndex((f) => f.id === folderId);
  if (index < 0) throw Object.assign(new Error("Folder not found."), { code: "validation" });
  return index;
}

function findSessionFolder(state, sessionId) {
  return state.folders.find((f) => f.sessions.includes(sessionId));
}

/**
 * Apply one operation to `state` (mutates it). Returns metadata for the caller
 * (e.g. the created folder id).
 */
function applyOperation(state, op, created) {
  if (!isObject(op) || typeof op.op !== "string") {
    throw Object.assign(new Error("Each operation needs an \"op\" string."), { code: "validation" });
  }
  switch (op.op) {
    case "createFolder": {
      if (state.folders.length >= MAX_FOLDERS) throw Object.assign(new Error("Too many folders."), { code: "validation" });
      const name = validateFolderName(op.name, state.folders, undefined);
      const style = validateStyle(op.tint, op.emoji);
      const sessions = op.sessions === undefined ? [] : validateSessionList(op.sessions);
      for (const sid of sessions) {
        if (findSessionFolder(state, sid) !== undefined) {
          throw Object.assign(new Error(`Session ${sid} is already in another folder.`), { code: "validation" });
        }
      }
      let id;
      if (op.id !== undefined) {
        id = cleanString(op.id, MAX_FOLDER_ID);
        if (id === undefined) throw Object.assign(new Error("Invalid folder id."), { code: "validation" });
        if (state.folders.some((f) => f.id === id)) throw Object.assign(new Error("Folder id already exists."), { code: "validation" });
      } else {
        do { id = `f-${randomUUID().replace(/-/g, "").slice(0, 12)}`; } while (state.folders.some((f) => f.id === id));
      }
      const folder = { id, name, sessions };
      if (style.tint !== undefined) folder.tint = style.tint;
      if (style.emoji !== undefined) folder.emoji = style.emoji;
      if (op.collapsed === true) folder.collapsed = true;
      state.folders.push(folder);
      created.push(id);
      return;
    }
    case "renameFolder": {
      const index = folderIndex(state, op.folderId);
      const name = validateFolderName(op.name, state.folders, op.folderId);
      state.folders[index].name = name;
      return;
    }
    case "updateFolder": {
      const index = folderIndex(state, op.folderId);
      const folder = state.folders[index];
      if (op.name !== undefined) folder.name = validateFolderName(op.name, state.folders, op.folderId);
      const style = validateStyle(op.tint, op.emoji);
      if (style.tint !== undefined) { folder.tint = style.tint; delete folder.emoji; }
      if (style.emoji !== undefined) { folder.emoji = style.emoji; delete folder.tint; }
      if (op.tint === null) delete folder.tint;
      if (op.emoji === null) delete folder.emoji;
      if (op.collapsed === true) folder.collapsed = true;
      if (op.collapsed === false) delete folder.collapsed;
      return;
    }
    case "deleteFolder": {
      const index = folderIndex(state, op.folderId);
      state.folders.splice(index, 1); // sessions stay; they just fall back to ungrouped
      return;
    }
    case "moveSessions": {
      const sessions = validateSessionList(op.sessions);
      if (op.folderId !== null && op.folderId !== undefined) folderIndex(state, op.folderId);
      for (const sid of sessions) {
        for (const folder of state.folders) {
          const at = folder.sessions.indexOf(sid);
          if (at >= 0) folder.sessions.splice(at, 1);
        }
        if (op.folderId !== null && op.folderId !== undefined) {
          const target = state.folders.find((f) => f.id === op.folderId);
          if (target.sessions.length >= MAX_SESSIONS_PER_FOLDER) {
            throw Object.assign(new Error("Too many sessions in one folder."), { code: "validation" });
          }
          target.sessions.push(sid);
        }
      }
      return;
    }
    case "reorder": {
      if (!Array.isArray(op.folderIds)) throw Object.assign(new Error("reorder needs folderIds."), { code: "validation" });
      const ids = op.folderIds;
      if (ids.length !== state.folders.length || new Set(ids).size !== ids.length) {
        throw Object.assign(new Error("reorder must list every folder id exactly once."), { code: "validation" });
      }
      const byId = new Map(state.folders.map((f) => [f.id, f]));
      const next = [];
      for (const id of ids) {
        if (typeof id !== "string" || !byId.has(id)) {
          throw Object.assign(new Error("reorder lists an unknown folder id."), { code: "validation" });
        }
        next.push(byId.get(id));
      }
      state.folders = next;
      return;
    }
    case "setSort": {
      if (!SORTS.includes(op.sort)) throw Object.assign(new Error("sort must be \"activity\" or \"created\"."), { code: "validation" });
      state.sort = op.sort;
      return;
    }
    default:
      throw Object.assign(new Error(`Unknown operation "${op.op}".`), { code: "validation" });
  }
}

function readState(file) {
  if (!existsSync(file)) return defaultState();
  const text = readFileSync(file, "utf8");
  let raw;
  try { raw = JSON.parse(text); } catch { throw Object.assign(new Error("session-folders.json is not valid JSON."), { code: "unreadable" }); }
  if (!isObject(raw) || raw.version !== 1 || !Array.isArray(raw.folders) || !Number.isInteger(raw.revision) || raw.revision < 0
    || !SORTS.includes(raw.sort)) {
    throw Object.assign(new Error("session-folders.json has an unsupported shape."), { code: "unreadable" });
  }
  const folders = [];
  for (const f of raw.folders) {
    if (!isObject(f) || cleanString(f.id, MAX_FOLDER_ID) === undefined || typeof f.name !== "string" || !Array.isArray(f.sessions)) {
      throw Object.assign(new Error("session-folders.json contains a malformed folder."), { code: "unreadable" });
    }
    const folder = { id: f.id, name: f.name, sessions: validateSessionList(f.sessions) };
    if (Number.isInteger(f.tint) && f.tint >= 0 && f.tint < MARK_TINTS) folder.tint = f.tint;
    if (cleanString(f.emoji, MAX_EMOJI) !== undefined) folder.emoji = f.emoji;
    if (f.collapsed === true) folder.collapsed = true;
    folders.push(folder);
  }
  return { version: 1, revision: raw.revision, folders, sort: raw.sort };
}

function writeState(file, state) {
  const dir = join(file, "..");
  mkdirSync(dir, { recursive: true });
  const tmp = join(dir, `.session-folders.${process.pid}.${Date.now()}.tmp`);
  writeFileSync(tmp, JSON.stringify(state, null, 2) + "\n", "utf8");
  renameSync(tmp, file);
}

/**
 * @param {object} ctx host context (only logger is used today)
 * @param {{readBody: (req: import('node:http').IncomingMessage, limit: number) => Promise<Buffer>,
 *          send: (res: import('node:http').ServerResponse, status: number, body?: unknown) => void,
 *          dir?: string}} options
 */
export function createSessionFolders(ctx, { readBody, send, dir = sessionFoldersDir() }) {
  const file = join(dir, "session-folders.json");
  const listeners = new Set();
  const subscribers = new Set();
  let state; // lazily loaded

  const ensureLoaded = () => (state ??= readState(file));
  const snapshot = () => ({ revision: state.revision, view: { folders: state.folders, sort: state.sort } });

  const broadcast = () => {
    const frame = `event: replace\ndata: ${JSON.stringify(snapshot())}\n\n`;
    for (const res of listeners) {
      try { res.write(frame); } catch { listeners.delete(res); }
    }
    const snap = snapshot();
    for (const fn of subscribers) {
      try { fn(snap); } catch { /* listener must not break writes */ }
    }
  };

  /** Apply `operations` atomically. Throws {code,status} objects on refusal. */
  const applyBody = (body) => {
    if (!isObject(body) || !Array.isArray(body.operations)) throw Object.assign(new Error("Expected { baseRevision, dryRun?, operations }."), { code: "bad-request" });
    if (body.operations.length > MAX_OPERATIONS) throw Object.assign(new Error("Too many operations."), { code: "too-large" });
    if (typeof body.baseRevision !== "number" || !Number.isInteger(body.baseRevision) || body.baseRevision < 0) {
      throw Object.assign(new Error("baseRevision must be a non-negative integer."), { code: "bad-request" });
    }
    ensureLoaded();
    if (body.baseRevision !== state.revision) {
      throw Object.assign(new Error("Folders changed on the host since baseRevision was read; re-read and retry."), {
        code: "revision-conflict", status: 409, extra: { revision: state.revision },
      });
    }
    const next = cloneState(state);
    const created = [];
    const warnings = [];
    for (const op of body.operations) {
      try { applyOperation(next, op, created); }
      catch (error) {
        throw Object.assign(new Error(`Operation failed: ${error.message}`), { code: error.code ?? "validation", status: 422 });
      }
    }
    void warnings;
    const dryRun = body.dryRun === true;
    if (!dryRun) {
      next.revision = state.revision + 1;
      writeState(file, next);
      state = next;
      broadcast();
    }
    return { revision: dryRun ? state.revision : state.revision, view: { folders: next.folders, sort: next.sort }, created, warnings, dryRun };
  };

  return {
    /** In-process API for plugins (`ctx.get("sessionFolders")`). */
    api: {
      get() {
        ensureLoaded();
        return snapshot();
      },
      apply(body) {
        return applyBody(body);
      },
      subscribe(fn) {
        subscribers.add(fn);
        return () => subscribers.delete(fn);
      },
    },
    async handle(req, res, path) {
      if (path !== ROOT && !path.startsWith(`${ROOT}/`)) return false;
      if (path === ROOT) {
        if (req.method !== "GET" && req.method !== "HEAD") {
          if (req.method === "POST") {
            req.resume();
            send(res, 405, errorBody("bad-request", "Use POST /session-folders/apply to write."));
          } else {
            req.resume();
            send(res, 405, errorBody("bad-request", "Use GET."));
          }
          return true;
        }
        try {
          ensureLoaded();
          send(res, 200, snapshot());
        } catch (error) {
          ctx.logger?.warn?.(`session folders: ${error.code ?? "failed"}`);
          send(res, 500, errorBody(error.code === "unreadable" ? "unreadable" : "failed",
            error.code === "unreadable" ? "The stored folders could not be read; nothing was changed." : "Could not read folders."));
        }
        return true;
      }
      if (path === `${ROOT}/apply`) {
        if (req.method !== "POST") {
          req.resume();
          send(res, 405, errorBody("bad-request", "Use POST."));
          return true;
        }
        if (String(req.headers["content-type"]).split(";", 1)[0].trim().toLowerCase() !== "application/json") {
          req.resume();
          send(res, 415, errorBody("bad-request", "Content-Type must be application/json."));
          return true;
        }
        let body;
        try {
          body = JSON.parse((await readBody(req, MAX_BODY)).toString("utf8"));
        } catch (error) {
          send(res, error?.status === 413 ? 413 : 400, errorBody(error?.status === 413 ? "too-large" : "bad-request", "Body is not JSON."));
          return true;
        }
        try {
          send(res, 200, applyBody(body));
        } catch (error) {
          const code = error.code && ERROR_STATUS[error.code] ? error.code : "failed";
          if (code === "validation" || code === "bad-request") {
            send(res, ERROR_STATUS[code], errorBody(code, error.message ?? "Invalid operation.", error.extra));
          } else if (code === "revision-conflict") {
            send(res, 409, errorBody(code, error.message, { revision: state.revision }));
          } else {
            ctx.logger?.warn?.(`session folders: ${code}`);
            send(res, ERROR_STATUS[code] ?? 500, errorBody(code, "Folders could not be updated."));
          }
        }
        return true;
      }
      if (path === `${ROOT}/follow`) {
        if (req.method !== "GET") {
          req.resume();
          send(res, 405, errorBody("bad-request", "Use GET."));
          return true;
        }
        try {
          ensureLoaded();
        } catch (error) {
          send(res, 500, errorBody("unreadable", "The stored folders could not be read; nothing was changed."));
          return true;
        }
        res.writeHead(200, {
          "content-type": "text/event-stream; charset=utf-8",
          "cache-control": "no-cache, no-transform",
          connection: "keep-alive",
          "x-content-type-options": "nosniff",
        });
        res.write("retry: 2000\n");
        res.write(`event: replace\ndata: ${JSON.stringify(snapshot())}\n\n`);
        listeners.add(res);
        const ping = setInterval(() => {
          try { res.write(": ping\n\n"); } catch { /* closed */ }
        }, 20000);
        ping.unref?.();
        const cleanup = () => {
          clearInterval(ping);
          listeners.delete(res);
        };
        req.on("close", cleanup);
        res.on("close", cleanup);
        return true;
      }
      send(res, 404, errorBody("bad-request", "not found"));
      return true;
    },
  };
}

export const SESSION_FOLDERS_ROOT = ROOT;
export { applyOperation, readState, writeState, defaultState };
