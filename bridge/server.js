// CC Remote bridge: receives Claude Code hook events on loopback, serves the paired iPhone over TLS.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import http from 'node:http';
import https from 'node:https';
import crypto from 'node:crypto';
import { spawn, execFile } from 'node:child_process';
import { WebSocketServer } from 'ws';
import {
  STATE_DIR, TLS_DIR, DEVICES_FILE, LOG_FILE, LOCAL_PORT,
  ensureStateDir, loadConfig, saveConfig, readSecret, certFingerprint,
} from './lib/paths.js';
import { TranscriptTail, toolSummary, PHONE_PREFIX } from './lib/transcript.js';
import { macIdleSeconds, macLocked, findClaudeBinary, term, hostName, vscodeSubmit, vscodeWindowTitles, checkPermissions, claudeEnvFromVSCode, publicIPv6 } from './lib/system.js';
import * as security from './lib/security.js';
import { saveFiles } from './lib/files.js';

ensureStateDir();
let config = loadConfig();
const SECRET = readSecret();
const FINGERPRINT = certFingerprint();
const HOST = hostName();

function log(...args) {
  const line = `[${new Date().toISOString()}] ${args.join(' ')}`;
  console.log(line);
  try { fs.appendFileSync(LOG_FILE, line + '\n'); } catch {}
}

// ---------- devices & pairing ----------

const sha = s => crypto.createHash('sha256').update(s).digest('hex');
let devices = (() => { try { return JSON.parse(fs.readFileSync(DEVICES_FILE, 'utf8')); } catch { return []; } })();
const saveDevices = () => fs.writeFileSync(DEVICES_FILE, JSON.stringify(devices, null, 2), { mode: 0o600 });

let pairing = null; // { code, expiresAt, failures }

function startPairing() {
  pairing = { code: String(crypto.randomInt(0, 1e6)).padStart(6, '0'), expiresAt: Date.now() + 5 * 60e3, failures: 0 };
  log('pairing code issued');
  return pairing;
}

// The phone proves it knows the code and binds it to the certificate it actually saw:
// proof = HMAC-SHA256(key = code, msg = cert fingerprint hex). A different cert gives a different proof.
// From outside the home network, or while the Mac is suspicious, the two-step password is needed too.
function tryPair({ proof, deviceName, password }, ip) {
  const outside = !isLocal(ip);
  if (outside && config.allowInternet === false) return { status: 403, error: 'This Mac only accepts phones on its own Wi-Fi.' };
  if (security.pairBlocked(ip)) return { status: 429, error: 'Too many wrong codes from this network. Wait 15 minutes (or run ccr password reset-alert on the Mac), then run ccr pair again.' };
  const needPassword = outside || security.suspicious();
  if (outside && !security.hasPassword()) {
    security.note('pairing from outside refused (no password set)', ip);
    return { status: 403, error: 'Pair on the same Wi-Fi as the Mac. (Pairing over mobile data needs a two-step password, set on the Mac with: ccr password)' };
  }
  if (needPassword && security.hasPassword() && !password) {
    return { status: 401, needPassword: true, error: 'This Mac asks for your two-step password.' };
  }
  if (!pairing || Date.now() > pairing.expiresAt) return { status: 401, error: 'No active pairing code. Run `ccr pair` on the Mac.' };
  const expected = crypto.createHmac('sha256', pairing.code).update(FINGERPRINT).digest('hex');
  const ok = typeof proof === 'string' && proof.length === expected.length
    && crypto.timingSafeEqual(Buffer.from(proof), Buffer.from(expected));
  if (!ok) {
    pairing.failures += 1;
    if (pairing.failures >= 5) { pairing = null; log('pairing code burned after 5 failures'); security.markSuspicious('pairing code burned after 5 wrong tries', ip) && alertOwner('5 wrong pairing codes', ip); }
    if (security.pairFailed(ip, outside)) alertOwner('wrong pairing codes', ip);
    return { status: 401, error: 'Wrong code.' };
  }
  if (needPassword && security.hasPassword()) {
    const r = security.checkPassword(password, ip);
    if (!r.ok) {
      if (r.alert) alertOwner('wrong two-step passwords while pairing', ip);
      return { status: 401, needPassword: true, error: r.error };
    }
  }
  pairing = null;
  const token = crypto.randomBytes(32).toString('base64url');
  const device = {
    id: crypto.randomUUID(), name: String(deviceName || 'iPhone').slice(0, 60), tokenHash: sha(token),
    created: new Date().toISOString(), lastSeen: null,
    verifiedAt: Date.now(), pwCheckDue: security.nextCheck(), outsideOk: outside,
  };
  devices.push(device);
  saveDevices();
  setTimeout(tickIdle, 0);
  security.note(`paired "${device.name}"`, ip);
  log(`paired device "${device.name}" from ${ip}`);
  return { token, deviceId: device.id, macName: HOST };
}

// ---------- home network, internet address, alerts ----------

let publicAddrs = [];   // the Mac's stable public IPv6 addresses
const isLocal = ip => isLocalAddress(ip);
function isLocalAddress(ip) {
  if (process.env.CCR_TEST_OUTSIDE) return false;   // test instances only: treat every phone as outside
  return security.isLocalAddress(ip, publicAddrs.map(a => security.prefix64(a.address)));
}

// The phone needs the current public address to reach the Mac over mobile data. It gets it in every
// state message; for when the app was closed while it changed, it's also left on ntfy (encrypted with a
// key only paired phones can derive: they know this Mac's certificate fingerprint, ntfy readers don't).
const WHERE_KEY = crypto.createHash('sha256').update(`ccremote-where:${FINGERPRINT}`).digest();
let wherePublishedAt = 0;
let wherePublished = '';
async function refreshPublicAddrs() {
  const found = config.allowInternet === false ? [] : await publicIPv6().catch(() => publicAddrs);
  const before = publicAddrs.map(a => a.address).join(',');
  publicAddrs = found;
  const now = found.map(a => a.address).join(',');
  if (now !== before) { log(`public address: ${now || 'none'}`); broadcastState(); }
  // Republish every 6 h: ntfy.sh keeps messages for 12 h.
  if (!now || !config.ntfyTopic || !devices.length) return;
  if (now === wherePublished && Date.now() - wherePublishedAt < 6 * 3600e3) return;
  const nonce = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', WHERE_KEY, nonce);
  const body = Buffer.concat([c.update(JSON.stringify({ hosts: found.map(a => a.address), port: config.port, at: Date.now() })), c.final()]);
  const sealed = Buffer.concat([nonce, body, c.getAuthTag()]).toString('base64');
  try {
    const res = await fetch(config.ntfyServer, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ topic: `${config.ntfyTopic}-where`, message: sealed }),
      signal: AbortSignal.timeout(8000),
    });
    if (res.ok) { wherePublished = now; wherePublishedAt = Date.now(); }
  } catch (e) { log('address publish failed:', e.message); }
}
setTimeout(refreshPublicAddrs, 500);
setInterval(refreshPublicAddrs, 60e3);

// Someone may be trying to get in: tell the owner on the Mac and the phone (at most every 10 minutes).
let lastAlert = 0;
function alertOwner(what, ip) {
  log(`SECURITY: ${what} from ${ip}`);
  if (Date.now() - lastAlert < 10 * 60e3) return;
  lastAlert = Date.now();
  const where = ip?.replace(/^::ffff:/i, '') ?? 'unknown';
  const text = `${what} from ${where}. For the next 24 h, phones need the two-step password${security.hasPassword() ? '' : ' (none set yet: run ccr password)'}.`;
  if (!process.env.CCR_TEST) execFile('/usr/bin/osascript', ['-e', `display notification ${JSON.stringify(text)} with title "CC Remote: someone tried to connect"`], () => {});
  for (const [ws] of clients) toast(ws, `Security: ${text}`, 'error');
  if (config.ntfyTopic && devices.length) {
    ntfyPush({ title: 'CC Remote: someone tried to connect', message: text, priority: 5, tags: ['warning'] }).catch(() => {});
  }
}

function deviceForToken(token) {
  if (!token) return null;
  const h = sha(token);
  return devices.find(d => d.tokenHash === h) ?? null;
}

// ---------- away detection ----------

let idleSec = 0;
let away = false;
let locked = false;   // Mac screen locked

// Away is decided automatically: the Mac is locked, or nobody has touched it for idleThresholdSec.
// (There used to be a manual Phone/Mac switch; it's gone, and older settings are ignored.)
function computeAway() {
  // Holding a prompt only makes sense once there is a phone to answer it.
  if (!devices.length) return false;
  return locked || idleSec >= config.idleThresholdSec;
}

async function tickIdle() {
  idleSec = await macIdleSeconds();
  const wasLocked = locked;
  locked = await macLocked();
  if (locked !== wasLocked) {
    log(locked ? 'Mac locked' : 'Mac unlocked');
    broadcastState();
  }
  const was = away;
  away = computeAway();
  if (was && !away && idleSec < 5) {
    // Back at the keyboard: hand back holds the Mac can't show on its own (permission dialogs already show there).
    let n = 0;
    for (const p of [...pending.values()]) if (p.info.kind !== 'permission') { p.resolve(null); n++; }
    if (n) log(`released ${n} held request(s): back at Mac`);
  }
  if (was !== away) broadcastState();
}
setInterval(tickIdle, 2000);

// ---------- sessions & pending requests ----------

const sessions = new Map();   // sessionId -> session
const pending = new Map();    // requestId -> { info, resolve, timer }
const queued = new Map();     // sessionId -> [text] waiting for the next Stop
const tails = new Map();      // sessionId -> TranscriptTail
const vscodeSends = new Map(); // sessionId -> resolve(), waiting for UserPromptSubmit after a "Send to VS Code"
// Phone message IDs already taken (last 500), with their latest result, so resends after a reconnect
// don't deliver the same message twice.
const handledSends = new Map();
function rememberSend(id, result) {
  handledSends.delete(id);
  handledSends.set(id, result);
  if (handledSends.size > 500) handledSends.delete(handledSends.keys().next().value);
}
const launches = new Map();   // CCR_ORIGIN token -> { ws, placeholderId, title } for sessions started from the phone

