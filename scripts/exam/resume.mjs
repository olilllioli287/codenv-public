#!/usr/bin/env node
/**
 * 考卷／出版斷點續跑核心模組（供 run.mjs、release.sh、exam.sh、release-resume.sh 共用）。
 * 設計原則：fail-closed — 任一指紋、睡眠紀錄或時間戳無法確認即不沿用／作廢。
 */
import { createHash } from 'node:crypto';
import {
  closeSync,
  constants,
  existsSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  readSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  truncateSync,
  unlinkSync,
  writeSync,
} from 'node:fs';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const MAX_AGE_SECONDS = 86400; // 24 小時

export function compareId(a, b) {
  const ma = /^([A-Za-z]+)(\d+)$/.exec(a);
  const mb = /^([A-Za-z]+)(\d+)$/.exec(b);
  if (ma && mb) return ma[1].localeCompare(mb[1]) || Number(ma[2]) - Number(mb[2]) || a.localeCompare(b);
  return a.localeCompare(b);
}

function hashFileInto(hash, filePath) {
  const fd = openSync(filePath, 'r');
  try {
    const buf = Buffer.allocUnsafe(65536);
    while (true) {
      const n = readSync(fd, buf, 0, buf.length, null);
      if (n <= 0) break;
      hash.update(n === buf.length ? buf : buf.subarray(0, n));
    }
  } finally {
    closeSync(fd);
  }
}

export function hashTreeEntries(basePath, { requireAtLeastOneFile = true, prefix = '' } = {}) {
  if (!basePath) return { ok: false, error: '路徑為空' };
  let rootInfo;
  try {
    rootInfo = lstatSync(basePath);
  } catch (err) {
    return { ok: false, error: `無法讀取路徑 ${basePath}：${err.message}` };
  }
  if (!rootInfo.isDirectory()) {
    return { ok: false, error: `目標不是目錄：${basePath}` };
  }

  const entries = [];
  let fileCount = 0;

  function walk(absDir, relDir) {
    let children;
    try {
      children = readdirSync(absDir);
    } catch (err) {
      throw new Error(`無法列出目錄 ${absDir}：${err.message}`);
    }
    children.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    for (const name of children) {
      const abs = path.join(absDir, name);
      const rel = relDir ? `${relDir}/${name}` : name;
      const info = lstatSync(abs);
      const modeOct = (info.mode & 0o7777).toString(8).padStart(4, '0');
      if (info.isSymbolicLink()) {
        entries.push({ rel, type: 'link', mode: modeOct, abs, linkTarget: readlinkSync(abs) });
      } else if (info.isDirectory()) {
        entries.push({ rel, type: 'dir', mode: modeOct, abs });
        walk(abs, rel);
      } else if (info.isFile()) {
        fileCount += 1;
        entries.push({ rel, type: 'file', mode: modeOct, abs });
      } else {
        throw new Error(`遇到不支援的特殊檔案類型：${abs}`);
      }
    }
  }

  try {
    walk(basePath, prefix);
  } catch (err) {
    return { ok: false, error: err.message };
  }

  if (requireAtLeastOneFile && fileCount === 0) {
    return { ok: false, error: `目錄內沒有任何常規檔：${basePath}` };
  }

  entries.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
  const hash = createHash('sha256');
  try {
    for (const entry of entries) {
      hash.update(`${entry.type}\0${entry.rel}\0${entry.mode}\0`);
      if (entry.type === 'link') {
        hash.update(entry.linkTarget);
      } else if (entry.type === 'file') {
        hashFileInto(hash, entry.abs);
      }
      hash.update('\0');
    }
  } catch (err) {
    return { ok: false, error: `讀取檔案內容失敗：${err.message}` };
  }

  return { ok: true, hash: hash.digest('hex'), fileCount };
}

export function hashSingleDiskEntry(filePath, label, { followSymlink = false } = {}) {
  if (!filePath) return { ok: false, error: `${label} 路徑未設定` };
  try {
    const info = followSymlink ? statSync(filePath) : lstatSync(filePath);
    const modeOct = (info.mode & 0o7777).toString(8).padStart(4, '0');
    const hash = createHash('sha256');
    if (!followSymlink && info.isSymbolicLink()) {
      hash.update(`link\0${label}\0${modeOct}\0`);
      hash.update(readlinkSync(filePath));
      hash.update('\0');
      return { ok: true, hash: hash.digest('hex') };
    }
    if (!info.isFile()) {
      return { ok: false, error: `${label} 不是常規檔案：${filePath}` };
    }
    hash.update(`file\0${label}\0${modeOct}\0`);
    hashFileInto(hash, filePath);
    hash.update('\0');
    return { ok: true, hash: hash.digest('hex') };
  } catch (err) {
    return { ok: false, error: `無法讀取 ${label}（${filePath}）：${err.message}` };
  }
}

