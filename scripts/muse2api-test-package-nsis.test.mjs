import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { expectedNsisBinary, verifyNsisPayload } from './muse2api-test-package-nsis.mjs';
const token = '__TAURI_BUNDLE_TYPE_VAR_UNK';
function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'nsis-payload-'));
  t.after(() => fs.rmSync(dir, {recursive:true, force:true}));
  const original = Buffer.alloc(512);
  original.write('MZ'); original.writeUInt32LE(128,60); original.write('PE\0\0',128); original.writeUInt16LE(0x8664,132);
  original.write(token,200); original.write(token,300);
  const expected = Buffer.from(original); expected.write('__TAURI_BUNDLE_TYPE_VAR_NSS',200);
  const reference = path.join(dir,'muse-switcher.exe'), root = path.join(dir,'unpacked');
  fs.mkdirSync(root); fs.writeFileSync(reference,original);
  return {original,expected,reference,root,main:path.join(root,'muse-switcher.exe')};
}
test('matches upstream first-token patch without modifying source',t=>{
  const f=fixture(t); assert.deepEqual(expectedNsisBinary(f.original),f.expected);
  fs.writeFileSync(f.main,f.expected); assert.match(verifyNsisPayload(f.reference,f.root),/^[a-f0-9]{64}$/);
  assert.deepEqual(fs.readFileSync(f.reference),f.original);
});
test('rejects unpatched binary',t=>{
  const f=fixture(t);fs.writeFileSync(f.main,f.original);assert.throws(()=>verifyNsisPayload(f.reference,f.root),/found 0/);
});
test('rejects additional byte changes and second token patch',t=>{
  const f=fixture(t);const modified=Buffer.from(f.expected);modified[400]=1;fs.writeFileSync(f.main,modified);
  assert.throws(()=>verifyNsisPayload(f.reference,f.root),/found 0/);
  modified[400]=0;modified.write('__TAURI_BUNDLE_TYPE_VAR_NSS',300);fs.writeFileSync(f.main,modified);
  assert.throws(()=>verifyNsisPayload(f.reference,f.root),/found 0/);
});
test('rejects duplicate matching executable or wrong main name',t=>{
  const f=fixture(t);const other=path.join(f.root,'other.exe');fs.writeFileSync(other,f.expected);
  assert.throws(()=>verifyNsisPayload(f.reference,f.root),/found 1/);
  fs.writeFileSync(f.main,f.expected);assert.throws(()=>verifyNsisPayload(f.reference,f.root),/found 2/);
});
test('rejects missing marker and non-x64 PE reference',t=>{
  const f=fixture(t);const bad=Buffer.from(f.original);bad.fill(0,200,200+token.length);bad.fill(0,300,300+token.length);
  assert.throws(()=>expectedNsisBinary(bad),/Missing Tauri/);bad.writeUInt16LE(0x14c,132);assert.throws(()=>expectedNsisBinary(bad),/x64 PE/);
});