// Starts claude in tmux and immediately shows it on the phone as a "Starting…" session with a live
// terminal, so first-run questions (like folder trust) can be answered from the phone. Claude's
// hooks only start once those are answered; SessionStart then swaps in the real session.
async function launchTerminal(ws, cwd, args, title) {
  const bin = findClaudeBinary();
  if (!bin) return toast(ws, 'Could not find the claude binary on the Mac.', 'error');
  const origin = crypto.randomBytes(8).toString('hex');
  let pane;
  try {
    ({ pane } = await term.newSession(cwd, bin, args, { CCR_ORIGIN: origin }));
  } catch (e) {
    if (e.code === 'ENOENT') {
      return toast(ws, 'Terminal sessions need tmux or GNU screen on the Mac, and neither was found.', 'error');
    }
    return toast(ws, `tmux failed: ${e.message}`, 'error');
  }
  const placeholderId = `launch-${origin}`;
  sessions.set(placeholderId, {
    id: placeholderId, cwd, project: path.basename(cwd) || '~', title, entrypoint: 'cli', termId: pane,
    status: 'working', activity: 'Starting Claude…', lastMessage: null, lastPrompt: null, permissionMode: null,
    startedAt: Date.now(), updatedAt: Date.now(), transcriptPath: null, lastHookAt: Date.now(), placeholder: true,
  });
  launches.set(origin, { ws, placeholderId, title });
  setTimeout(() => {
    if (!launches.has(origin)) return;
    launches.delete(origin);
    sessions.delete(placeholderId);
    broadcastState();
  }, 30 * 60e3);
  broadcastState();
  setTimeout(() => { if (ws.readyState === 1) ws.send(JSON.stringify({ t: 'opened', sessionId: placeholderId })); }, 150);
  log(`launched ${title} in ${cwd} (${pane})`);
}

function upsertSession(ev, headers) {
  const id = ev.session_id;
  if (!id) return null;
  let s = sessions.get(id);
  if (!s) {
    s = {
      id, cwd: ev.cwd, project: path.basename(ev.cwd || '') || '~', title: null,
      entrypoint: headers['x-entrypoint'] || 'cli', termId: null, status: 'idle',
      activity: null, lastMessage: null, lastPrompt: null, permissionMode: null,
      startedAt: Date.now(), updatedAt: Date.now(), transcriptPath: null,
    };
    sessions.set(id, s);
  }
  if (ev.cwd) { s.cwd = ev.cwd; s.project = path.basename(s.rootDir ?? ev.cwd) || '~'; }
  if (ev.transcript_path) s.transcriptPath = ev.transcript_path;
  if (ev.permission_mode) s.permissionMode = ev.permission_mode;
  // Which terminal Claude runs in, if any: a tmux pane, or a GNU screen session ($STY).
  const pane = headers['x-tmux-pane'];
  const sty = headers['x-screen'];
  if (pane && /^%\d+$/.test(pane)) s.termId = pane;
  else if (sty && /^\d+\.[\w.-]+$/.test(sty)) s.termId = `screen:${sty}`;
  if (headers['x-entrypoint']) s.entrypoint = headers['x-entrypoint'];
  markPhoneSession(s);
  s.updatedAt = Date.now();
  s.lastHookAt = Date.now();
  return s;
}

// Claude Code writes one ~/.claude/sessions/<pid>.json per running session. Reading it lets the phone
// see sessions that have been quiet since the bridge started, and notice when their process exits.
const REGISTRY_DIR = path.join(os.homedir(), '.claude/sessions');
const PROJECTS_DIR = path.join(os.homedir(), '.claude/projects');

function findTranscript(sessionId) {
  try {
    for (const d of fs.readdirSync(PROJECTS_DIR)) {
      const f = path.join(PROJECTS_DIR, d, `${sessionId}.jsonl`);
      if (fs.existsSync(f)) return f;
    }
  } catch {}
  return null;
}

function pidAlive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

// Sessions started or continued from the phone run as short background processes, so after the bridge
// restarts nothing points at them any more. Bring back the ones changed in the last 7 days, as idle.
function restorePhoneSessions() {
  if (typeof phoneSessions === 'undefined') return false;
  let added = false;
  for (const [id, p] of phoneSessions) {
    if (sessions.has(id)) continue;
    const file = findTranscript(id);
    if (!file) continue;
    let mtime = 0;
    try { mtime = fs.statSync(file).mtimeMs; } catch { continue; }
    if (Date.now() - mtime > 7 * 86400e3) continue;
    const s = {
      id, cwd: p.cwd, rootDir: p.cwd, project: path.basename(p.cwd) || '~', title: p.title ?? null,
      entrypoint: 'phone', phone: true, termId: null, status: 'idle', activity: null, lastMessage: null,
      lastPrompt: null, permissionMode: null, startedAt: mtime, updatedAt: mtime, transcriptPath: file, lastHookAt: 0,
    };
    sessions.set(id, s);
    pollTranscript(s);
    added = true;
  }
  return added;
}

function scanRegistry() {
  if (restorePhoneSessions()) broadcastState();
  let files = [];
  try { files = fs.readdirSync(REGISTRY_DIR).filter(f => f.endsWith('.json')); } catch { return; }
  const alive = new Set();
  let changed = false;
  for (const f of files) {
    let r;
    try { r = JSON.parse(fs.readFileSync(path.join(REGISTRY_DIR, f), 'utf8')); } catch { continue; }
    if (!r.sessionId || !r.pid || !pidAlive(r.pid)) continue;
    alive.add(r.sessionId);
    let s = sessions.get(r.sessionId);
    if (!s) {
      s = {
        id: r.sessionId, cwd: r.cwd, project: path.basename(r.cwd || '') || '~', title: null,
        entrypoint: r.entrypoint || 'cli', termId: null, status: 'idle', activity: null,
        lastMessage: null, lastPrompt: null, permissionMode: null, startedAt: r.startedAt ?? Date.now(),
        updatedAt: r.statusUpdatedAt ?? r.updatedAt ?? r.startedAt ?? Date.now(),
        transcriptPath: findTranscript(r.sessionId), lastHookAt: 0,
      };
      sessions.set(s.id, s);
      pollTranscript(s);
      changed = true;
    }
    s.pid = r.pid;
    s.name = r.name ?? null;
    // The folder the session started in (the one VS Code has open). Hook cwd follows `cd` instead.
    if (r.cwd && !s.rootDir) {
      s.rootDir = r.cwd;
      s.project = path.basename(r.cwd) || '~';
      changed = true;
    }
    // Hooks know more (approvals, tool activity); the registry only fills in when hooks are quiet.
    if (Date.now() - (s.lastHookAt ?? 0) > 15e3 && s.status !== 'ended') {
      const st = r.status === 'busy' ? 'working' : 'idle';
      if (st !== s.status) { s.status = st; if (st === 'idle') s.activity = null; changed = true; }
    }
  }
  for (const s of sessions.values()) {
    if (s.pid && !alive.has(s.id) && s.status !== 'ended') {
      // A phone session's process exits after each turn; the session itself carries on.
      if (s.phone) { s.status = 'idle'; s.pid = null; changed = true; continue; }
      s.status = 'ended';
      s.activity = null;
      s.updatedAt = Date.now();
      releaseSession(s.id);
      changed = true;
    }
  }
  for (const s of [...sessions.values()]) {
    if (s.placeholder) term.paneAlive(s.termId).then(ok => { if (!ok && sessions.delete(s.id)) broadcastState(); });
  }
  if (changed) broadcastState();
}
setInterval(scanRegistry, 4000);

setInterval(() => {
  let changed = false;
  for (const s of sessions.values()) {
    if (s.phone && !running.has(s.id) && s.status === 'working' && Date.now() - (s.lastHookAt ?? 0) > 20e3) {
      s.status = 'idle'; s.activity = null; changed = true;
      if (drainQueued(s)) continue;
    }
  }
  if (changed) broadcastState();
}, 5000);

// A session started from the phone can stop at Claude Code's first-run screens before any hook runs
// (Claude has never run in Terminal on that Mac, or never in that folder). Watch its screen and:
//   theme picker   -> accept the default (only colours)
//   safety notice  -> ask on the phone, like an approval
//   folder trust   -> ask on the phone, like an approval
//   login          -> tell the phone; logging in has to happen on the Mac
const FIRST_RUN = [
  { key: 'trust', re: /Is this a project you created or one you trust\?|Do you trust the files in this folder\?/,
    ask: s => ({ toolName: 'Folder trust', summary: s.cwd,
      detail: { type: 'command', text: s.cwd, description: 'Claude Code asks whether you trust this folder before it starts. Allow answers "Yes, I trust this folder".' } }),
    allow: ['down', 'enter'], deny: ['esc'], activity: 'Waiting: trust this folder?' },
  { key: 'notice', re: /Press Enter to continue/,
    ask: () => ({ toolName: 'Claude first-time notice', summary: 'Claude can make mistakes; review its actions.',
      detail: { type: 'command', text: 'Claude can make mistakes. Review its actions, especially when it runs code. Only use it with code you trust.', description: 'Claude Code shows this once, the first time it runs in Terminal on this Mac. Allow continues.' } }),
    allow: ['enter'], deny: ['ctrlc'], activity: 'Waiting: first-time notice' },
  { key: 'theme', re: /To change this later, run \/theme|Choose the text style/, auto: ['enter'] },
  { key: 'login', re: /Select login method|Log in with your Anthropic|login method/i,
    notice: 'Claude in Terminal needs a one-time login on the Mac: open Terminal there, run claude, and log in. Then start the session again.' },
];