export function computeHeadTree(repoRoot) {
  try {
    const out = execFileSync('git', ['rev-parse', 'HEAD^{tree}'], {
      cwd: repoRoot,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim();
    if (!/^[0-9a-f]{40,64}$/.test(out)) {
      return { ok: false, error: `git HEAD^{tree} 格式異常：${out}` };
    }
    return { ok: true, headTree: out };
  } catch (err) {
    return { ok: false, error: `無法取得 git HEAD^{tree}：${err.message}` };
  }
}

export function computeOsBuild() {
  try {
    const out = execFileSync('sw_vers', ['-buildVersion'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim();
    if (!out) return { ok: false, error: 'sw_vers -buildVersion 回傳空字串' };
    return { ok: true, osBuild: out };
  } catch (err) {
    return { ok: false, error: `無法取得 macOS buildVersion：${err.message}` };
  }
}

export function computeAppFingerprint({ appPath, repoRoot }) {
  const tree = computeHeadTree(repoRoot);
  if (!tree.ok) return { ok: false, error: tree.error };
  if (!appPath) return { ok: false, error: '測試 App 路徑未設定' };
  const walked = hashTreeEntries(appPath, { requireAtLeastOneFile: true });
  if (!walked.ok) return { ok: false, error: `App 指紋失敗：${walked.error}` };
  return {
    ok: true,
    appHash: walked.hash,
    headTree: tree.headTree,
    appFileCount: walked.fileCount,
  };
}

export function computeExamFingerprint({ repoRoot, fakeAgyBin, mode }) {
  if (mode !== 'fast' && mode !== 'full') {
    return { ok: false, error: `無效的出版考卷模式：${mode}` };
  }
  const examDir = hashTreeEntries(path.join(repoRoot, 'scripts', 'exam'), {
    requireAtLeastOneFile: true,
    prefix: 'scripts/exam',
  });
  if (!examDir.ok) return { ok: false, error: `scripts/exam/ 指紋失敗：${examDir.error}` };

  const examSh = hashSingleDiskEntry(path.join(repoRoot, 'scripts', 'exam.sh'), 'scripts/exam.sh');
  if (!examSh.ok) return { ok: false, error: examSh.error };

  const sleepPy = hashSingleDiskEntry(path.join(repoRoot, 'scripts', 'release-sleep.py'), 'scripts/release-sleep.py');
  if (!sleepPy.ok) return { ok: false, error: sleepPy.error };

  const releaseSh = hashSingleDiskEntry(path.join(repoRoot, 'release.sh'), 'release.sh');
  if (!releaseSh.ok) return { ok: false, error: releaseSh.error };

  const fakeAgy = hashSingleDiskEntry(fakeAgyBin, 'CODENV_TEST_AGY_BIN', { followSymlink: true });
  if (!fakeAgy.ok) return { ok: false, error: fakeAgy.error };

  const hash = createHash('sha256');
  hash.update(`examDir\0${examDir.hash}\0`);
  hash.update(`examSh\0${examSh.hash}\0`);
  hash.update(`sleepPy\0${sleepPy.hash}\0`);
  hash.update(`releaseSh\0${releaseSh.hash}\0`);
  hash.update(`fakeAgy\0${fakeAgy.hash}\0`);
  hash.update(`mode\0${mode}\0`);

  return {
    ok: true,
    examHash: hash.digest('hex'),
    fakeAgyHash: fakeAgy.hash,
    mode,
  };
}

export function computeSelectionFingerprint({ requiredPath, requiredIds, selectedIds }) {
  if (!Array.isArray(selectedIds) || selectedIds.length === 0) {
    return { ok: false, error: '選題清單不可為空' };
  }
  const sortedSelected = [...new Set(selectedIds)].sort(compareId);
  const hash = createHash('sha256');

  if (requiredPath === 'all') {
    hash.update('requiredPath\0all\0');
  } else if (requiredPath) {
    const reqEntry = hashSingleDiskEntry(requiredPath, 'release-required.txt', { followSymlink: true });
    if (!reqEntry.ok) return { ok: false, error: reqEntry.error };
    hash.update(`requiredFile\0${reqEntry.hash}\0`);
  } else {
    const sortedReq = [...new Set(requiredIds ?? [])].sort(compareId);
    hash.update(`requiredIds\0${sortedReq.join('\n')}\0`);
  }

  hash.update(`selectedIds\0${sortedSelected.join('\n')}\0`);
  return {
    ok: true,
    selectionHash: hash.digest('hex'),
    selectedIds: sortedSelected,
  };
}

export function ensureNotSymlink(filePath) {
  try {
    const info = lstatSync(filePath);
    if (info.isSymbolicLink()) {
      throw new Error(`拒絕操作符號連結：${filePath}`);
    }
  } catch (err) {
    if (err && err.code === 'ENOENT') return;
    throw err;
  }
}

export function writeHeaderAtomic(resumeDir, headerObj) {
  mkdirSync(resumeDir, { recursive: true, mode: 0o700 });
  const headerPath = path.join(resumeDir, 'header.json');
  ensureNotSymlink(headerPath);
  const content = JSON.stringify(headerObj, null, 2) + '\n';
  const buf = Buffer.from(content, 'utf8');
  const tmpPath = path.join(resumeDir, `.header.json.tmp.${process.pid}.${Date.now()}`);
  const fd = openSync(tmpPath, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
  try {
    writeSync(fd, buf, 0, buf.length);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
  renameSync(tmpPath, headerPath);
  const headerSha = createHash('sha256').update(buf).digest('hex');
  return { headerPath, headerSha };
}

export function readHeader(resumeDir) {
  const headerPath = path.join(resumeDir, 'header.json');
  let info;
  try {
    info = lstatSync(headerPath);
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      return { ok: false, missing: true, error: '找不到 header.json' };
    }
    return { ok: false, missing: false, error: `讀取 header.json 失敗：${err.message}` };
  }
  if (info.isSymbolicLink() || !info.isFile()) {
    return { ok: false, missing: false, error: 'header.json 不可是符號連結或非檔案' };
  }
  try {
    const raw = readFileSync(headerPath);
    const headerSha = createHash('sha256').update(raw).digest('hex');
    const header = JSON.parse(raw.toString('utf8'));
    if (!header || typeof header !== 'object') {
      return { ok: false, missing: false, error: 'header.json 內容不是物件' };
    }
    for (const key of ['mode', 'osBuild', 'headTree', 'appHash', 'examHash', 'selectionHash']) {
      if (typeof header[key] !== 'string' || !header[key]) {
        return { ok: false, missing: false, error: `header.json 缺少或空白欄位：${key}` };
      }
    }
    if (typeof header.createdAt !== 'number' || !Number.isFinite(header.createdAt) || header.createdAt <= 0) {
      return { ok: false, missing: false, error: 'header.json createdAt 無效' };
    }
    if (!Array.isArray(header.selectedIds) || !header.selectedIds.every(x => typeof x === 'string' && x.length > 0)) {
      return { ok: false, missing: false, error: 'header.json selectedIds 無效' };
    }
    return { ok: true, header, headerSha };
  } catch (err) {
    return { ok: false, missing: false, error: `header.json 解析失敗：${err.message}` };
  }
}

export function getResultsOffset(resumeDir) {
  const resultsPath = path.join(resumeDir, 'results.jsonl');
  try {
    const info = lstatSync(resultsPath);
    if (info.isSymbolicLink()) throw new Error('results.jsonl 不可是符號連結');
    return info.size;
  } catch (err) {
    if (err && err.code === 'ENOENT') return 0;
    throw err;
  }
}

export function ensureTrailingNewline(resumeDir) {
  const resultsPath = path.join(resumeDir, 'results.jsonl');
  let info;
  try {
    info = lstatSync(resultsPath);
  } catch (err) {
    if (err && err.code === 'ENOENT') return;
    throw err;
  }
  if (info.isSymbolicLink() || !info.isFile() || info.size === 0) return;
  const fd = openSync(resultsPath, constants.O_RDWR);
  try {
    const lastByte = Buffer.allocUnsafe(1);
    const n = readSync(fd, lastByte, 0, 1, info.size - 1);
    if (n === 1 && lastByte[0] !== 0x0a) {
      const nl = Buffer.from('\n', 'utf8');
      writeSync(fd, nl, 0, 1, info.size);
      fsyncSync(fd);
    }
  } finally {
    closeSync(fd);
  }
}

export function appendResultAtomic(resumeDir, row) {
  mkdirSync(resumeDir, { recursive: true, mode: 0o700 });
  const resultsPath = path.join(resumeDir, 'results.jsonl');
  ensureNotSymlink(resultsPath);
  const buf = Buffer.from(JSON.stringify(row) + '\n', 'utf8');
  const fd = openSync(resultsPath, constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT, 0o600);
  try {
    let offset = 0;
    while (offset < buf.length) {
      const written = writeSync(fd, buf, offset, buf.length - offset);
      if (written <= 0) throw new Error('寫入 results.jsonl 失敗');
      offset += written;
    }
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

export function rollbackResultsToOffset(resumeDir, byteOffset, { invalidate = false } = {}) {
  const resultsPath = path.join(resumeDir, 'results.jsonl');
  if (Number.isInteger(byteOffset) && byteOffset >= 0 && existsSync(resultsPath)) {
    const info = lstatSync(resultsPath);
    if (!info.isSymbolicLink() && info.isFile() && info.size > byteOffset) {
      truncateSync(resultsPath, byteOffset);
      const fd = openSync(resultsPath, 'r+');
      try {
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
    }
  }
  if (invalidate) {
    invalidateResumeCache(resumeDir, { keepBuild: false });
  }
}

export function invalidateResumeCache(resumeDir, { keepBuild = false } = {}) {
  for (const name of ['header.json', 'results.jsonl']) {
    const target = path.join(resumeDir, name);
    try {
      unlinkSync(target);
    } catch (err) {
      if (!err || err.code !== 'ENOENT') throw err;
    }
  }
  if (!keepBuild) {
    const buildDir = path.join(resumeDir, 'build');
    rmSync(buildDir, { recursive: true, force: true });
  }
}

export function parseResultsFile(resumeDir, expectedHeaderSha, { now = Date.now() / 1000, fromOffset = 0 } = {}) {
  const resultsPath = path.join(resumeDir, 'results.jsonl');
  let rawBuf;
  try {
    const info = lstatSync(resultsPath);
    if (info.isSymbolicLink() || !info.isFile()) {
      return { ok: false, invalidateAll: true, error: 'results.jsonl 不可是符號連結或非檔案' };
    }
    rawBuf = readFileSync(resultsPath);
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      return {
        ok: true,
        rows: [],
        latestById: new Map(),
        earliestStart: null,
        corruptLines: 0,
        headerShaMismatchLines: 0,
      };
    }
    return { ok: false, invalidateAll: true, error: `讀取 results.jsonl 失敗：${err.message}` };
  }

  const sliceBuf = fromOffset > 0 && fromOffset <= rawBuf.length ? rawBuf.subarray(fromOffset) : rawBuf;
  const text = sliceBuf.toString('utf8');
  const rows = [];
  const latestById = new Map();
  let earliestStart = null;
  let corruptLines = 0;
  let headerShaMismatchLines = 0;

  for (const rawLine of text.split('\n')) {
    const line = rawLine.replace(/\r$/, '');
    if (!line.trim()) continue;
    let obj;
    try {
      obj = JSON.parse(line);
    } catch {
      corruptLines += 1;
      continue;
    }
    if (
      !obj ||
      typeof obj !== 'object' ||
      typeof obj.id !== 'string' ||
      !obj.id ||
      (obj.status !== 'pass' && obj.status !== 'fail') ||
      typeof obj.headerSha !== 'string' ||
      !obj.headerSha
    ) {
      corruptLines += 1;
      continue;
    }
    if (expectedHeaderSha && obj.headerSha !== expectedHeaderSha) {
      headerShaMismatchLines += 1;
      continue;
    }
    // 規格 D：時間異常（start>now、end<start、非數字）整份作廢
    if (
      typeof obj.start !== 'number' ||
      typeof obj.end !== 'number' ||
      !Number.isFinite(obj.start) ||
      !Number.isFinite(obj.end) ||
      obj.start <= 0 ||
      obj.end < obj.start ||
      obj.start > now ||
      obj.end > now
    ) {
      return {
        ok: false,
        invalidateAll: true,
        error: `時間異常（${obj.id}：start=${obj.start}、end=${obj.end}、now=${Math.floor(now)}）`,
      };
    }
    rows.push(obj);
    latestById.set(obj.id, obj);
    if (earliestStart === null || obj.start < earliestStart) {
      earliestStart = obj.start;
    }
  }

  return {
    ok: true,
    rows,
    latestById,
    earliestStart,
    corruptLines,
    headerShaMismatchLines,
  };
}

export function compareCacheValidity({
  storedHeader,
  storedHeaderSha,
  currentApp,
  currentExam,
  currentSelection,
  currentOsBuild,
  resumeDir,
  checkSelection = true,
  now = Date.now() / 1000,
}) {
  const details = {
    appMatch: Boolean(currentApp?.ok && storedHeader.appHash === currentApp.appHash && storedHeader.headTree === currentApp.headTree),
    examMatch: Boolean(currentExam?.ok && storedHeader.examHash === currentExam.examHash && storedHeader.mode === currentExam.mode),
    selectionMatch: !checkSelection || Boolean(currentSelection?.ok && storedHeader.selectionHash === currentSelection.selectionHash),
    osMatch: Boolean(currentOsBuild?.ok && storedHeader.osBuild === currentOsBuild.osBuild),
    expiryValid: false,
    expiryReason: '',
    mismatches: [],
    timestampAnomaly: null,
    results: null,
  };

  if (!details.appMatch) details.mismatches.push('App 指紋');
  if (!details.examMatch) details.mismatches.push('考卷指紋');
  if (checkSelection && !details.selectionMatch) details.mismatches.push('必跑／選題清單指紋');
  if (!details.osMatch) details.mismatches.push('macOS 版本');

  if (!Number.isFinite(storedHeader.createdAt) || storedHeader.createdAt <= 0 || storedHeader.createdAt > now) {
    details.expiryValid = false;
    details.expiryReason = `時間異常（header.createdAt=${storedHeader.createdAt}）`;
    details.timestampAnomaly = details.expiryReason;
    details.mismatches.push('時間異常');
    return { valid: false, details };
  }

  const parsed = parseResultsFile(resumeDir, storedHeaderSha, { now });
  if (!parsed.ok) {
    details.expiryValid = false;
    details.expiryReason = parsed.error;
    details.timestampAnomaly = parsed.error;
    details.mismatches.push('時間異常');
    return { valid: false, details };
  }
  details.results = parsed;

  // 規格 D：24 小時從 header.createdAt 與各題 start 取較早者起算；0 題通過也受 createdAt 限制
  const anchor = parsed.earliestStart !== null
    ? Math.min(storedHeader.createdAt, parsed.earliestStart)
    : storedHeader.createdAt;
  const ageSeconds = now - anchor;
  if (ageSeconds > MAX_AGE_SECONDS) {
    details.expiryValid = false;
    details.expiryReason = `已超過 24 小時（經過 ${Math.floor(ageSeconds / 3600)} 小時）`;
    details.mismatches.push('過期（超過 24 小時）');
  } else {
    details.expiryValid = true;
    details.expiryReason = `有效（剩餘約 ${Math.max(0, Math.floor((MAX_AGE_SECONDS - ageSeconds) / 60))} 分鐘）`;
  }

  return {
    valid: details.mismatches.length === 0,
    details,
  };
}

export function capturePmsetSnapshot(repoRoot, { pmsetLogOverride } = {}) {
  const sleepPy = path.join(repoRoot, 'scripts', 'release-sleep.py');
  let snapshotFile = null;
  let owned = false;
  try {
    if (pmsetLogOverride !== undefined) {
      if (!pmsetLogOverride || !existsSync(pmsetLogOverride)) {
        return { ok: false, error: '讀不到指定的 pmset 測試記錄' };
      }
      snapshotFile = pmsetLogOverride;
    } else {
      const tmpFile = path.join(tmpdir(), `codenv-resume-pmset-${process.pid}-${Date.now()}.log`);
      const out = execFileSync('pmset', ['-g', 'log'], {
        encoding: 'utf8',
        maxBuffer: 64 * 1024 * 1024,
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      const fd = openSync(tmpFile, constants.O_WRONLY | constants.O_CREAT | constants.O_TRUNC, 0o600);
      try {
        writeSync(fd, Buffer.from(out, 'utf8'));
      } finally {
        closeSync(fd);
      }
      snapshotFile = tmpFile;
      owned = true;
    }

    const logData = readFileSync(snapshotFile);
    const checkOut = execFileSync('python3', ['-B', sleepPy, '--check'], {
      input: logData,
      encoding: 'utf8',
      stdio: ['pipe', 'pipe', 'pipe'],
    }).trim();

    if (!checkOut.startsWith('OK\t')) {
      const msg = checkOut.startsWith('WARN\t') ? checkOut.slice(5) : (checkOut || '未知解析錯誤');
      if (owned && snapshotFile) rmSync(snapshotFile, { force: true });
      return { ok: false, error: `pmset 睡眠紀錄解析失敗：${msg}` };
    }
    const earliestEpoch = Number(checkOut.slice(3));
    return { ok: true, file: snapshotFile, owned, earliestEpoch };
  } catch (err) {
    if (owned && snapshotFile) rmSync(snapshotFile, { force: true });
    return { ok: false, error: `讀取或驗證 pmset 失敗：${err.message}` };
  }
}

export function evaluateSleepBatch(repoRoot, pmsetLogFile, queries) {
  if (!queries.length) {
    return { ok: true, results: new Map(), hasCoverageError: false, hasSlept: false };
  }
  const sleepPy = path.join(repoRoot, 'scripts', 'release-sleep.py');
  const queryFile = path.join(tmpdir(), `codenv-sleep-batch-${process.pid}-${Date.now()}.tsv`);
  try {
    const content = queries.map(q => `${q.id}\t${q.start}\t${q.end}`).join('\n') + '\n';
    const fd = openSync(queryFile, constants.O_WRONLY | constants.O_CREAT | constants.O_TRUNC, 0o600);
    try {
      writeSync(fd, Buffer.from(content, 'utf8'));
    } finally {
      closeSync(fd);
    }
    const logData = readFileSync(pmsetLogFile);
    const out = execFileSync('python3', ['-B', sleepPy, '--batch', queryFile], {
      input: logData,
      encoding: 'utf8',
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const results = new Map();
    let hasCoverageError = false;
    let hasSlept = false;
    let firstError = '';
    for (const rawLine of out.split(/\r?\n/)) {
      if (!rawLine.trim()) continue;
      if (rawLine.startsWith('WARN\t')) {
        return { ok: false, error: rawLine.slice(5), results: new Map(), hasCoverageError: true, hasSlept: false };
      }
      const parts = rawLine.split('\t');
      const [id, status, a1 = '', a2 = ''] = parts;
      if (status === 'AWAKE') {
        results.set(id, { status: 'AWAKE' });
      } else if (status === 'SLEPT') {
        hasSlept = true;
        results.set(id, { status: 'SLEPT', sleepAt: a1, wakeAt: a2 });
      } else {
        hasCoverageError = true;
        if (!firstError) firstError = a1 || 'pmset 批次比對失敗';
        results.set(id, { status: 'ERROR', reason: a1 || 'pmset 批次比對失敗' });
      }
    }
    for (const q of queries) {
      if (!results.has(q.id)) {
        hasCoverageError = true;
        if (!firstError) firstError = `缺少 ${q.id} 的睡眠檢查結果`;
        results.set(q.id, { status: 'ERROR', reason: '缺少睡眠檢查結果' });
      }
    }
    return { ok: true, results, hasCoverageError, hasSlept, firstError };
  } catch (err) {
    return { ok: false, error: `執行 release-sleep.py --batch 失敗：${err.message}`, results: new Map(), hasCoverageError: true, hasSlept: false };
  } finally {
    rmSync(queryFile, { force: true });
  }
}

export function formatEpochIso(epochSec) {
  if (!Number.isFinite(epochSec)) return '未知';
  return new Date(epochSec * 1000).toISOString();
}

export function formatFingerprintSummary(compareDetails, { invalidatedReason = '', pmsetDisabledReason = '' } = {}) {
  const lines = [];
  if (invalidatedReason) {
    lines.push(`存檔作廢：${invalidatedReason}`);
  }
  if (pmsetDisabledReason) {
    lines.push(`續跑停用（pmset ERROR）：${pmsetDisabledReason}`);
  }
  if (compareDetails) {
    const appText = compareDetails.appMatch ? '同' : '異';
    const examText = compareDetails.examMatch ? '同' : '異';
    const selText = compareDetails.selectionMatch ? '同' : '異';
    const osText = compareDetails.osMatch ? '同' : '異';
    const expText = compareDetails.expiryValid ? `有效（${compareDetails.expiryReason}）` : `無效（${compareDetails.expiryReason}）`;
    lines.push(
      `指紋比對：App ${appText}／考卷 ${examText}／必跑清單 ${selText}／macOS 版本 ${osText}／24 小時有效期 ${expText}`
    );
  }
  return lines;
}

export function buildPublicationRecord({
  version,
  mode,
  reusedEntries,
  rerunEntries,
  compareDetails,
  invalidatedReason,
  pmsetDisabledReason,
  allReused,
}) {
  const lines = [];
  if (invalidatedReason) {
    lines.push(`存檔作廢：${invalidatedReason}`);
  }
  if (pmsetDisabledReason) {
    lines.push(`續跑停用（pmset ERROR）：${pmsetDisabledReason}`);
  }

  const reusedPart = reusedEntries.length
    ? reusedEntries
        .map(e => `${e.id}（原始通過時間 ${formatEpochIso(e.end)}，header=${String(e.headerSha).slice(0, 12)}）`)
        .join('、')
    : '無';
  const rerunPart = rerunEntries.length
    ? rerunEntries.map(e => `${e.id}（${e.reason}）`).join('、')
    : '無';

  const fpText = compareDetails
    ? `App ${compareDetails.appMatch ? '同' : '異'}／考卷 ${compareDetails.examMatch ? '同' : '異'}／必跑清單 ${compareDetails.selectionMatch ? '同' : '異'}／macOS 版本 ${compareDetails.osMatch ? '同' : '異'}／24 小時有效期 ${compareDetails.expiryValid ? '有效' : '過期或無效'}`
    : '新建存檔（無舊存檔）';

  if (allReused) {
    lines.push(`本輪全部沿用（版本 ${version || '未知'}，模式 ${mode || '未知'}，共 ${reusedEntries.length} 題，實跑 0 題）`);
    lines.push('各題原始通過時間：');
    for (const e of reusedEntries) {
      lines.push(`  ${e.id}：原始通過時間 ${formatEpochIso(e.end)}（header=${String(e.headerSha).slice(0, 12)}）`);
    }
  }
  lines.push(
    `續跑：沿用 ${reusedEntries.length} 題（${reusedPart}）；重跑 ${rerunEntries.length} 題（${rerunPart}）；指紋比對：${fpText}`
  );
  return lines.join('\n') + '\n';
}

// ---------- CLI 入口（供 release.sh、exam.sh、release-resume.sh 呼叫） ----------

function parseCliFlags(argv) {
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i];
    if (!k.startsWith('--')) throw new Error(`無效參數：${k}`);
    if (k === '--invalidate' || k === '--keep-build' || k === '--check-only') {
      opts[k.slice(2)] = true;
    } else {
      const v = argv[++i];
      if (v === undefined) throw new Error(`${k} 缺少值`);
      opts[k.slice(2)] = v;
    }
  }
  return opts;
}

function readIdsFile(filePath) {
  return [...new Set(
    readFileSync(filePath, 'utf8')
      .split(/\r?\n/)
      .map(l => l.split('#')[0].trim())
      .filter(Boolean)
  )].sort(compareId);
}

function runCli() {
  const [cmd, ...rest] = process.argv.slice(2);
  if (!cmd) {
    console.error('用法：resume.mjs <inspect|write-header|offset|rollback|post-sleep|report|status> ...');
    process.exit(2);
  }
  const opts = parseCliFlags(rest);

  if (cmd === 'inspect') {
    // 檢查既有存檔與目前建置前指紋（headTree、preserved App、exam、selection、osBuild、24h）
    const repoRoot = path.resolve(opts['repo-root']);
    const resumeDir = path.resolve(opts['resume-dir']);
    const mode = opts.mode;
    const fakeAgyBin = opts['fake-agy'] ?? process.env.CODENV_TEST_AGY_BIN ?? '';
    const requiredPath = opts['required-file'];
    const selectedIds = opts['selected-ids-file'] ? readIdsFile(opts['selected-ids-file']) : [];
    const requiredIds = requiredPath && requiredPath !== 'all' ? readIdsFile(requiredPath) : [];
    const now = Date.now() / 1000;

    const headTreeRes = computeHeadTree(repoRoot);
    const examRes = computeExamFingerprint({ repoRoot, fakeAgyBin, mode });
    const selRes = computeSelectionFingerprint({ requiredPath, requiredIds, selectedIds });
    const osRes = computeOsBuild();

    const envErrors = [];
    if (!headTreeRes.ok) envErrors.push(headTreeRes.error);
    if (!examRes.ok) envErrors.push(examRes.error);
    if (!selRes.ok) envErrors.push(selRes.error);
    if (!osRes.ok) envErrors.push(osRes.error);

    if (envErrors.length) {
      console.log(JSON.stringify({
        canUseResume: false,
        reuseApp: false,
        invalidatedReason: `指紋無法確認（${envErrors.join('；')}）`,
        envErrors,
      }));
      return;
    }

    const stored = readHeader(resumeDir);
    if (!stored.ok) {
      console.log(JSON.stringify({
        canUseResume: true,
        hasExistingCache: !stored.missing,
        reuseApp: false,
        invalidatedReason: stored.missing ? '' : stored.error,
        headTree: headTreeRes.headTree,
        examHash: examRes.examHash,
        selectionHash: selRes.selectionHash,
        osBuild: osRes.osBuild,
      }));
      return;
    }

    const preservedApp = path.join(resumeDir, 'build', 'codenv-test.app');
    const appRes = computeAppFingerprint({ appPath: preservedApp, repoRoot });
    const cmp = compareCacheValidity({
      storedHeader: stored.header,
      storedHeaderSha: stored.headerSha,
      currentApp: appRes,
      currentExam: examRes,
      currentSelection: selRes,
      currentOsBuild: osRes,
      resumeDir,
      checkSelection: true,
      now,
    });

    const invalidatedReason = cmp.valid
      ? ''
      : !appRes.ok
        ? `App 指紋（${appRes.error}）`
        : cmp.details.mismatches.join('、');

    console.log(JSON.stringify({
      canUseResume: true,
      hasExistingCache: true,
      reuseApp: cmp.valid,
      invalidatedReason,
      compareDetails: cmp.details,
      headTree: headTreeRes.headTree,
      appHash: appRes.ok ? appRes.appHash : '',
      examHash: examRes.examHash,
      selectionHash: selRes.selectionHash,
      osBuild: osRes.osBuild,
      headerSha: stored.headerSha,
    }));
    return;
  }

  if (cmd === 'write-header') {
    const repoRoot = path.resolve(opts['repo-root']);
    const resumeDir = path.resolve(opts['resume-dir']);
    const appPath = path.resolve(opts['app-path']);
    const version = opts.version || '';
    const mode = opts.mode;
    const fakeAgyBin = opts['fake-agy'] ?? process.env.CODENV_TEST_AGY_BIN ?? '';
    const requiredPath = opts['required-file'];
    const selectedIds = readIdsFile(opts['selected-ids-file']);
    const requiredIds = requiredPath && requiredPath !== 'all' ? readIdsFile(requiredPath) : [];

    const appRes = computeAppFingerprint({ appPath, repoRoot });
    const examRes = computeExamFingerprint({ repoRoot, fakeAgyBin, mode });
    const selRes = computeSelectionFingerprint({ requiredPath, requiredIds, selectedIds });
    const osRes = computeOsBuild();

    const errs = [appRes, examRes, selRes, osRes].filter(r => !r.ok).map(r => r.error);
    if (errs.length) {
      console.log(JSON.stringify({ ok: false, error: errs.join('；') }));
      process.exit(1);
    }

    const headerObj = {
      schemaVersion: 1,
      version,
      mode,
      createdAt: Math.floor(Date.now() / 1000),
      osBuild: osRes.osBuild,
      headTree: appRes.headTree,
      appHash: appRes.appHash,
      examHash: examRes.examHash,
      selectionHash: selRes.selectionHash,
      selectedIds: selRes.selectedIds,
      requiredIds,
    };
    const { headerSha } = writeHeaderAtomic(resumeDir, headerObj);
    console.log(JSON.stringify({ ok: true, headerSha, header: headerObj }));
    return;
  }

  if (cmd === 'offset') {
    const resumeDir = path.resolve(opts['resume-dir']);
    console.log(String(getResultsOffset(resumeDir)));
    return;
  }

  if (cmd === 'rollback') {
    const resumeDir = path.resolve(opts['resume-dir']);
    const offset = Number(opts.offset ?? '0');
    rollbackResultsToOffset(resumeDir, Number.isInteger(offset) ? offset : 0, {
      invalidate: Boolean(opts.invalidate),
    });
    return;
  }

  if (cmd === 'post-sleep') {
    // 考卷結束後：一次抓 pmset 批次檢查本輪新增的行；若 ERROR 回滾新增行；若任一本輪實跑題 SLEPT 回傳 SLEPT
    const repoRoot = path.resolve(opts['repo-root']);
    const resumeDir = path.resolve(opts['resume-dir']);
    const fromOffset = Number(opts['from-offset'] ?? '0');
    const examStart = Number(opts['exam-start'] ?? '0');
    const examEnd = Number(opts['exam-end'] ?? '0');
    const pmsetLog = opts['pmset-log'];

    const snap = capturePmsetSnapshot(repoRoot, {
      pmsetLogOverride: pmsetLog !== undefined ? pmsetLog : process.env.CODENV_RELEASE_PMSET_LOG,
    });
    if (!snap.ok) {
      rollbackResultsToOffset(resumeDir, fromOffset, { invalidate: false });
      console.log(JSON.stringify({ status: 'ERROR', error: snap.error, rolledBack: true }));
      return;
    }
    try {
      const stored = readHeader(resumeDir);
      const now = Date.now() / 1000;
      const parsed = stored.ok
        ? parseResultsFile(resumeDir, stored.headerSha, { now, fromOffset })
        : { ok: true, rows: [] };

      const queries = [];
      if (parsed.ok && parsed.rows.length > 0) {
        parsed.rows.forEach((row, idx) => {
          queries.push({ id: `row_${idx}_${row.id}`, caseId: row.id, start: row.start, end: row.end });
        });
      } else if (examStart > 0 && examEnd >= examStart) {
        queries.push({ id: '__whole__', caseId: '__whole__', start: examStart, end: examEnd });
      }

      const evalRes = evaluateSleepBatch(repoRoot, snap.file, queries);
      if (!evalRes.ok || evalRes.hasCoverageError) {
        rollbackResultsToOffset(resumeDir, fromOffset, { invalidate: false });
        console.log(JSON.stringify({
          status: 'ERROR',
          error: evalRes.error || evalRes.firstError || 'pmset 記錄未涵蓋本輪區間',
          rolledBack: true,
        }));
        return;
      }

      const sleptCases = [];
      for (const q of queries) {
        const r = evalRes.results.get(q.id);
        if (r && r.status === 'SLEPT') {
          sleptCases.push({ id: q.caseId, sleepAt: r.sleepAt, wakeAt: r.wakeAt });
        }
      }
      if (sleptCases.length > 0) {
        console.log(JSON.stringify({ status: 'SLEPT', sleptCases }));
        return;
      }
      console.log(JSON.stringify({ status: 'AWAKE', checkedCount: queries.length }));
    } finally {
      if (snap.owned && snap.file) rmSync(snap.file, { force: true });
    }
    return;
  }

  if (cmd === 'report') {
    const planFile = opts['plan-file'];
    const inspectFile = opts['inspect-file'];
    const lastRunFile = opts['last-run-file'];
    const version = opts.version || '';
    const mode = opts.mode || '';
    const invalidatedReason = opts['invalidated-reason'] || '';
    const pmsetDisabledReason = opts['pmset-disabled-reason'] || '';
    let plan = null;
    if (planFile && existsSync(planFile)) {
      try {
        plan = JSON.parse(readFileSync(planFile, 'utf8'));
      } catch {
        plan = null;
      }
    }
    let inspectData = null;
    if (inspectFile && existsSync(inspectFile)) {
      try {
        inspectData = JSON.parse(readFileSync(inspectFile, 'utf8'));
      } catch {
        inspectData = null;
      }
    }
    const effectiveInvalidated = invalidatedReason || plan?.invalidatedReason || '';
    const effectivePmsetDisabled = pmsetDisabledReason || plan?.pmsetDisabledReason || '';
    const effectiveCompare = (effectiveInvalidated && inspectData?.compareDetails)
      ? inspectData.compareDetails
      : (plan?.compareDetails || inspectData?.compareDetails || null);
    let rerunEntries = plan?.rerunEntries || [];
    if (!rerunEntries.length && opts['selected-ids-file'] && existsSync(opts['selected-ids-file']) && !(plan?.allReused)) {
      const fallbackIds = readIdsFile(opts['selected-ids-file']);
      const fallbackReason = effectivePmsetDisabled
        ? '睡眠作廢'
        : effectiveInvalidated
          ? (effectiveInvalidated.includes('過期') && !effectiveInvalidated.includes('指紋') && !effectiveInvalidated.includes('macOS')
            ? '過期'
            : `指紋作廢（${effectiveInvalidated}）`)
          : '未完成（沒跑或被中斷）';
      rerunEntries = fallbackIds.map(id => ({ id, reason: fallbackReason }));
    } else if (effectiveInvalidated && rerunEntries.length) {
      const isExpOnly = effectiveInvalidated.includes('過期') && !effectiveInvalidated.includes('指紋') && !effectiveInvalidated.includes('macOS');
      const overrideReason = isExpOnly ? '過期' : `指紋作廢（${effectiveInvalidated}）`;
      rerunEntries = rerunEntries.map(e => ({ ...e, reason: overrideReason }));
    }
    const text = buildPublicationRecord({
      version,
      mode: plan?.mode || mode,
      reusedEntries: plan?.reusedEntries || [],
      rerunEntries,
      compareDetails: effectiveCompare,
      invalidatedReason: effectiveInvalidated,
      pmsetDisabledReason: effectivePmsetDisabled,
      allReused: Boolean(plan?.allReused),
    });
    if (lastRunFile) {
      mkdirSync(path.dirname(lastRunFile), { recursive: true, mode: 0o700 });
      ensureNotSymlink(lastRunFile);
      const tmp = `${lastRunFile}.tmp.${process.pid}`;
      const fd = openSync(tmp, constants.O_WRONLY | constants.O_CREAT | constants.O_TRUNC, 0o600);
      try {
        writeSync(fd, Buffer.from(text, 'utf8'));
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      renameSync(tmp, lastRunFile);
    }
    process.stdout.write(text);
    return;
  }

  if (cmd === 'status') {
    const resumeDir = path.resolve(opts['resume-dir']);
    if (!existsSync(resumeDir)) {
      console.log(`無續跑存檔：${resumeDir}`);
      return;
    }
    const stored = readHeader(resumeDir);
    if (!stored.ok) {
      console.log(`存檔無效或未完成（${stored.error}）：${resumeDir}`);
      return;
    }
    const now = Date.now() / 1000;
    const h = stored.header;
    const parsed = parseResultsFile(resumeDir, stored.headerSha, { now });
    const appExists = existsSync(path.join(resumeDir, 'build', 'codenv-test.app'));
    let passCount = 0;
    let failCount = 0;
    if (parsed.ok) {
      for (const row of parsed.latestById.values()) {
        if (row.status === 'pass') passCount += 1;
        else if (row.status === 'fail') failCount += 1;
      }
    }
    const anchor = parsed.ok && parsed.earliestStart !== null
      ? Math.min(h.createdAt, parsed.earliestStart)
      : h.createdAt;
    const ageSec = now - anchor;
    const expired = !parsed.ok || h.createdAt > now || ageSec > MAX_AGE_SECONDS;
    console.log(`版本：${h.version || path.basename(resumeDir)}`);
    console.log(`路徑：${resumeDir}`);
    console.log(`模式：${h.mode}；選題數：${h.selectedIds.length}；建立時間：${formatEpochIso(h.createdAt)}`);
    console.log(`有效期：${expired ? (parsed.ok ? '已過期（超過 24 小時）' : `無效（${parsed.error}）`) : `有效（剩餘約 ${Math.max(0, Math.floor((MAX_AGE_SECONDS - ageSec) / 60))} 分鐘）`}`);
    console.log(`保留測試 App：${appExists ? '存在' : '不存在'}`);
    console.log(`指紋：App=${h.appHash.slice(0, 12)}、Tree=${h.headTree.slice(0, 12)}、Exam=${h.examHash.slice(0, 12)}、Sel=${h.selectionHash.slice(0, 12)}、macOS=${h.osBuild}`);
    if (parsed.ok) {
      console.log(`進度：通過 ${passCount}、失敗 ${failCount}、未完成 ${Math.max(0, h.selectedIds.length - passCount - failCount)}（壞行 ${parsed.corruptLines}、header 不符 ${parsed.headerShaMismatchLines}）`);
    }
    const lastRunPath = path.join(resumeDir, 'last-run.txt');
    if (existsSync(lastRunPath)) {
      console.log('最近一次紀錄：');
      for (const line of readFileSync(lastRunPath, 'utf8').trim().split('\n')) {
        console.log(`  ${line}`);
      }
    }
    return;
  }

  console.error(`未知子指令：${cmd}`);
  process.exit(2);
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    runCli();
  } catch (err) {
    console.error(`resume.mjs 錯誤：${err.message}`);
    process.exit(1);
  }
}
