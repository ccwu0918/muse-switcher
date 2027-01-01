import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';

const unknown = Buffer.from('__TAURI_BUNDLE_TYPE_VAR_UNK');
const nsis = Buffer.from('__TAURI_BUNDLE_TYPE_VAR_NSS');
function requireThat(ok, message) { if (!ok) throw new Error(message); }
function ordinary(file) {
  requireThat(fs.lstatSync(file).isFile(), 'Expected ordinary file');
  return fs.readFileSync(file);
}
export function expectedNsisBinary(original) {
  requireThat(original.length >= 70 && original.toString('ascii', 0, 2) === 'MZ', 'Invalid PE binary');
  const pe = original.readUInt32LE(60);
  requireThat(pe >= 64 && pe <= original.length - 6 && original.subarray(pe, pe + 4).equals(Buffer.from([80,69,0,0])) && original.readUInt16LE(pe + 4) === 0x8664, 'Expected x64 PE binary');
  // Tauri patches the first UNK token for NSIS and restores the original after bundling.
  const offset = original.indexOf(unknown);
  requireThat(offset >= 0, 'Missing Tauri bundle type token');
  const expected = Buffer.from(original);
  nsis.copy(expected, offset);
  return expected;
}
export function verifyNsisPayload(reference, root) {
  const expected = expectedNsisBinary(ordinary(reference));
  const digest = createHash('sha256').update(expected).digest('hex');
  requireThat(fs.lstatSync(root).isDirectory(), 'Expected ordinary extraction directory');
  const matches = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, {withFileTypes:true})) {
      const file = path.join(dir, entry.name);
      if (entry.isSymbolicLink()) continue;
      if (entry.isDirectory()) walk(file);
      else if (entry.isFile() && /\.exe$/i.test(entry.name) && ordinary(file).equals(expected)) matches.push(file);
    }
  }
  walk(root);
  requireThat(matches.length === 1 && path.basename(matches[0]).toLowerCase() === path.basename(reference).toLowerCase(), 'Expected exactly one byte-identical NSIS-patched main binary; found ' + matches.length);
  return digest;
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    requireThat(process.argv.length === 4, 'Usage: node muse2api-test-package-nsis.mjs REFERENCE UNPACKED_ROOT');
    console.log('PASS NSIS main binary SHA-256:', verifyNsisPayload(process.argv[2], process.argv[3]));
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