setInterval(() => {
  for (const s of [...sessions.values()]) {
    if (!s.placeholder || s.firstRunBusy) continue;
    s.firstRunDone ??= new Set();
    term.capture(s.termId).then(async raw => {
      const screen = raw.replace(/\x1b\[[0-9;]*m/g, '');
      const step = FIRST_RUN.find(f => !s.firstRunDone.has(f.key) && f.re.test(screen));
      if (!step || s.firstRunBusy) return;
      s.firstRunBusy = true;
      try {
        if (step.auto) {
          await term.sendKeys(s.termId, step.auto);
          s.firstRunDone.add(step.key);
          log(`first-run ${step.key}: accepted default in ${s.cwd}`);
          return;
        }
        if (step.notice) {
          s.firstRunDone.add(step.key);
          s.activity = 'Needs login on the Mac';
          broadcastState();
          notifyPhone({ kind: 'notice', sessionId: s.id, project: s.project, summary: step.notice });
          log(`first-run ${step.key}: told phone`);
          return;
        }
        s.activity = step.activity;
        broadcastState();
        const decision = await holdRequest({
          kind: 'permission', sessionId: s.id, project: s.project, suggestions: [], answerable: true, ...step.ask(s),
        }, 30 * 60e3);
        if (!sessions.has(s.id)) return;
        s.firstRunDone.add(step.key);
        if (decision?.behavior === 'allow') {
          for (const k of step.allow) { await term.sendKeys(s.termId, [k]); await new Promise(r => setTimeout(r, 200)); }
          s.activity = 'Starting Claude…';
          log(`first-run ${step.key}: allowed from phone in ${s.cwd}`);
        } else if (decision) {
          await term.sendKeys(s.termId, step.deny);
          log(`first-run ${step.key}: declined from phone in ${s.cwd}`);
        }
        broadcastState();
      } finally {
        s.firstRunBusy = false;
      }
    }).catch(() => {});
  }
}, 1000);

function markPhoneSession(s) {
  const p = phoneSessions.get(s.id);
  if (!p) return;
  s.phone = true;
  s.entrypoint = 'phone';
  s.rootDir ??= p.cwd;
  s.project = path.basename(p.cwd) || s.project;
  if (!s.title && p.title) s.title = p.title;
}

function sessionView(s) {
  const reqs = [...pending.values()].map(p => p.info).filter(i => i.sessionId === s.id);
  let status = s.status;
  if (reqs.some(r => r.kind === 'permission')) status = 'needs_permission';
  else if (reqs.some(r => r.kind === 'question')) status = 'needs_answer';
  else if (reqs.some(r => r.kind === 'stop')) status = 'waiting_input';
  const tail = tails.get(s.id);
  return {
    id: s.id, cwd: s.rootDir ?? s.cwd, project: s.project, title: tail?.title ?? s.title ?? s.name ?? null,
    entrypoint: s.entrypoint, hasMirror: !!s.termId, status, activity: s.activity,
    lastMessage: s.lastMessage, lastPrompt: s.lastPrompt, permissionMode: s.permissionMode,
    updatedAt: s.updatedAt, queued: (queued.get(s.id) ?? []).length,
    holdingForPhone: reqs.some(r => r.kind === 'stop'),
    settings: chatSettings.get(s.id) ?? null, stopping: stopRequested.has(s.id),
  };
}

function suggestionLabel(sug) {
  if (sug.type === 'addRules') {
    const rules = (sug.rules ?? []).map(r => r.ruleContent ? `${r.toolName}(${r.ruleContent})` : r.toolName).join(', ');
    const where = { session: 'this session', localSettings: 'this project', projectSettings: 'this project', userSettings: 'all projects' }[sug.destination] ?? sug.destination;
    return `Always allow ${rules} (${where})`;
  }
  if (sug.type === 'setMode') return `Allow and switch to ${sug.mode} mode`;
  if (sug.type === 'addDirectories') return `Allow and add ${(sug.directories ?? []).join(', ')}`;
  return `Allow (${sug.type})`;
}

function holdRequest(info, maxMs, abort, key = null) {
  return new Promise(resolve => {
    const id = crypto.randomUUID();
    info.id = id;
    info.createdAt = Date.now();
    const finish = output => {
      const p = pending.get(id);
      if (!p) return;
      clearTimeout(p.timer);
      pending.delete(id);
      const s = sessions.get(info.sessionId);
      if (s) s.updatedAt = Date.now();
      broadcastState();
      resolve(output);
    };
    const timer = setTimeout(() => finish(null), maxMs);
    pending.set(id, { info, resolve: finish, timer, key });
    abort?.onClose(() => finish(null));
    broadcastState();
    notifyPhone(info);
  });
}

function releaseAll(reason) {
  let n = 0;
  for (const p of [...pending.values()]) { p.resolve(null); n++; }
  if (n) log(`released ${n}: ${reason}`);
  return n;
}

function releaseSession(sessionId, kinds = null) {
  for (const p of [...pending.values()]) {
    if (p.info.sessionId === sessionId && (!kinds || kinds.includes(p.info.kind))) p.resolve(null);
  }
}

// Permission prompts show on the Mac and the phone at once. Claude Code doesn't cancel the hook
// when you answer on the Mac, so infer it from what the session does next.
function clearAnsweredElsewhere(ev) {
  const kind = ev.hook_event_name;
  if (kind === 'PostToolUse' || kind === 'PostToolUseFailure') {
    const key = `${ev.tool_name}:${JSON.stringify(ev.tool_input ?? {})}`;
    for (const p of [...pending.values()]) {
      if (p.info.sessionId !== ev.session_id) continue;
      // Answering a question on the Mac adds the answers to its input, so match questions by tool name.
      if (p.key === key || (p.info.kind === 'question' && p.info.toolName === ev.tool_name)) p.resolve(null);
    }
  } else if (kind === 'UserPromptSubmit' || kind === 'Stop' || kind === 'SessionEnd') {
    releaseSession(ev.session_id, ['permission', 'question']);
  } else if (kind === 'PreToolUse' && ev.tool_name !== 'AskUserQuestion') {
    // Claude has moved on to another tool, so any question it asked has been answered.
    releaseSession(ev.session_id, ['question']);
  }
}

const PERMISSION_HOLD_MS = 58 * 60e3; // hook timeout is 3660s

async function handleHook(ev, headers, abort) {
  const kind = ev.hook_event_name;
  const s = upsertSession(ev, headers);
  if (!s) return null;
  clearAnsweredElsewhere(ev);
  pollTranscript(s);

  switch (kind) {
    case 'SessionStart': {
      s.status = 'idle';
      s.activity = null;
      broadcastState();
      const origin = headers['x-ccr-origin'];
      const launch = origin && launches.get(origin);
      if (launch?.headless) {
        const first = !launch.sessionId;
        launch.sessionId = s.id;
        running.set(s.id, running.get(s.id) ?? launch.child ?? null);
        if (!phoneSessions.has(s.id)) { phoneSessions.set(s.id, { cwd: launch.cwd, title: launch.title }); savePhoneSessions(); }
        if (first && launch.settings && Object.keys(launch.settings).length && !chatSettings.has(s.id)) { chatSettings.set(s.id, launch.settings); saveChatSettings(); }
        markPhoneSession(s);
        if (!s.title && launch.title) s.title = launch.title;
        broadcastState();
        if (first && launch.ws.readyState === 1) setTimeout(() => launch.ws.send(JSON.stringify({ t: 'opened', sessionId: s.id })), 150);
      } else if (launch) {
        launches.delete(origin);
        sessions.delete(launch.placeholderId);
        if (!s.title) s.title = launch.title;
        broadcastState();
        // Anyone watching the placeholder moves to the real session.
        for (const [cws, c] of clients) {
          if ((cws === launch.ws || c.subscribed === launch.placeholderId) && cws.readyState === 1) {
            setTimeout(() => cws.send(JSON.stringify({ t: 'opened', sessionId: s.id })), 150);
          }
        }
      }
      return null;
    }

    case 'UserPromptSubmit':
      stopRequested.delete(s.id);   // a new turn starts fresh
      vscodeSends.get(s.id)?.(String(ev.prompt ?? ''));
      s.idlePinged = false;
      s.status = 'working';
      s.lastPrompt = String(ev.prompt ?? '').slice(0, 500);
      s.activity = 'Thinking…';
      broadcastState();
      return null;

    case 'PreToolUse': {
      if (stopRequested.has(s.id)) {
        return { continue: false, stopReason: 'Stopped from the phone.', hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: 'Stopped from the phone.' } };
      }
      s.status = 'working';
      s.activity = `${ev.tool_name}: ${toolSummary(ev.tool_name, ev.tool_input)}`.slice(0, 200);
      broadcastState();
      if (ev.tool_name !== 'AskUserQuestion') return null;
      // At the Mac the question reaches the phone through PermissionRequest instead.
      if (!away) return null;
      const answers = await holdRequest({
        kind: 'question', sessionId: s.id, project: s.project, answerable: true,
        toolName: ev.tool_name, questions: ev.tool_input?.questions ?? [],
      }, PERMISSION_HOLD_MS, abort);
      if (!answers) return null;
      return {
        hookSpecificOutput: {
          hookEventName: 'PreToolUse', permissionDecision: 'allow',
          updatedInput: { ...ev.tool_input, answers },
        },
      };
    }

    case 'PostToolUse':
    case 'PostToolUseFailure': {
      if (stopRequested.has(s.id)) return { continue: false, stopReason: 'Stopped from the phone.' };
      s.status = 'working';
      s.activity = 'Thinking…';
      broadcastState();
      // A message queued while Claude works reaches it at the next step, not only when the whole turn ends.
      const waiting = takeQueued(s);
      if (!waiting) return null;
      return { hookSpecificOutput: { hookEventName: kind, additionalContext: `${PHONE_PREFIX}\n\n${waiting}` } };
    }

    case 'PermissionRequest': {
      // Claude's multiple-choice questions can arrive as a permission request. Show them as a
      // question on the phone and answer through updatedInput, the way the Mac dialog would.
      if (ev.tool_name === 'AskUserQuestion') {
        if (!devices.length) return null;
        const answers = await holdRequest({
          kind: 'question', sessionId: s.id, project: s.project, answerable: true,
          toolName: ev.tool_name, questions: ev.tool_input?.questions ?? [],
        }, PERMISSION_HOLD_MS, abort, `${ev.tool_name}:${JSON.stringify(ev.tool_input ?? {})}`);
        if (!answers) return null;
        log(`phone answered question in ${s.project}`);
        return {
          hookSpecificOutput: {
            hookEventName: 'PermissionRequest',
            decision: { behavior: 'allow', updatedInput: { ...ev.tool_input, answers } },
          },
        };
      }
      const suggestions = Array.isArray(ev.permission_suggestions) ? ev.permission_suggestions : [];
      const info = {
        kind: 'permission', sessionId: s.id, project: s.project, toolName: ev.tool_name,
        summary: toolSummary(ev.tool_name, ev.tool_input).slice(0, 2000),
        detail: permissionDetail(ev.tool_name, ev.tool_input),
        suggestions: suggestions.map((sug, i) => ({ index: i, label: suggestionLabel(sug) })),
        answerable: true,
      };
      if (!devices.length) return null;
      s.activity = `Waiting for approval: ${ev.tool_name}`;
      const decision = await holdRequest(info, PERMISSION_HOLD_MS, abort, `${ev.tool_name}:${JSON.stringify(ev.tool_input ?? {})}`);
      if (!decision) return null;
      if (decision.behavior === 'allow') {
        const out = { behavior: 'allow' };
        if (ev.tool_name === 'ExitPlanMode') out.updatedInput = ev.tool_input ?? {};
        if (Number.isInteger(decision.suggestion) && suggestions[decision.suggestion]) {
          out.updatedPermissions = [suggestions[decision.suggestion]];
        }
        return { hookSpecificOutput: { hookEventName: 'PermissionRequest', decision: out } };
      }
      return {
        hookSpecificOutput: {
          hookEventName: 'PermissionRequest',
          decision: {
            behavior: 'deny',
            message: decision.message ? `Denied from phone: ${decision.message}` : 'The user denied this from their phone.',
            interrupt: !!decision.interrupt,
          },
        },
      };
    }

    case 'Notification': {
      const type = ev.notification_type;
      if (type === 'idle_prompt') { s.status = 'idle'; broadcastState(); }
      // Permission prompts are already announced by PermissionRequest; turn ends by Stop.
      if (type === 'permission_prompt' || type === 'agent_completed') return null;
      if (type === 'idle_prompt') {
        // Already pinged by Stop (or by the held reply) for this turn.
        if (!s.idlePinged) notifyPhone({ kind: 'waiting', sessionId: s.id, project: s.project, summary: ev.message ?? '' });
        s.idlePinged = true;
      } else if (ev.message) {
        notifyPhone({ kind: 'notice', sessionId: s.id, project: s.project, summary: ev.message });
      }
      return null;
    }

    case 'Stop': {
      s.status = 'idle';
      s.activity = null;
      if (stopRequested.delete(s.id)) { broadcastState(); return null; }
      if (ev.last_assistant_message) s.lastMessage = String(ev.last_assistant_message).slice(0, 4000);
      const waiting = takeQueued(s);
      if (waiting) return phoneMessageOutput(waiting);
      broadcastState();
      s.idlePinged = true;
      // tmux sessions take phone messages as real keystrokes, and a headless first turn must end so it
      // can open in VS Code: never hold those.
      if (!away || s.termId || s.phone) {
        notifyPhone({ kind: 'done', sessionId: s.id, project: s.project, summary: (s.lastMessage ?? 'Claude finished.').slice(0, 300) });
        return null;
      }
      const reply = await holdRequest({
        kind: 'stop', sessionId: s.id, project: s.project,
        summary: (s.lastMessage ?? 'Claude finished.').slice(0, 300),
      }, (locked ? config.lockedHoldSec : config.stopHoldSec) * 1000, abort);
      if (!reply) return null;
      s.status = 'working';
      s.activity = 'Thinking…';
      s.lastPrompt = reply.slice(0, 500);
      broadcastState();
      return phoneMessageOutput(reply);
    }

    case 'SessionEnd':
      releaseSession(s.id);
      s.status = s.phone ? 'idle' : 'ended';
      s.activity = null;
      broadcastState();
      return null;

    default:
      return null;
  }
}

