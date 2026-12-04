// Two-step password and break-in protection for the phone endpoint.
//
// - Pairing codes: 3 wrong tries from one address block it for 15 minutes; 5 wrong tries burn the code.
// - Anything that looks like someone trying to get in (wrong codes, pairing from outside the home
//   network, wrong passwords) makes the Mac "suspicious" for 24 hours. While it is, new pairings and every
//   phone that hasn't confirmed since then need the two-step password.
// - Phones are also asked for it the first time they connect from outside the home network, and every
//   few days at a random time (like WhatsApp's two-step PIN), so it isn't forgotten.
// - Wrong passwords lock password entry for a growing time (1 min, 2, 4, … up to 24 h).
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { STATE_DIR } from './paths.js';

const FILE = path.join(STATE_DIR, 'security.json');
const DAY = 24 * 3600e3;
export const SUSPICIOUS_FOR = DAY;
export const MIN_PASSWORD = 6;

let sec = (() => { try { return JSON.parse(fs.readFileSync(FILE, 'utf8')); } catch { return {}; } })();
sec.events ??= [];
const save = () => fs.writeFileSync(FILE, JSON.stringify(sec, null, 2), { mode: 0o600 });

// ---------- local vs. internet addresses ----------

function expand6(a) {
  const [head, tail = ''] = a.split('::');
  const h = head ? head.split(':') : [];
  const t = tail ? tail.split(':') : [];
  const fill = a.includes('::') ? Array(8 - h.length - t.length).fill('0') : [];
  return [...h, ...fill, ...t].map(x => x.padStart(4, '0').toLowerCase());
}
export const prefix64 = a => expand6(a.split('%')[0]).slice(0, 4).join(':');

// Home network: private IPv4 ranges, IPv6 link-local / unique-local, or the same IPv6 /64 as the Mac.
export function isLocalAddress(addr = '', macPrefixes = []) {
  const a = addr.replace(/^::ffff:/i, '');
  if (/^\d+\.\d+\.\d+\.\d+$/.test(a)) {
    const [x, y] = a.split('.').map(Number);
    return x === 10 || x === 127 || (x === 192 && y === 168) || (x === 172 && y >= 16 && y <= 31) || (x === 169 && y === 254);
  }
  const l = a.toLowerCase();
  if (l === '::1' || /^fe[89ab]/.test(l) || /^f[cd]/.test(l)) return true;
  try { return macPrefixes.includes(prefix64(l)); } catch { return false; }
}

// ---------- events and suspicion ----------

export function note(kind, ip, detail = '') {
  sec.events.unshift({ at: Date.now(), kind, ip: ip?.replace(/^::ffff:/i, ''), detail });
  sec.events.length = Math.min(sec.events.length, 50);
  save();
}
export const recentEvents = (n = 10) => sec.events.slice(0, n);

export function markSuspicious(why, ip) {
  const was = suspicious();
  if (!was) sec.suspiciousSince = Date.now();
  sec.suspiciousUntil = Date.now() + SUSPICIOUS_FOR;
  note('suspicious', ip, why);
  return !was;   // true the first time, so the owner is alerted once
}
export const suspicious = () => (sec.suspiciousUntil ?? 0) > Date.now();
export const suspiciousSince = () => (suspicious() ? sec.suspiciousSince ?? 0 : -Infinity);

// Pairing-code failures per address (in memory; a restart forgets them, but codes only live 5 minutes).
const pairFails = new Map();
const BLOCK_AFTER = 3;
const BLOCK_WINDOW = 15 * 60e3;
let totalPairFails = [];

export function pairBlocked(ip) {
  const list = (pairFails.get(ip) ?? []).filter(t => Date.now() - t < BLOCK_WINDOW);
  pairFails.set(ip, list);
  return list.length >= BLOCK_AFTER;
}
export function pairFailed(ip, outside) {
  pairFails.set(ip, [...(pairFails.get(ip) ?? []), Date.now()]);
  totalPairFails = [...totalPairFails.filter(t => Date.now() - t < 3600e3), Date.now()];
  note('wrong pairing code', ip);
  if (outside) return markSuspicious('wrong pairing code from outside the home network', ip);
  if (pairBlocked(ip)) return markSuspicious('repeated wrong pairing codes', ip);
  if (totalPairFails.length >= 5) return markSuspicious('many wrong pairing codes', ip);
  return false;
}

// ---------- the password ----------

export const hasPassword = () => !!sec.password;

export function passwordLockedFor() {
  return Math.max(0, (sec.pwLockedUntil ?? 0) - Date.now());
}

const derive = (pw, salt) => crypto.scryptSync(String(pw).normalize('NFC'), Buffer.from(salt, 'base64'), 32, { N: 1 << 15, r: 8, p: 1, maxmem: 64 << 20 });

// { ok } or { error, lockedFor, alert } (alert: first sign of trouble, tell the owner)
export function checkPassword(pw, ip) {
  if (!sec.password) return { ok: true };
  const wait = passwordLockedFor();
  if (wait) return { error: `Too many wrong passwords. Try again in ${humanWait(wait)}.`, lockedFor: wait };
  const ok = typeof pw === 'string' && pw.length > 0 && pw.length < 200
    && crypto.timingSafeEqual(derive(pw, sec.password.salt), Buffer.from(sec.password.hash, 'base64'));
  if (ok) {
    if (sec.pwFails) { sec.pwFails = 0; save(); }
    return { ok: true };
  }
  sec.pwFails = (sec.pwFails ?? 0) + 1;
  note('wrong password', ip);
  let alert = false;
  if (sec.pwFails >= 3) {
    sec.pwLockedUntil = Date.now() + Math.min(60e3 * 2 ** (sec.pwFails - 3), DAY);
    alert = markSuspicious('repeated wrong two-step passwords', ip);
  }
  save();
  const lockedFor = passwordLockedFor();
  return {
    error: lockedFor ? `Wrong password. Locked for ${humanWait(lockedFor)}.` : 'Wrong password.',
    lockedFor, alert,
  };
}

export function setPassword(pw) {
  if (pw == null) { delete sec.password; }
  else {
    if (typeof pw !== 'string' || [...pw].length < MIN_PASSWORD) throw new Error(`Use at least ${MIN_PASSWORD} characters.`);
    if (pw.length > 128) throw new Error('That password is too long.');
    const salt = crypto.randomBytes(16).toString('base64');
    sec.password = { salt, hash: derive(pw, salt).toString('base64'), setAt: new Date().toISOString() };
  }
  sec.pwFails = 0;
  delete sec.pwLockedUntil;
  note(pw == null ? 'password removed' : 'password set');
  save();
}

// Mac owner reset (ccr password): also ends the suspicious period and any lockout.
export function clearAlarm() {
  delete sec.suspiciousUntil;
  delete sec.suspiciousSince;
  sec.pwFails = 0;
  delete sec.pwLockedUntil;
  pairFails.clear();
  totalPairFails = [];
  save();
}

// Next routine check: 3 to 10 days from now, at a random time.
export const nextCheck = () => Date.now() + 3 * DAY + crypto.randomInt(0, 7 * DAY);

export function humanWait(ms) {
  const m = Math.ceil(ms / 60e3);
  if (m < 60) return `${m} minute${m === 1 ? '' : 's'}`;
  const h = Math.round(m / 60);
  return `${h} hour${h === 1 ? '' : 's'}`;
}

export function summary() {
  return {
    passwordSet: hasPassword(),
    suspicious: suspicious(),
    suspiciousUntil: suspicious() ? sec.suspiciousUntil : null,
    passwordLockedFor: passwordLockedFor(),
  };
}
