#!/usr/bin/env node
/** Artifact-only packaging verification and provenance; never starts the app or accesses a Provider. */
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const milestone = 'v0.5.0-beta.1';
const definitions = {
  'linux-x64': ['.deb', '.AppImage'],
  'windows-x64': ['.exe'],
  'macos-arm64': ['.dmg', '.zip'],
  'macos-x64': ['.dmg', '.zip'],
};
const markers = ['Confirm next generation', 'API media gallery', 'Prepare local batch (no requests)'];
function check(condition, message) { if (!condition) throw new Error(message); }
function ordinary(file) {
  const stat = fs.lstatSync(file);
  check(stat.isFile() && !stat.isSymbolicLink(), 'Expected ordinary file: ' + file);
  return stat;
}
function ordinaryDir(dir) {
  const stat = fs.lstatSync(dir);
  check(stat.isDirectory() && !stat.isSymbolicLink(), 'Expected ordinary directory: ' + dir);
}
export function filesUnder(root) {
  ordinaryDir(root);
  const result = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isSymbolicLink()) continue; // never follow extracted package symlinks
      if (entry.isDirectory()) walk(file);
      else if (entry.isFile()) result.push(file);
    }
  }
  walk(root);
  return result.sort();
}
export async function sha256(file) {
  ordinary(file);
  const hash = createHash('sha256');
  for await (const chunk of fs.createReadStream(file)) hash.update(chunk);
  return hash.digest('hex');
}
export function checkUi(renderer, mobile) {
  const js = filesUnder(renderer).filter(file => file.endsWith('.js'));
  const remaining = new Set(markers);
  for (const file of js) {
    const code = fs.readFileSync(file, 'utf8');
    for (const marker of remaining) if (code.includes(marker)) remaining.delete(marker);
  }
  check(!remaining.size, 'Missing API Pipeline/Gallery bundle markers: ' + [...remaining].join(', '));
  ordinary(path.join(renderer, 'index.html'));
  ordinary(path.join(mobile, 'index.html'));
  const assets = filesUnder(mobile);
  check(assets.some(f => f.endsWith('.js')) && assets.some(f => f.endsWith('.css')), 'Mobile JS/CSS assets missing');
}
export async function checkTree(source, target) {
  ordinaryDir(target);
  const sourceFiles = filesUnder(source);
  check(sourceFiles.length > 0, 'Source resource tree is empty');
  for (const f of sourceFiles) {
    const rel = path.relative(source, f);
    // Reject symlink ancestors in the extracted tree as well as symlink files.
    let current = target;
    const parts = rel.split(path.sep);
    for (const part of parts.slice(0, -1)) {
      current = path.join(current, part);
      ordinaryDir(current);
    }
    const other = path.join(target, rel);
    check(await sha256(f) === await sha256(other), 'Packaged resource differs: ' + rel);
  }
  return sourceFiles.length;
}
export async function checkMobile(source, unpacked) {
  const candidates = filesUnder(unpacked).filter(f => path.basename(f) === 'index.html' && path.basename(path.dirname(f)) === 'mobile');
  check(candidates.length > 0, 'No packaged mobile/index.html found: ' + unpacked);
  let match = 0;
  for (const candidate of candidates) {
    try { await checkTree(source, path.dirname(candidate)); match++; } catch { /* other candidate may match */ }
  }
  check(match === 1, 'Expected exactly one byte-identical packaged mobile tree, found ' + match);
}
function readAt(file, position, length) {
  const fd = fs.openSync(file, 'r');
  try {
    const buf = Buffer.alloc(length);
    check(fs.readSync(fd, buf, 0, length, position) === length, 'Incomplete package header: ' + file);
    return buf;
  } finally { fs.closeSync(fd); }
}
export function checkFormat(file, extension) {
  const {size} = ordinary(file);
  check(size > 64, 'Package too small');
  const header = readAt(file, 0, 64);
  switch (extension) {
    case '.deb': check(header.subarray(0, 8).toString() === '!<arch>\n', 'Not a Debian archive'); break;
    case '.AppImage':
      check(header.subarray(0, 4).equals(Buffer.from([0x7f, 0x45, 0x4c, 0x46])) &&
        header[4] === 2 && header[5] === 1 && header[8] === 0x41 && header[9] === 0x49 && header[10] === 2 &&
        header.readUInt16LE(18) === 0x3e, 'Not a type-2 x86-64 AppImage'); break;
    case '.exe': {
      check(header.subarray(0, 2).toString() === 'MZ', 'Not a Windows executable');
      const peOffset = header.readUInt32LE(60);
      check(peOffset >= 64 && peOffset <= size - 6, 'Invalid PE header offset');
      const pe = readAt(file, peOffset, 6);
      // NSIS commonly uses a 32-bit installer stub even for a 64-bit target.
      check(pe.subarray(0,4).equals(Buffer.from([0x50,0x45,0,0])) && [0x14c,0x8664].includes(pe.readUInt16LE(4)), 'Invalid x86/x64 PE installer');
      break;
    }
    case '.dmg': check(size >= 512 && readAt(file, size - 512, 4).toString() === 'koly', 'Not a UDIF DMG'); break;
    case '.zip': check(header.subarray(0,4).equals(Buffer.from([0x50,0x4b,3,4])), 'Not a ZIP archive'); break;
    default: throw new Error('Unexpected package format');
  }
  return size;
}
export function packageNames(platform, arch, version, sha) {
  const suffixes = definitions[platform + '-' + arch];
  check(suffixes && /^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/.test(version) && /^[0-9a-f]{40}$/.test(sha), 'Invalid build identity');
  const stem = 'Muse-Switcher-' + version + '-muse2api-' + milestone + '-' + sha.slice(0,12) + '-' + platform + '-' + arch;
  return suffixes.map(suffix => stem + (suffix === '.exe' ? '-setup' : '') + suffix);
}
export async function collect({platform, arch, version, sha, runId, runAttempt, inputFiles, outDir, buildEnvironment=null}) {
  const names = packageNames(platform, arch, version, sha);
  check(/^\d+$/.test(runId) && /^\d+$/.test(runAttempt), 'Invalid Actions run identity');
  const suffixes = definitions[platform + '-' + arch];
  check(inputFiles.length === names.length, 'Wrong number of installer files');
  for (let i=0;i<names.length;i++) {
    check(inputFiles[i].endsWith(suffixes[i]), 'Unexpected package extension/order');
    checkFormat(inputFiles[i], suffixes[i]);
  }
  fs.mkdirSync(outDir); // fail on existing/stale output
  const packages=[];
  for (let i=0;i<names.length;i++) {
    const dest = path.join(outDir,names[i]);
    fs.copyFileSync(inputFiles[i], dest, fs.constants.COPYFILE_EXCL);
    const bytes = checkFormat(dest,suffixes[i]);
    const digest = await sha256(dest);
    packages.push({file:names[i],bytes,sha256:digest});
  }
  const manifest = {schema:1, kind:'test-only', milestone, upstreamVersion:version, commit:sha, platform, arch,
    runId,runAttempt, buildEnvironment, signing:platform==='macos'?'ad-hoc; not notarized':'no production signing configured', packages};
  fs.writeFileSync(path.join(outDir,'BUILD-INFO.json'), JSON.stringify(manifest,null,2)+'\n',{flag:'wx'});
  const manifestHash = await sha256(path.join(outDir,'BUILD-INFO.json'));
  fs.writeFileSync(path.join(outDir,'SHA256SUMS'), [...packages.map(p=>p.sha256+'  '+p.file),manifestHash+'  BUILD-INFO.json'].join('\n')+'\n',{flag:'wx'});
  await verify(outDir);
  return manifest;
}
export async function verify(outDir) {
  ordinaryDir(outDir);
  const meta = path.join(outDir,'BUILD-INFO.json');
  ordinary(meta);
  const manifest = JSON.parse(fs.readFileSync(meta,'utf8'));
  check(manifest.schema===1 && manifest.kind==='test-only' && manifest.milestone===milestone &&
    /^\d+$/.test(manifest.runId) && /^\d+$/.test(manifest.runAttempt), 'Invalid build manifest');
  const names=packageNames(manifest.platform,manifest.arch,manifest.upstreamVersion,manifest.commit);
  const suffixes=definitions[manifest.platform+'-'+manifest.arch];
  check(Array.isArray(manifest.packages) && manifest.packages.length===names.length,'Manifest package count mismatch');
  const expected=[...names,'BUILD-INFO.json','SHA256SUMS'].sort();
  check(JSON.stringify(fs.readdirSync(outDir).sort())===JSON.stringify(expected),'Unexpected/missing artifact files');
  const lines=[];
  for(let i=0;i<names.length;i++){
    const p=manifest.packages[i],file=path.join(outDir,names[i]);
    check(p.file===names[i] && p.bytes===checkFormat(file,suffixes[i]) && p.sha256===await sha256(file),'Package hash/size mismatch: '+names[i]);
    lines.push(p.sha256+'  '+p.file);
  }
  lines.push(await sha256(meta)+'  BUILD-INFO.json');
  const sums=path.join(outDir,'SHA256SUMS');ordinary(sums);
  check(fs.readFileSync(sums,'utf8')===lines.join('\n')+'\n','SHA256SUMS mismatch');
  return manifest;
}
async function main(){
  const [cmd,...args]=process.argv.slice(2);
  switch(cmd){
    case 'check-ui': check(args.length===2,'check-ui RENDERER MOBILE');checkUi(...args);break;
    case 'check-tree': check(args.length===2,'check-tree SOURCE TARGET');console.log('Verified resource files:',await checkTree(...args));break;
    case 'check-mobile': check(args.length===2,'check-mobile SOURCE UNPACKED_ROOT');await checkMobile(...args);break;
    case 'collect': {
      const [platform,arch,outDir,...inputFiles]=args;
      const sha=execFileSync('git',['rev-parse','HEAD'],{encoding:'utf8'}).trim();
      check(sha===process.env.GITHUB_SHA,'Checkout does not match Actions commit');
      const version=JSON.parse(fs.readFileSync('package.json','utf8')).version;
      const hostPlatform={linux:'linux',windows:'win32',macos:'darwin'}[platform];
      check(process.platform===hostPlatform && process.arch===arch,'Runner architecture/platform mismatch');
      const toolVersion=(cmd)=>execFileSync(cmd,['--version'],{encoding:'utf8',timeout:30000}).trim();
      const buildEnvironment={node:process.version,npmLockSha256:await sha256('package-lock.json')};
      if(platform==='macos')buildEnvironment.swift=toolVersion('swiftc');
      else {
        buildEnvironment.rust=toolVersion('rustc');buildEnvironment.cargo=toolVersion('cargo');
        buildEnvironment.resolvedCargoLockSha256=await sha256('windows/src-tauri/Cargo.lock');
      }
      console.log(JSON.stringify(await collect({platform,arch,version,sha,runId:process.env.GITHUB_RUN_ID??'',runAttempt:process.env.GITHUB_RUN_ATTEMPT??'',inputFiles,outDir,buildEnvironment}),null,2));break;
    }
    case 'verify': check(args.length===1,'verify ARTIFACT_DIR');console.log(JSON.stringify(await verify(args[0]),null,2));break;
    default: throw new Error('Unknown artifact verification command');
  }
  console.log('PASS artifact packaging check:',cmd);
}
if(process.argv[1] && path.resolve(process.argv[1])===fileURLToPath(import.meta.url)) {
  main().catch(error=>{console.error(error.message);process.exitCode=1;});
}