// Queued phone messages remember how to tell the phone they've been delivered.
function queueMessage(s, text, report = null) {
  const q = queued.get(s.id) ?? [];
  q.push({ text, report });
  queued.set(s.id, q);
  broadcastState();
}

// Takes every queued message for a session, tells each phone it's been delivered, returns the joined text.
function takeQueued(s) {
  const q = queued.get(s.id);
  if (!q?.length) return null;
  queued.delete(s.id);
  for (const item of q) if (typeof item === 'object') item.report?.('sent');
  broadcastState();
  log(`delivered ${q.length} queued phone message(s) to ${s.project}`);
  return q.map(item => (typeof item === 'string' ? item : item.text)).join('\n\n');
}

function phoneMessageOutput(text) {
  return {
    hookSpecificOutput: {
      hookEventName: 'Stop',
      additionalContext: `${PHONE_PREFIX}\n\n${text}`,
    },
  };
}

function permissionDetail(tool, input = {}) {
  if (tool === 'Edit') return { type: 'diff', file: input.file_path, old: String(input.old_string ?? '').slice(0, 4000), new: String(input.new_string ?? '').slice(0, 4000) };
  if (tool === 'Write') return { type: 'file', file: input.file_path, text: String(input.content ?? '').slice(0, 4000) };
  if (tool === 'Bash') return { type: 'command', text: String(input.command ?? ''), description: input.description ?? null };
  if (tool === 'ExitPlanMode') return { type: 'plan', text: String(input.plan ?? '').slice(0, 8000) };
  return { type: 'json', text: JSON.stringify(input, null, 2).slice(0, 4000) };
}

// ---------- transcript & screen mirror ----------

function pollTranscript(s) {
  if (!s.transcriptPath) return;
  let t = tails.get(s.id);
  if (!t || t.file !== s.transcriptPath) { t = new TranscriptTail(s.transcriptPath); tails.set(s.id, t); }
  const queuedBefore = t.enqueues;
  const fresh = t.poll();
  if (fresh.length) sendToSubscribers(s.id, { t: 'items', sessionId: s.id, items: fresh, reset: false });
  const waiting = vscodeSends.get(s.id);
  if (waiting) {
    for (const it of fresh) if (it.kind === 'user') waiting(it.text ?? '');
    if (t.enqueues > queuedBefore) waiting('(queued for the running turn)');
  }
}

setInterval(() => { for (const id of vscodeSends.keys()) { const s = sessions.get(id); if (s) pollTranscript(s); } }, 700);

const lastScreen = new Map();
setInterval(() => {
  const watched = new Set([...clients.values()].map(c => c.subscribed).filter(Boolean));
  for (const id of watched) {
    const s = sessions.get(id);
    if (!s) continue;
    pollTranscript(s);
    if (s.termId) {
      term.capture(s.termId).then(text => {
        if (lastScreen.get(id) === text) return;
        lastScreen.set(id, text);
        sendToSubscribers(id, { t: 'screen', sessionId: id, text });
      }).catch(() => {});
    }
  }
}, 500);

// ---------- phone notifications (ntfy) ----------

function phoneInForeground() {
  return [...clients.values()].some(c => c.foreground);
}

// Markdown → one tidy paragraph for a notification body.
function plain(text, max = 180) {
  let t = String(text ?? '')
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/[*_`#>|]+/g, '')
    .replace(/^\s*[-•]\s+/gm, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (t.length <= max) return t;
  const cut = t.slice(0, max);
  const stop = Math.max(cut.lastIndexOf('. '), cut.lastIndexOf('? '), cut.lastIndexOf('! '));
  return (stop > max * 0.5 ? cut.slice(0, stop + 1) : cut.replace(/\s+\S*$/, '') + '…');
}

const NOTICE = {
  permission: { subtitle: 'Needs your approval', tag: 'lock', priority: 5 },
  question: { subtitle: 'Claude has a question', tag: 'question', priority: 5 },
  stop: { subtitle: 'Waiting for your reply', tag: 'speech_balloon', priority: 4 },
  done: { subtitle: 'Task complete', tag: 'white_check_mark', priority: 3 },
  waiting: { subtitle: 'Waiting for your input', tag: 'hourglass', priority: 4 },
  notice: { subtitle: 'Notification', tag: 'bell', priority: 3 },
};

function describe(info) {
  const s = sessions.get(info.sessionId);
  const sessionTitle = s ? (tails.get(s.id)?.title ?? s.title ?? s.name) : null;
  const title = sessionTitle ? `${info.project} · ${plain(sessionTitle, 40)}` : info.project;
  let body;
  switch (info.kind) {
    case 'permission':
      body = `${info.toolName} · ${plain(info.summary, 150)}`;
      break;
    case 'question': {
      const q = info.questions?.[0];
      body = q ? `${plain(q.question, 120)}\n${q.options.map(o => o.label).join('  ·  ')}` : 'Open to answer';
      if ((info.questions?.length ?? 0) > 1) body += `\n+${info.questions.length - 1} more`;
      break;
    }
    default:
      body = plain(info.summary, 180) || 'Open CC Remote';
  }
  if ((info.kind === 'question') && !info.answerable) body += '\nAnswer on the Mac';
  return { title, subtitle: NOTICE[info.kind]?.subtitle ?? '', body };
}

// Sends one ntfy push, regardless of whether the app is open (used by `ccr test-notify`).
async function ntfyPush({ title, message, priority = 4, tags = ['bell'], click }) {
  const res = await fetch(config.ntfyServer, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ topic: config.ntfyTopic, title, message, priority, tags, click }),
    signal: AbortSignal.timeout(8000),
  });
  if (!res.ok) throw new Error(`ntfy answered ${res.status}`);
  return res.json();
}

// Every notification is kept (last 200) so the phone can show a history.
const HISTORY_FILE = path.join(STATE_DIR, 'notifications.json');
let history = (() => { try { return JSON.parse(fs.readFileSync(HISTORY_FILE, 'utf8')); } catch { return []; } })();
let historyTimer = null;
function remember(item) {
  history.unshift(item);
  if (history.length > 200) history.length = 200;
  clearTimeout(historyTimer);
  historyTimer = setTimeout(() => fs.writeFile(HISTORY_FILE, JSON.stringify(history), () => {}), 500);
}

// First run: fill the history from what ntfy still has cached (about the last 12 hours).
async function backfillHistory() {
  if (history.length || !config.ntfyTopic) return;
  try {
    const res = await fetch(`${config.ntfyServer}/${config.ntfyTopic}/json?poll=1&since=12h`, { signal: AbortSignal.timeout(10000) });
    const lines = (await res.text()).split('\n').filter(Boolean).map(l => JSON.parse(l)).filter(m => m.event === 'message');
    const kinds = Object.fromEntries(Object.entries(NOTICE).map(([k, v]) => [v.subtitle, k]));
    for (const m of lines) {
      const [subtitle, ...rest] = String(m.title ?? '').split(' — ');
      const sessionId = /ccremote:\/\/session\/([^?]+)/.exec(m.click ?? '')?.[1];
      if (!sessionId) continue;
      history.unshift({ id: m.id, at: m.time * 1000, kind: kinds[subtitle] ?? 'notice', sessionId, title: rest.join(' — '), subtitle, body: m.message ?? '' });
    }
    history.sort((a, b) => b.at - a.at);
    if (history.length) { fs.writeFile(HISTORY_FILE, JSON.stringify(history), () => {}); log(`notification history: ${history.length} from ntfy`); }
  } catch (e) {
    log('notification history backfill failed:', e.message);
  }
}
setTimeout(backfillHistory, 3000);

async function notifyPhone(info) {
  // Only phones paired with this Mac get anything; nothing is sent before pairing.
  if (!devices.length) return;
  const { title, subtitle, body } = describe(info);
  const item = { id: crypto.randomUUID(), at: Date.now(), kind: info.kind, sessionId: info.sessionId, title, subtitle, body };
  remember(item);

  // App open: it shows a native banner (with Allow/Deny for approvals) from this event.
  const event = JSON.stringify({
    t: 'event', kind: info.kind, sessionId: info.sessionId, requestId: info.id ?? null,
    title, subtitle, body, answerable: !!info.answerable, item,
  });
  for (const [ws, c] of clients) if (c.foreground && ws.readyState === 1) ws.send(event);
  // Phones in the background still get it into their history when they're connected.
  const quiet = JSON.stringify({ t: 'notification', item });
  for (const [ws, c] of clients) if (!c.foreground && ws.readyState === 1) ws.send(quiet);
  if (phoneInForeground() || !config.ntfyTopic) return;

  // App closed: push through ntfy. Turn-finished pings are skipped while you're typing on the Mac.
  if ((info.kind === 'done' || info.kind === 'waiting' || info.kind === 'notice') && idleSec < 20) return;
  const meta = NOTICE[info.kind] ?? NOTICE.notice;
  try {
    await fetch(config.ntfyServer, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        topic: config.ntfyTopic,
        title: `${subtitle} — ${title}`,
        message: config.ntfyDetail ? body : 'Open CC Remote',
        tags: [meta.tag],
        priority: meta.priority,
        click: `ccremote://session/${info.sessionId}?mac=${FINGERPRINT.slice(0, 16)}`,
      }),
      signal: AbortSignal.timeout(5000),
    });
  } catch (e) {
    log('ntfy failed:', e.message);
  }
}

