// Files (PDF, text, Word…) sent from the phone: saved on the Mac so Claude can open them by path.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

export const MAX_FILES = 3;
export const MAX_FILE_BYTES = 10 << 20;
export const MAX_TOTAL_BYTES = 12 << 20;

const TEXT = new Set(['txt', 'md', 'markdown', 'csv', 'tsv', 'json', 'jsonl', 'log', 'xml', 'yaml', 'yml', 'toml', 'ini', 'html', 'htm',
  'py', 'js', 'ts', 'tsx', 'jsx', 'swift', 'java', 'kt', 'c', 'h', 'cpp', 'cs', 'go', 'rs', 'rb', 'php', 'sh', 'sql', 'css', 'tex']);
const CONVERT = new Set(['doc', 'docx', 'rtf', 'odt']);   // turned into plain text with macOS's textutil
const ALL = new Set(['pdf', ...TEXT, ...CONVERT]);

const safeName = name => path.basename(String(name ?? 'file')).normalize('NFC')
  .replace(/[^\p{L}\p{N}._-]+/gu, '_').replace(/^[._]+/, '').slice(-80) || 'file';

// files: [{ name, data }] (data base64). Returns { saved: [{ path, name, note }], skipped: ['why', …] }.
export async function saveFiles(files, uploadsDir, log = () => {}) {
  const saved = [], skipped = [];
  if (!Array.isArray(files) || !files.length) return { saved, skipped };
  fs.mkdirSync(uploadsDir, { recursive: true, mode: 0o700 });
  let total = 0;
  for (const f of files.slice(0, MAX_FILES)) {
    const name = safeName(f?.name);
    const ext = path.extname(name).slice(1).toLowerCase();
    if (!ALL.has(ext)) { skipped.push(`${name}: this kind of file isn't supported (PDF, Word, text and code files are)`); continue; }
    let buf;
    try { buf = Buffer.from(String(f.data ?? ''), 'base64'); } catch { continue; }
    if (buf.length < 1) { skipped.push(`${name}: it's empty`); continue; }
    if (buf.length > MAX_FILE_BYTES || total + buf.length > MAX_TOTAL_BYTES) { skipped.push(`${name}: too large to send`); continue; }
    if (ext === 'pdf' && buf.subarray(0, 5).toString('latin1') !== '%PDF-') { skipped.push(`${name}: not a valid PDF`); continue; }
    if (ext === 'docx' || ext === 'odt') {
      if (buf.subarray(0, 2).toString('latin1') !== 'PK') { skipped.push(`${name}: not a valid ${ext.toUpperCase()} file`); continue; }
    }
    if (TEXT.has(ext) && buf.subarray(0, 8192).includes(0)) { skipped.push(`${name}: looks like a binary file, not text`); continue; }
    total += buf.length;
    const stem = `${new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-')}-${crypto.randomBytes(3).toString('hex')}-${name}`;
    const file = path.join(uploadsDir, stem);
    fs.writeFileSync(file, buf, { mode: 0o600 });
    if (CONVERT.has(ext)) {
      // Claude reads plain text; give it that, and say what it came from.
      const out = file.replace(/\.[^.]+$/, '') + '.txt';
      try {
        await promisify(execFile)('/usr/bin/textutil', ['-convert', 'txt', '-output', out, file], { timeout: 30000 });
        fs.chmodSync(out, 0o600);
        saved.push({ path: out, name, note: `text of ${name}` });
        continue;
      } catch (e) {
        skipped.push(`${name}: couldn't read it (${String(e.message).split('\n')[0].slice(0, 60)})`);
        try { fs.unlinkSync(file); } catch {}
        continue;
      }
    }
    saved.push({ path: file, name, note: name });
  }
  if (files.length > MAX_FILES) skipped.push(`only the first ${MAX_FILES} files were sent`);
  if (saved.length) log(`saved ${saved.length} file(s) from the phone`);
  return { saved, skipped };
}