// ---------- phone protocol ----------

const clients = new Map(); // ws -> { device, subscribed, foreground }

function snapshot() {
  const list = [...sessions.values()]
    .filter(s => s.status !== 'ended' || Date.now() - s.updatedAt < 30 * 60e3)
    .sort((a, b) => b.updatedAt - a.updatedAt)
    .map(sessionView);
  return {
    t: 'state', mac: HOST, away, locked, awayMode: config.awayMode, idleThresholdSec: config.idleThresholdSec,
    ntfyTopic: config.ntfyTopic, ntfyServer: config.ntfyServer,
    port: config.port, addresses: [...lanAddresses(), ...publicAddrs].map(a => ({ address: a.address, kind: a.kind })),
    security: security.summary(), models: modelChoices(),
    sessions: list,
    pending: [...pending.values()].map(p => p.info).filter(i => i.kind !== 'stop'),
  };
}

let stateTimer = null;
function broadcastState() {
  if (stateTimer) return;
  stateTimer = setTimeout(() => {
    stateTimer = null;
    const msg = JSON.stringify(snapshot());
    for (const ws of clients.keys()) if (ws.readyState === 1) ws.send(msg);
  }, 60);
}

function sendToSubscribers(sessionId, obj) {
  const msg = JSON.stringify(obj);
  for (const [ws, c] of clients) if (c.subscribed === sessionId && ws.readyState === 1) ws.send(msg);
}

function toast(ws, text, level = 'info') {
  if (ws.readyState === 1) ws.send(JSON.stringify({ t: 'toast', text, level }));
}

async function onPhoneMessage(ws, c, m) {
  switch (m.t) {
    case 'fg':
      c.foreground = !!m.value;
      return;

    case 'subscribe': {
      c.subscribed = m.sessionId;
      const s = sessions.get(m.sessionId);
      if (!s) return;
      pollTranscript(s);
      const t = tails.get(s.id);
      ws.send(JSON.stringify({ t: 'items', sessionId: s.id, items: t ? t.items.slice(-200) : [], reset: true }));
      lastScreen.delete(s.id);
      return;
    }

    case 'unsubscribe':
      c.subscribed = null;
      return;

    // Set, change or turn off the two-step password from the phone. Changing it needs the current one.
    case 'setPassword': {
      const reply = (ok, error) => ws.send(JSON.stringify({ t: 'passwordResult', ok, error: error ?? null, security: security.summary() }));
      if (security.hasPassword()) {
        const r = security.checkPassword(m.current, c.ip);
        if (!r.ok) {
          if (r.alert) alertOwner(`wrong two-step passwords on "${c.device.name}"`, c.ip);
          return reply(false, r.error === 'Wrong password.' ? 'The current password is wrong.' : r.error);
        }
      }
      try { security.setPassword(m.password ?? null); } catch (e) { return reply(false, e.message); }
      // Everyone paired now counts as confirmed; the routine checks start from here.
      for (const d of devices) { d.verifiedAt = Date.now(); d.pwCheckDue = security.nextCheck(); }
      saveDevices();
      log(`two-step password ${m.password ? 'set' : 'removed'} from ${c.device.name}`);
      reply(true);
      broadcastState();
      return;
    }

    case 'decide': {
      const p = pending.get(m.requestId);
      if (!p) return toast(ws, 'That request was already answered.');
      if (p.info.kind === 'permission') {
        log(`phone ${m.behavior} ${p.info.toolName} in ${p.info.project}`);
        p.resolve({ behavior: m.behavior === 'allow' ? 'allow' : 'deny', suggestion: m.suggestion, message: m.message, interrupt: m.interrupt });
      } else if (p.info.kind === 'question') {
        if (m.behavior === 'release') p.resolve(null);
        else p.resolve(m.answers ?? {});
      }
      return;
    }

    case 'send': {
      const s = sessions.get(m.sessionId);
      // Images from the phone are saved on the Mac and passed to Claude as file paths it can open.
      const paths = saveUploads(m.images);
      // Files (PDF, Word, text) are saved the same way; the default wording must match the phone's (BridgeClient.defaultText).
      const { saved: files, skipped } = await saveFiles(m.files, UPLOADS_DIR, log);
      if (skipped.length) toast(ws, `Not sent: ${skipped.join('; ')}.`, 'error');
      let text = String(m.text ?? '').trim();
      if (paths.length || files.length) {
        const fallback = files.length && !paths.length ? 'Please look at the attached file.'
          : paths.length && !files.length ? 'Please look at the attached image.' : 'Please look at the attachments.';
        text = `${text || fallback}\n\n${[
          ...paths.map(p => `[Image attached from my phone: ${p}]`),
          ...files.map(f => `[File attached from my phone: ${f.path} (${f.note})]`),
        ].join('\n')}`;
      }
      if (!s || !text) return;
      // The phone resends messages after a reconnect; one this bridge already took is never delivered twice.
      if (m.clientId && handledSends.has(m.clientId)) {
        const prev = handledSends.get(m.clientId);
        log(`duplicate send ${m.clientId.slice(0, 8)} ignored (${prev.status})`);
        if (ws.readyState === 1) ws.send(JSON.stringify({ t: 'sendResult', clientId: m.clientId, sessionId: s.id, status: prev.status, note: prev.note }));
        return;
      }
      if (m.clientId) rememberSend(m.clientId, { status: 'sending', note: null });
      // The phone shows the message right away and updates it from this result (sent / queued / failed).
      const report = (status, note = null) => {
        if (m.clientId) rememberSend(m.clientId, { status, note });
        // The phone may have reconnected meanwhile: answer on every connection of that phone.
        const targets = m.clientId ? [...clients.keys()].filter(w => clients.get(w)?.device?.id === c.device.id) : [ws];
        for (const w of targets.length ? targets : [ws]) {
          if (m.clientId && w.readyState === 1) w.send(JSON.stringify({ t: 'sendResult', clientId: m.clientId, sessionId: s.id, status, note }));
        }
        if (!m.clientId && note) toast(ws, note, status === 'failed' ? 'error' : 'info');
      };
      const enqueue = note => { queueMessage(s, text, report); report('queued', note); };
      const hold = [...pending.values()].find(p => p.info.sessionId === s.id && p.info.kind === 'stop');
      if (s.phone && !hold) {
        if (running.has(s.id)) return enqueue("Claude is still working on this chat. It gets your message at its next step.");
        runPhoneTurn(ws, { cwd: s.rootDir ?? s.cwd, text, resumeId: s.id, permissionMode: s.permissionMode });
        s.status = 'working'; s.activity = 'Thinking…'; s.lastPrompt = text.slice(0, 500); broadcastState();
        return report('sent');
      }
      // VS Code chats are typed into whether Claude is idle or working (mid-turn messages reach the
      // running turn), but never while an approval or question is open there: Return could answer it.
      const vscodeChat = !hold && !s.termId && !s.phone && s.entrypoint.includes('vscode') && s.status !== 'ended';
      const promptOpen = [...pending.values()].some(p => p.info.sessionId === s.id && (p.info.kind === 'permission' || p.info.kind === 'question'))
        || s.status === 'needs_permission';
      if (vscodeChat && promptOpen) {
        log(`vscode send held back for ${s.project}: approval or question open`);
        return report('failed', 'Claude is waiting on an approval or question in this chat. Answer it first, then send again.');
      }
      // macOS blocks typing into apps behind the lock screen. Instead of queuing, continue the chat as a
      // background copy (claude -p --resume … --fork-session) and open the copy on the phone.
      if (vscodeChat && (locked || await macLocked())) {
        const title = `Copy: ${tails.get(s.id)?.title ?? s.title ?? s.project}`.slice(0, 80);
        runPhoneTurn(ws, { cwd: s.rootDir ?? s.cwd, text, resumeId: s.id, fork: true, title, permissionMode: s.permissionMode });
        log(`phone message -> ${s.project} (Mac locked: background copy)`);
        toast(ws, 'The Mac is locked, so this runs in a background copy of the chat. Opening it here…');
        return report('sent');
      }
      if (vscodeChat) return sendToVSCode(ws, s, text, { queueOnFail: true, report });
      if (hold) {
        log(`phone message -> ${s.project} (via held Stop)`);
        hold.resolve(text);
        return report('sent');
      }
      if (s.termId && await term.paneAlive(s.termId)) {
        log(`phone message -> ${s.project} (via terminal)`);
        await term.sendText(s.termId, text);
        return report('sent');
      }
      return enqueue(s.status === 'working' ? 'Claude gets it as soon as this turn finishes.' : 'Claude gets it the next time it stops in this session.');
    }

    case 'unqueue':
      queued.delete(m.sessionId);
      broadcastState();
      return;

    case 'chatSettings': {
      const st = cleanSettings(m);
      if (Object.keys(st).length) chatSettings.set(m.sessionId, st); else chatSettings.delete(m.sessionId);
      saveChatSettings();
      broadcastState();
      return toast(ws, 'Saved. Used from the next message on.');
    }

    // Stop button: end the current turn now (phone-run turns), or at Claude's next step (VS Code / Terminal).
    case 'stop': {
      const s = sessions.get(m.sessionId);
      if (!s) return;
      stopRequested.add(s.id);
      // Messages waiting for this chat aren't sent after a stop.
      for (const item of queued.get(s.id) ?? []) if (typeof item === 'object') item.report?.('failed', 'Not sent: you stopped this chat. Retry to send it.');
      queued.delete(s.id);
      // Anything it's waiting on you for is answered "no, stop".
      for (const p of [...pending.values()]) {
        if (p.info.sessionId !== s.id) continue;
        if (p.info.kind === 'permission') p.resolve({ behavior: 'deny', message: 'Stopped from the phone.', interrupt: true });
        else p.resolve(null);
      }
      const child = running.get(s.id);
      if (child?.pid) {
        try { process.kill(-child.pid, 'SIGINT'); } catch { try { child.kill('SIGINT'); } catch {} }
        setTimeout(() => { if (running.get(s.id) === child) { try { process.kill(-child.pid, 'SIGTERM'); } catch {} } }, 4000);
      }
      // Nothing running there: nothing to stop.
      if (s.status !== 'working' && !child) stopRequested.delete(s.id);
      log(`phone stopped ${s.project}`);
      broadcastState();
      return toast(ws, child?.pid ? 'Stopping…' : 'Stopping at Claude\'s next step…');
    }

    case 'keys': {
      const s = sessions.get(m.sessionId);
      if (s?.termId) await term.sendKeys(s.termId, Array.isArray(m.keys) ? m.keys.slice(0, 20) : []);
      return;
    }

    case 'setAway':
      if (false) {
        config = { ...loadConfig(), awayMode: m.mode };
        saveConfig(config);
        await tickIdle();
        broadcastState();
      }
      return;

    case 'notifications':
      return ws.send(JSON.stringify({ t: 'notifications', items: history.slice(0, 200) }));

    case 'recentDirs':
      return ws.send(JSON.stringify({ t: 'recentDirs', dirs: recentDirs() }));

    case 'newSession': {
      const cwd = String(m.cwd ?? '');
      if (!cwd.startsWith('/') || !fs.existsSync(cwd)) return toast(ws, 'That folder does not exist on the Mac.', 'error');
      // New sessions open in VS Code unless the phone explicitly asks for a terminal one.
      if (m.target !== 'terminal') {
        const text = String(m.text ?? '').trim();
        if (!text) return toast(ws, 'Type what Claude should do first.', 'error');
        return newVSCodeChat(ws, cwd, text, cleanSettings(m));
      }
      return launchTerminal(ws, cwd, [], `New session in ${path.basename(cwd)}`);
    }
  }
}

// Delivers a phone message into the real VS Code session: pre-fill via the extension's URI handler,
// press Return, then confirm with that session's own UserPromptSubmit hook.
async function sendToVSCode(ws, s, text, { queueOnFail = false, report = null } = {}) {
  report ??= (status, note) => { if (note) toast(ws, note, status === 'failed' ? 'error' : 'info'); };
  const failed = msg => {
    log(`vscode send not done for ${s.project}: ${msg.slice(0, 120)}`);
    if (!queueOnFail) return report('failed', msg);
    queueMessage(s, text, report);
    return report('queued', `${msg} Queued instead: Claude gets it the next time it stops in this session.`);
  };
  if (vscodeSends.has(s.id)) return report('failed', 'Still sending the previous message to this session. Try again in a moment.');
  // Typing into VS Code while someone is using the Mac would land in whatever they're doing.
  // Typing into VS Code while someone types elsewhere would mix the two: wait for a short pause.
  const quiet = config.vscodeQuietSec ?? 1.5;
  const deadline = Date.now() + (config.vscodeWaitSec ?? 20) * 1000;
  let now = await macIdleSeconds();
  while (now < quiet && Date.now() < deadline) {
    await new Promise(r => setTimeout(r, 250));
    now = await macIdleSeconds();
  }
  if (now < quiet) {
    return failed(`Someone was typing on the Mac nonstop for ${config.vscodeWaitSec ?? 20} seconds, so CC Remote didn't type into VS Code.`);
  }
  const title = tails.get(s.id)?.title ?? s.title ?? null;
  if (!title) return failed("This session doesn't have a title yet, so CC Remote can't confirm it's typing into the right VS Code tab.");
  const why = e => ({
    locked: "The Mac is locked, and macOS doesn't let anything type into apps behind the lock screen. Replies to a turn that's waiting for you still work while it's locked.",
    'no-vscode': "VS Code isn't installed on this Mac.",
    'not-visible': "CC Remote couldn't tell which VS Code window has this chat, so it didn't open anything. On the Mac, click this chat's tab once (so it's the visible tab in its window), then send again.",
    'wrong-tab': `VS Code showed a different chat ("${e.message}"), so nothing was typed. On the Mac, open this session's tab once, then try again.`,
    'not-front': `VS Code didn't come to the front (${e.message} was in front), so nothing was typed.`,
    'no-input': "CC Remote couldn't put the cursor in Claude's prompt box, so nothing was typed.",
    'box-not-empty': "Claude's prompt box on the Mac already has other text in it, so CC Remote didn't add yours.",
    'paste-missing': "The text didn't show up in Claude's prompt box, so Enter wasn't pressed.",
    accessibility: 'The Mac needs a one-time permission: System Settings → Privacy & Security → Accessibility → turn on "node" (and allow it to control "System Events" if asked). Then send again.',
  }[e.reason] ?? `Couldn't send to VS Code: ${e.message}`);

  // Has this exact text shown up in the chat? (Messages typed mid-turn can appear late.)
  const norm = t => String(t ?? '').replace(/\s+/g, ' ').trim();
  const want = norm(text).slice(0, 200);
  const inChat = () => {
    pollTranscript(s);
    return (tails.get(s.id)?.items ?? []).slice(-40).some(i => i.kind === 'user' && norm(i.text).includes(want));
  };
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const ok = () => { log(`phone message -> ${s.project} (VS Code)`); return report('sent'); };

  // Up to two tries. A retry only happens when the message is confirmed NOT to be in the chat,
  // so a slow confirmation never turns into a duplicate.
  for (let attempt = 1; attempt <= 2; attempt++) {
    pollTranscript(s);
    const submitted = new Promise(resolve => {
      const t = setTimeout(() => resolve(null), 12e3);
      vscodeSends.set(s.id, prompt => { clearTimeout(t); resolve(prompt); });
    });
    try {
      await vscodeSubmit({ sessionId: s.id, cwd: s.rootDir ?? s.cwd, text, title });
    } catch (e) {
      vscodeSends.delete(s.id);
      log(`vscode send failed (${e.reason ?? 'error'}, try ${attempt}): ${e.message}`);
      // VS Code was slow to come forward: nothing was typed, so trying again is safe.
      if (['not-front', 'no-input', 'paste-missing'].includes(e.reason) && attempt === 1) { await sleep(1500); continue; }
      return failed(why(e));
    }
    const prompt = await submitted;
    vscodeSends.delete(s.id);
    if (prompt != null) return ok();
    // Not confirmed yet: look for the text in the chat for a little longer before deciding.
    for (let i = 0; i < 20; i++) {
      if (inChat()) return ok();
      await sleep(500);
    }
    log(`vscode send unconfirmed for ${s.project} (try ${attempt})`);
    if (attempt === 1) report('sending', 'Not confirmed yet, sending again…');
  }
  return report('failed', "Typed twice but not confirmed. Check the chat on the Mac before sending again.");
}

// Sessions started from the phone run headless on the Mac with Claude Code's own CLI: the first turn as
// `claude -p "<message>"`, each later phone message as `claude -p --resume <id> "<message>"`. No window or
// typing is involved, so it works with the Mac locked, and approvals still come to the phone. The sessions
// are ordinary Claude Code sessions in that folder, so they can also be opened later in VS Code.
// (Starting a VS Code chat from outside isn't reliable: its prompt box doesn't take the cursor, and VS Code
// decides which window a link goes to.)
const PHONE_SESSIONS_FILE = path.join(STATE_DIR, 'phone-sessions.json');
const phoneSessions = new Map(Object.entries((() => { try { return JSON.parse(fs.readFileSync(PHONE_SESSIONS_FILE, 'utf8')); } catch { return {}; } })()));
const savePhoneSessions = () => fs.writeFileSync(PHONE_SESSIONS_FILE, JSON.stringify(Object.fromEntries(phoneSessions), null, 2));
const running = new Map();   // sessionId -> child process of the turn in progress

// Per-chat model / mode / effort chosen on the phone. Used whenever the phone runs that chat on the Mac
// (chats started from the phone, and turns it runs in the background). VS Code keeps its own for chats
// typed into there.
const CHAT_SETTINGS_FILE = path.join(STATE_DIR, 'chat-settings.json');
const chatSettings = new Map(Object.entries((() => { try { return JSON.parse(fs.readFileSync(CHAT_SETTINGS_FILE, 'utf8')); } catch { return {}; } })()));
const saveChatSettings = () => fs.writeFile(CHAT_SETTINGS_FILE, JSON.stringify(Object.fromEntries(chatSettings), null, 2), () => {});
const MODES = ['auto', 'plan', 'acceptEdits', 'manual'];
const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'];
// Model choices shown on the phone. On Bedrock the plain "sonnet" alias still means an older Sonnet,
// and Fable isn't offered there, so Bedrock gets full model IDs.
function modelChoices() {
  const bedrock = !!(claudeEnvFromVSCode().CLAUDE_CODE_USE_BEDROCK || process.env.CLAUDE_CODE_USE_BEDROCK);
  return bedrock
    ? [{ id: 'opus', label: 'Opus' }, { id: 'us.anthropic.claude-sonnet-5-5', label: 'Sonnet' }, { id: 'haiku', label: 'Haiku' }]
    : [{ id: 'fable', label: 'Fable' }, { id: 'opus', label: 'Opus' }, { id: 'sonnet', label: 'Sonnet' }, { id: 'haiku', label: 'Haiku' }];
}
function cleanSettings(m = {}) {
  const out = {};
  if (typeof m.model === 'string' && /^[\w.:\-]{2,80}$/.test(m.model)) out.model = m.model;
  if (MODES.includes(m.mode)) out.mode = m.mode;
  if (EFFORTS.includes(m.effort)) out.effort = m.effort;
  return out;
}
const stopRequested = new Set();   // sessions told to stop at their next step

// fork: continue `resumeId` as a new copy (the original chat is left as it is).
// Background runs (Mac locked, or sessions started from the phone) use the same permission mode as the
// chat they continue, so they don't stop to ask about routine edits and commands. A chat that asks for
// everything (default/manual), plan mode, or an unknown mode runs in "auto": Claude Code then only asks
// when an action is risky. Questions for you still come to the phone in every mode.
const HANDS_FREE_MODES = new Set(['auto', 'acceptEdits', 'bypassPermissions', 'dontAsk']);
const handsFreeMode = mode => (HANDS_FREE_MODES.has(mode) ? mode : 'auto');

// After a bridge restart, background turns started earlier may still be running. Find them (by their
// `claude -p … --resume <id>` command line) and keep those sessions marked busy until they exit, so a new
// phone message is queued for them instead of starting a second Claude on the same chat.
function adoptRunningTurns() {
  execFile('/bin/ps', ['-axo', 'pid=,command='], { maxBuffer: 4 << 20 }, (err, out) => {
    if (err) return;
    for (const line of out.split('\n')) {
      const m = /^\s*(\d+)\s+(.*\bclaude\b.*\s-p\s.*)$/.exec(line);
      const id = m && /--resume\s+([0-9a-f-]{36})/.exec(m[2])?.[1];
      if (!id || /--fork-session/.test(m[2]) || running.has(id)) continue;
      const pid = Number(m[1]);
      running.set(id, { pid });
      log(`background turn still running for ${id.slice(0, 8)} (pid ${pid})`);
      const t = setInterval(() => {
        if (pidAlive(pid)) return;
        clearInterval(t);
        running.delete(id);
        const s = sessions.get(id);
        if (stopRequested.delete(id)) { if (s) { s.status = 'idle'; s.activity = null; broadcastState(); } return; }
        if (s) { s.status = 'idle'; s.activity = null; broadcastState(); if (!drainQueued(s)) broadcastState(); }
      }, 3000);
    }
  });
}
setTimeout(adoptRunningTurns, 1500);

function runPhoneTurn(ws, { cwd, text, resumeId = null, title = null, fork = false, permissionMode = null, settings = null }) {
  const bin = findClaudeBinary();
  if (!bin) return toast(ws, 'Could not find the claude program on the Mac.', 'error');
  const origin = crypto.randomBytes(8).toString('hex');
  const chosen = settings ?? (resumeId ? chatSettings.get(resumeId) : null) ?? {};
  const launch = { ws, headless: true, cwd, title, sessionId: fork ? null : resumeId, settings: chosen };
  launches.set(origin, launch);
  const mode = chosen.mode ?? handsFreeMode(permissionMode);
  const args = ['-p', '--permission-mode', mode,
    ...(chosen.model ? ['--model', chosen.model] : []), ...(chosen.effort ? ['--effort', chosen.effort] : []),
    ...(resumeId ? ['--resume', resumeId] : []), ...(fork ? ['--fork-session'] : []), text];
  // Own process group, so restarting the bridge (launchd) doesn't kill a turn that's in progress.
  const child = spawn(bin, args, { cwd, stdio: 'ignore', detached: true, env: { ...process.env, ...claudeEnvFromVSCode(), CCR_ORIGIN: origin } });
  launch.child = child;
  if (resumeId && !fork) running.set(resumeId, child);
  log(`phone ${resumeId ? 'continued' : 'started'} a session in ${cwd} (pid ${child.pid}, ${mode} mode${chosen.model ? `, ${chosen.model}` : ''}${chosen.effort ? `, ${chosen.effort} effort` : ''})`);
  child.on('error', e => { launches.delete(origin); toast(ws, `Couldn't start Claude: ${e.message}`, 'error'); });
  child.on('exit', code => {
    launches.delete(origin);
    const id = launch.sessionId;
    if (id) running.delete(id);
    if (!id) return toast(ws, `Claude stopped before the session started (exit ${code}).`, 'error');
    const s = sessions.get(id);
    if (s) { s.status = 'idle'; s.activity = null; broadcastState(); }
    if (stopRequested.delete(id)) return;
    if (s && drainQueued(s, ws)) return;
    notifyPhone({ kind: 'done', sessionId: id, project: path.basename(cwd), summary: (s?.lastMessage ?? 'Claude finished.').slice(0, 300) });
  });
  return child;
}

// A phone-run session whose turn has ended but still has queued messages: run them as the next turn.
function drainQueued(s, ws = null) {
  if (!s.phone || running.has(s.id) || !queued.get(s.id)?.length) return false;
  const text = takeQueued(s);
  const socket = ws?.readyState === 1 ? ws : [...clients.keys()].find(w => w.readyState === 1) ?? { readyState: 3, send() {} };
  runPhoneTurn(socket, { cwd: s.rootDir ?? s.cwd, text, resumeId: s.id, permissionMode: s.permissionMode });
  s.status = 'working'; s.activity = 'Thinking…'; s.lastPrompt = text.slice(0, 500);
  broadcastState();
  return true;
}

function newVSCodeChat(ws, cwd, text, settings = {}) {
  runPhoneTurn(ws, { cwd, text, title: text.slice(0, 60), settings });
  toast(ws, `Starting a new session in ${path.basename(cwd)}…`);
}

const UPLOADS_DIR = path.join(STATE_DIR, 'uploads');

// Saves base64 JPEG/PNG images from the phone (at most 4, 8 MB each) and returns their paths.
function saveUploads(images) {
  if (!Array.isArray(images) || !images.length) return [];
  fs.mkdirSync(UPLOADS_DIR, { recursive: true, mode: 0o700 });
  const out = [];
  for (const img of images.slice(0, 4)) {
    let buf;
    try { buf = Buffer.from(String(img), 'base64'); } catch { continue; }
    if (buf.length < 100 || buf.length > 8 << 20) continue;
    const isJpeg = buf[0] === 0xff && buf[1] === 0xd8;
    const isPng = buf.slice(0, 4).toString('hex') === '89504e47';
    if (!isJpeg && !isPng) continue;
    const name = `${new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-')}-${crypto.randomBytes(3).toString('hex')}.${isPng ? 'png' : 'jpg'}`;
    const file = path.join(UPLOADS_DIR, name);
    fs.writeFileSync(file, buf, { mode: 0o600 });
    out.push(file);
  }
  if (out.length) log(`saved ${out.length} image(s) from the phone`);
  return out;
}

function recentDirs() {
  const seen = new Map();
  for (const s of sessions.values()) seen.set(s.rootDir ?? s.cwd, s.updatedAt);
  const root = path.join(process.env.HOME, '.claude/projects');
  try {
    for (const d of fs.readdirSync(root)) {
      const full = path.join(root, d);
      const files = fs.readdirSync(full).filter(f => f.endsWith('.jsonl'));
      if (!files.length) continue;
      const newest = files.map(f => path.join(full, f)).sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs)[0];
      const cwd = readCwd(newest);
      if (cwd && fs.existsSync(cwd) && !seen.has(cwd)) seen.set(cwd, fs.statSync(newest).mtimeMs);
    }
  } catch {}
  return [...seen.entries()].filter(([d]) => d).sort((a, b) => b[1] - a[1]).slice(0, 15).map(([d]) => d);
}

function readCwd(file) {
  try {
    const fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(64 * 1024);
    const n = fs.readSync(fd, buf, 0, buf.length, 0);
    fs.closeSync(fd);
    const m = buf.toString('utf8', 0, n).match(/"cwd":"((?:[^"\\]|\\.)*)"/);
    return m ? JSON.parse(`"${m[1]}"`) : null;
  } catch { return null; }
}

// ---------- servers ----------

function readBody(req, limit = 2 << 20) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', c => { size += c.length; if (size > limit) { reject(new Error('too large')); req.destroy(); } else chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

const json = (res, code, obj) => { res.writeHead(code, { 'Content-Type': 'application/json' }); res.end(obj == null ? '' : JSON.stringify(obj)); };

// Loopback: hook script and ccr CLI. Both send the shared secret from ~/.ccremote/hook.secret.
const local = http.createServer(async (req, res) => {
  if (req.headers['x-secret'] !== SECRET) return json(res, 403, { error: 'bad secret' });
  try {
    if (req.method === 'POST' && req.url === '/hook') {
      const ev = JSON.parse(await readBody(req));
      let aborted = false;
      const onClose = [];
      res.on('close', () => {
        if (res.writableFinished) return;
        aborted = true;
        onClose.forEach(fn => fn());
      });
      const out = await handleHook(ev, req.headers, { onClose: fn => onClose.push(fn) });
      if (aborted) return;
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(out ? JSON.stringify(out) : '');
    }
    if (req.method === 'POST' && req.url === '/ctl/pair') {
      const p = startPairing();
      return json(res, 200, { code: p.code, expiresAt: p.expiresAt, fingerprint: FINGERPRINT, host: HOST, port: config.port, ips: lanAddresses() });
    }
    if (req.method === 'POST' && req.url === '/ctl/password') {
      const { password = null, reset = false } = JSON.parse(await readBody(req));
      if (!reset) {
        try { security.setPassword(password); } catch (e) { return json(res, 400, { error: e.message }); }
        if (password) for (const d of devices) { d.verifiedAt = Date.now(); d.pwCheckDue = security.nextCheck(); }
        saveDevices();
      }
      security.clearAlarm();
      broadcastState();
      return json(res, 200, security.summary());
    }
    if (req.method === 'GET' && req.url === '/ctl/status') {
      return json(res, 200, { ...snapshot(), events: security.recentEvents(8), publicAddresses: publicAddrs.map(a => a.address), idleSec: Math.round(idleSec), devices: devices.map(({ tokenHash, ...d }) => d), fingerprint: FINGERPRINT, port: config.port, ips: lanAddresses(), clients: clients.size });
    }
    if (req.method === 'POST' && req.url === '/ctl/away') {
      const { mode } = JSON.parse(await readBody(req));
      if (!['auto', 'on', 'off'].includes(mode)) return json(res, 400, { error: 'mode must be auto|on|off' });
      config = { ...loadConfig(), awayMode: mode };
      saveConfig(config);
      await tickIdle();
      broadcastState();
      return json(res, 200, { awayMode: mode, away });
    }
    if (req.method === 'GET' && req.url === '/ctl/vscode-windows') {
      return json(res, 200, { titles: await vscodeWindowTitles().catch(e => [`error: ${e.stderr || e.message}`]) });
    }
    if (req.method === 'GET' && req.url.startsWith('/ctl/permissions')) {
      const prompt = req.url.includes('prompt=1');
      return json(res, 200, { ...(await checkPermissions({ promptTimeoutMs: prompt ? 90000 : 8000 })), node: process.execPath });
    }
    if (req.method === 'POST' && req.url === '/ctl/test-notify') {
      const r = await ntfyPush({
        title: 'CC Remote test — notifications work',
        message: `Sent from ${HOST} at ${new Date().toLocaleTimeString()}. Tap to open CC Remote.`,
        click: `ccremote://open?mac=${FINGERPRINT.slice(0, 16)}`,
      }).catch(e => ({ error: e.message }));
      return json(res, 200, { ...r, topic: config.ntfyTopic });
    }
    if (req.method === 'POST' && req.url === '/ctl/reload') {
      config = loadConfig();
      devices = (() => { try { return JSON.parse(fs.readFileSync(DEVICES_FILE, 'utf8')); } catch { return []; } })();
      for (const [ws, c] of clients) if (!devices.some(d => d.id === c.device.id)) ws.close(4001, 'unpaired');
      return json(res, 200, { ok: true });
    }
    json(res, 404, { error: 'not found' });
  } catch (e) {
    log('local error:', e.message);
    if (!res.headersSent) json(res, 500, { error: e.message });
  }
});
local.requestTimeout = 0;
local.headersTimeout = 10e3;
local.listen(LOCAL_PORT, '127.0.0.1', () => log(`hook endpoint on 127.0.0.1:${LOCAL_PORT}`));

const tlsServer = https.createServer({
  key: fs.readFileSync(path.join(TLS_DIR, 'key.pem')),
  cert: fs.readFileSync(path.join(TLS_DIR, 'cert.pem')),
}, async (req, res) => {
  log(`phone request ${req.method} ${req.url} from ${req.socket.remoteAddress}`);
  try {
    if (req.method === 'POST' && req.url === '/pair') {
      const body = JSON.parse(await readBody(req, 4096));
      const { status = 200, ...r } = tryPair(body, req.socket.remoteAddress);
      if (r.error) log(`pairing rejected (${req.socket.remoteAddress}): ${r.error}`);
      return json(res, r.error ? status : 200, r);
    }
    if (req.method === 'GET' && req.url === '/info') {
      // Outside the home network, don't say which Mac this is.
      if (!isLocal(req.socket.remoteAddress)) return json(res, 200, { app: 'ccremote', needPassword: true });
      return json(res, 200, { app: 'ccremote', mac: HOST, pairing: !!pairing && Date.now() < pairing.expiresAt, needPassword: security.suspicious() && security.hasPassword() });
    }
    json(res, 404, { error: 'not found' });
  } catch (e) {
    json(res, 400, { error: e.message });
  }
});

tlsServer.on('tlsClientError', (err, socket) => log(`TLS error from ${socket.remoteAddress ?? socket._ccrIp}: ${err.code ?? ''} ${err.message}`));
// Connections from outside the home network: log how far each got (bytes each way, how long), to tell a
// blocked path from a broken handshake.
tlsServer.on('connection', raw => {
  const ip = raw.remoteAddress;
  raw._ccrIp = ip;
  if (isLocal(ip)) return;
  const t0 = Date.now();
  raw.on('close', hadError => log(`outside connection ${ip}: ${raw.bytesRead} B in, ${raw.bytesWritten} B out, ${Date.now() - t0} ms${hadError ? ', error' : ''}`));
});

// Room for a message with a few photos attached (the phone shrinks them first).
const wss = new WebSocketServer({ noServer: true, maxPayload: 24 << 20 });
tlsServer.on('upgrade', (req, socket, head) => {
  const token = (req.headers.authorization ?? '').replace(/^Bearer\s+/i, '');
  const device = deviceForToken(token);
  if (!device || !req.url.startsWith('/ws')) {
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    return socket.destroy();
  }
  const ip = req.socket.remoteAddress;
  if (!isLocal(ip) && config.allowInternet === false) {
    socket.write('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    return socket.destroy();
  }
  wss.handleUpgrade(req, socket, head, ws => {
    ws.isAlive = true;
    ws.on('pong', () => { ws.isAlive = true; });
    const reason = gateReason(device, ip);
    if (reason) return gate(ws, device, ip, reason);
    admit(ws, device, ip);
  });
});

function admit(ws, device, ip) {
  const c = { device, ip, subscribed: null, foreground: true };
  clients.set(ws, c);
  device.lastSeen = new Date().toISOString();
  saveDevices();
  log(`phone connected: ${device.name} (${ip})`);
  ws.send(JSON.stringify(snapshot()));
  ws.on('message', data => {
    let m;
    try { m = JSON.parse(data.toString()); } catch { return; }
    onPhoneMessage(ws, c, m).catch(e => log('phone msg error:', e.message));
  });
  ws.on('close', () => { clients.delete(ws); log(`phone disconnected: ${device.name}`); });
}

// Why this phone must enter the two-step password before it gets anything (null: it doesn't).
function gateReason(device, ip) {
  if (!security.hasPassword()) return null;
  if ((device.verifiedAt ?? 0) < security.suspiciousSince()) return 'Someone tried to connect to this Mac recently. To be safe, enter your two-step password.';
  if (!isLocal(ip) && !device.outsideOk) return 'First connection from outside your Wi-Fi. Enter your two-step password.';
  if (Date.now() > (device.pwCheckDue ?? 0)) return 'Routine check, so you don\'t forget it: enter your two-step password.';
  return null;
}

function markVerified(device, ip) {
  device.verifiedAt = Date.now();
  device.pwCheckDue = security.nextCheck();
  if (!isLocal(ip)) device.outsideOk = true;
  saveDevices();
}

// Connected but locked: only the password gets through. Nothing about sessions is sent until it's right.
const gated = new Set();
function gate(ws, device, ip, reason) {
  gated.add(ws);
  log(`phone ${device.name} (${ip}) asked for the two-step password: ${reason}`);
  const ask = (extra = {}) => ws.send(JSON.stringify({ t: 'passwordRequired', reason, lockedFor: security.passwordLockedFor(), ...extra }));
  ask();
  const giveUp = setTimeout(() => ws.close(4003, 'password not entered'), 15 * 60e3);
  const onMessage = data => {
    let m;
    try { m = JSON.parse(data.toString()); } catch { return; }
    if (m.t !== 'password') return;
    const r = security.checkPassword(m.password, ip);
    if (!r.ok) {
      if (r.alert) alertOwner(`wrong two-step passwords on "${device.name}"`, ip);
      return ask({ error: r.error });
    }
    clearTimeout(giveUp);
    gated.delete(ws);
    ws.off('message', onMessage);
    markVerified(device, ip);
    log(`phone ${device.name} entered the two-step password`);
    ws.send(JSON.stringify({ t: 'passwordOk' }));
    admit(ws, device, ip);
  };
  ws.on('message', onMessage);
  ws.on('close', () => { clearTimeout(giveUp); gated.delete(ws); });
}

setInterval(() => {
  for (const ws of [...clients.keys(), ...gated]) {
    if (!ws.isAlive) { ws.terminate(); continue; }
    ws.isAlive = false;
    ws.ping();
  }
}, 20e3);

// The Mac's Wi-Fi/Ethernet IPv4 addresses for the phone. VPN (100.64.0.0/10) and 169.254.x.x link-local
// addresses are left out: CC Remote works on the local network only.
function lanAddresses() {
  const out = [];
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    for (const a of addrs ?? []) {
      if (a.family !== 'IPv4' || a.internal || a.address.startsWith('169.254.')) continue;
      const [x, y] = a.address.split('.').map(Number);
      if (x === 100 && y >= 64 && y <= 127) continue;
      out.push({ iface: name, address: a.address, kind: 'lan' });
    }
  }
  return out;
}

// Keep the Mac awake on power so the phone can reach it; on battery, macOS sleeps as usual.
if (config.keepAwakeOnPower) {
  const awake = spawn('/usr/bin/caffeinate', ['-s', '-w', String(process.pid)], { stdio: 'ignore' });
  process.on('exit', () => awake.kill());
}

// '::' takes IPv4 and IPv6, so the phone can also come in over the public IPv6 address from mobile data.
tlsServer.listen(config.port, '::', () => {
  log(`phone endpoint on https://[::]:${config.port} (cert ${FINGERPRINT.slice(0, 16)}…)`);
  // Advertise on Bonjour so the app finds the Mac without typing an IP.
  const dnssd = spawn('/usr/bin/dns-sd', ['-R', `CC Remote on ${HOST}`, '_ccremote._tcp', 'local', String(config.port), `fp=${FINGERPRINT.slice(0, 16)}`], { stdio: 'ignore' });
  process.on('exit', () => dnssd.kill());
});

for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { releaseAll('bridge shutting down'); setTimeout(() => process.exit(0), 100); });
log(`bridge started, state in ${STATE_DIR}, away mode ${config.awayMode}`);
tickIdle();
scanRegistry();
