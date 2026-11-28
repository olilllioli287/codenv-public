import { cases, command, run, root } from './common.mjs';
import { createHash } from 'node:crypto';
import { createReadStream, readFileSync, writeFileSync, rmSync, mkdirSync } from 'node:fs';
import { appendFile, lstat, mkdir, readlink, readdir, realpath } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { formatAttention, historyPath, parseRecentRuns, readHistory } from './report.mjs';
import {
  appendResultAtomic,
  capturePmsetSnapshot,
  compareCacheValidity,
  compareId,
  computeAppFingerprint,
  computeExamFingerprint,
  computeOsBuild,
  computeSelectionFingerprint,
  ensureTrailingNewline,
  evaluateSleepBatch,
  formatEpochIso,
  invalidateResumeCache,
  readHeader,
  writeHeaderAtomic,
} from './resume.mjs';

const usage = '用法：scripts/exam.sh [dev|holdout|all] [--require <清單檔或 all>] [--ids <案例 ID 清單>] [--only <案例 ID>] [--resume-dir <續跑目錄>]（清單每行一個案例 ID，可用 # 註解；必跑案例會自動加入；--ids 不可和 --only 同用）';

if (process.env.CODENV_EXAM_SPLIT_MERGE === '1') {
  const [batchFile, c587File, p1RcRaw, p2RcRaw] = process.argv.slice(2);
  const p1Rc = Number.isFinite(Number(p1RcRaw)) ? Number(p1RcRaw) : 1;
  const p2Rc = Number.isFinite(Number(p2RcRaw)) ? Number(p2RcRaw) : 1;
  let batch;
  try {
    batch = JSON.parse(readFileSync(batchFile, 'utf8'));
  } catch (error) {
    console.error(`錯誤：無法讀取第一階段考卷結果（${error.message}）`);
    process.exit(p1Rc !== 0 ? p1Rc : 1);
  }
  let c587 = null;
  try {
    c587 = JSON.parse(readFileSync(c587File, 'utf8'));
  } catch {
    c587 = null;
  }
  let passed = batch.passed;
  let failed = batch.failed;
  let skippedCount = batch.skippedCount;
  let reusedCount = batch.reusedCount;
  let mergedRunnable = batch.runnableSelectedCount;
  if (c587) {
    passed += c587.passed;
    failed += c587.failed;
    skippedCount += c587.skippedCount;
    reusedCount += c587.reusedCount;
    mergedRunnable += c587.runnableSelectedCount;
  } else {
    console.log(`失敗 C587（獨立正常優先權階段未完成，結束碼 ${p2Rc}）`);
    failed += 1;
    mergedRunnable += 1;
  }
  console.log(`總結：通過 ${passed}、失敗 ${failed}、略過 ${skippedCount}（${batch.summaryLabel}）`);
  console.log(`應跑：${mergedRunnable}`);
  const mergedRan = passed + failed;
  if (batch.hasResume) {
    console.log(`續跑：沿用 ${reusedCount}、實跑 ${mergedRan}`);
  }
  if (batch.resumePlanOut) {
    const reusedEntries = [...(batch.reusedEntries ?? []), ...(c587?.reusedEntries ?? [])]
      .sort((a, b) => compareId(a.id, b.id));
    const fallbackReason = batch.batchDefaultRerunReason || '未完成（沒跑或被中斷）';
    const rawC587Rerun = c587
      ? (c587.rerunEntries ?? []).map(e => (
          batch.batchDefaultRerunReason && !c587.invalidatedReason && e.reason === '未完成（沒跑或被中斷）'
            ? { ...e, reason: batch.batchDefaultRerunReason }
            : e
        ))
      : [{ id: 'C587', reason: fallbackReason }];
    const rerunEntries = [...(batch.rerunEntries ?? []), ...rawC587Rerun]
      .sort((a, b) => compareId(a.id, b.id));
    const planPayload = {
      mode: batch.resumeMode,
      headerSha: c587?.headerSha || batch.headerSha,
      canWrite: Boolean(batch.canWrite && (c587 ? c587.canWrite : false)),
      selectedCount: batch.selectedCount,
      runnableSelectedCount: mergedRunnable,
      reusedCount,
      ranCount: mergedRan,
      passed,
      failed,
      skippedCount,
      allReused: mergedRan === 0 && failed === 0 && reusedCount > 0 && reusedCount === mergedRunnable,
      reusedEntries,
      rerunEntries,
      compareDetails: batch.compareDetails,
      invalidatedReason: batch.invalidatedReason || c587?.invalidatedReason || '',
      pmsetDisabledReason: batch.pmsetDisabledReason || c587?.pmsetDisabledReason || '',
    };
    mkdirSync(path.dirname(path.resolve(batch.resumePlanOut)), { recursive: true, mode: 0o700 });
    writeFileSync(path.resolve(batch.resumePlanOut), JSON.stringify(planPayload, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });
  }
  const histFile = c587?.historyFile || batch.historyFile;
  if (histFile) {
    try {
      const recentRuns = parseRecentRuns();
      const attention = formatAttention(await readHistory(histFile), recentRuns);
      if (attention) console.log(attention);
    } catch (error) { console.error(`考卷穩定度摘要未完成：${error.message}`); }
  }
  const exitCode = failed ? 1 : (p1Rc !== 0 ? p1Rc : (p2Rc !== 0 ? p2Rc : 0));
  process.exit(exitCode);
}

const splitRole = process.env.CODENV_EXAM_SPLIT_ROLE || '';
const splitOutPath = process.env.CODENV_EXAM_SPLIT_OUT || '';
const splitStartedAt = process.env.CODENV_EXAM_SPLIT_STARTED_AT || '';
const splitRunId = process.env.CODENV_EXAM_SPLIT_RUN_ID || '';
// 讀取後立即自 process.env 移除內部拆分變數，避免子考卷（如 C586／C540 內層再呼叫 run.mjs）誤繼承外層拆分狀態
delete process.env.CODENV_EXAM_SPLIT_ROLE;
delete process.env.CODENV_EXAM_SPLIT_OUT;
delete process.env.CODENV_EXAM_SPLIT_STARTED_AT;
delete process.env.CODENV_EXAM_SPLIT_RUN_ID;
if (splitRole !== '' && splitRole !== 'batch' && splitRole !== 'c587') {
  console.error(`錯誤：未知的 CODENV_EXAM_SPLIT_ROLE：${splitRole}`);
  process.exit(2);
}
let mode = 'dev', modeGiven = false, requiredSource, idsSource, onlyId;
let resumeDir, resumePmsetFile, resumePlanOut, resumeVersion = '';
const regressions = [
  ['R01', '既有數學測試', process.execPath, 'test-math.mjs'],
  ['R02', '既有繪圖測試', process.execPath, 'test-plot.mjs'],
  ['R03', '既有引用測試', process.execPath, 'quote-test.js'],
  ['R04', '既有離線續跑測試（僅暫存 fixture repo）', '/bin/bash', 'test-resume.sh'],
  ['R05', '記憶容量檢查（唯讀、暫存假資料）', '/usr/bin/python3', 'test-memory-check.py'],
  ['R06', '對話全文搜尋（暫存資料夾與假紀錄）', '/usr/bin/python3', 'test-search.py'],
  ['R07', 'Pre-commit hook（獨立暫存 Git repo）', '/bin/bash', 'test-precommit.sh'],
].map(([id, name, bin, file]) => ({ id, name, args: [bin, path.join(root, 'scripts', file)] }));
let selected, required, jobs;
try {
  const args = process.argv.slice(2);
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--require' && requiredSource === undefined) {
      requiredSource = args[++i];
      if (!requiredSource || requiredSource.startsWith('--')) throw Error('--require 缺少清單檔或 all');
    } else if (args[i] === '--ids' && idsSource === undefined) {
      idsSource = args[++i];
      if (!idsSource || idsSource.startsWith('--')) throw Error('--ids 缺少案例 ID 清單檔');
    } else if (args[i] === '--only' && onlyId === undefined) {
      onlyId = args[++i];
      if (!onlyId || onlyId.startsWith('--')) throw Error('--only 缺少案例 ID');
    } else if (args[i] === '--resume-dir' && resumeDir === undefined) {
      resumeDir = args[++i];
      if (!resumeDir || resumeDir.startsWith('--')) throw Error('--resume-dir 缺少目錄路徑');
    } else if (args[i] === '--resume-pmset-file' && resumePmsetFile === undefined) {
      resumePmsetFile = args[++i];
      if (!resumePmsetFile || resumePmsetFile.startsWith('--')) throw Error('--resume-pmset-file 缺少路徑');
    } else if (args[i] === '--resume-plan-out' && resumePlanOut === undefined) {
      resumePlanOut = args[++i];
      if (!resumePlanOut || resumePlanOut.startsWith('--')) throw Error('--resume-plan-out 缺少路徑');
    } else if (args[i] === '--resume-version' && !resumeVersion) {
      resumeVersion = args[++i];
      if (!resumeVersion || resumeVersion.startsWith('--')) throw Error('--resume-version 缺少版本號');
    } else if (['dev', 'holdout', 'all'].includes(args[i]) && !modeGiven) {
      mode = args[i]; modeGiven = true;
    } else throw Error(`無效或重複的參數：${args[i]}`);
  }
  const catalog = [...cases('all'), ...regressions];
  required = new Set(requiredSource === 'all' ? catalog.map(c => c.id) :
    requiredSource === undefined ? [] : readFileSync(requiredSource, 'utf8').split(/\r?\n/)
      .map(line => line.split('#')[0].trim()).filter(Boolean));
  if (requiredSource !== undefined && !required.size) throw Error('必跑清單不可為空');
  const known = new Set(catalog.map(c => c.id));
  const unknown = [...required].filter(id => !known.has(id));
  if (unknown.length) throw Error(`必跑清單有未知案例：${unknown.join('、')}`);
  if (onlyId && !known.has(onlyId)) throw Error(`單題執行有未知案例：${onlyId}`);
  if (onlyId && requiredSource !== undefined) throw Error('--only 不可和 --require 同時使用');
  const ids = new Set(idsSource === undefined ? [] : readFileSync(idsSource, 'utf8').split(/\r?\n/)
    .map(line => line.split('#')[0].trim()).filter(Boolean));
  const unknownIds = [...ids].filter(id => !known.has(id));
  if (unknownIds.length) throw Error(`指定題目清單有未知案例：${unknownIds.join('、')}`);
  if (idsSource !== undefined && !ids.size) throw Error('指定題目清單不可為空');
  if (onlyId && idsSource !== undefined) throw Error('--only 不可和 --ids 同時使用');
  const rawSelected = onlyId ? catalog.filter(c => c.id === onlyId) : idsSource !== undefined ?
    catalog.filter(c => ids.has(c.id) || required.has(c.id)) :
    catalog.filter(c => mode === 'all' || c.group === mode || required.has(c.id));
  if (onlyId || idsSource !== undefined) {
    const seenIds = new Set();
    selected = rawSelected.filter(c => !seenIds.has(c.id) && seenIds.add(c.id));
  } else {
    selected = rawSelected;
  }
  const rawJobs = process.env.EXAM_JOBS ?? '4';
  if (!/^[1-9]\d*$/.test(rawJobs) || Number(rawJobs) > 64) throw Error('EXAM_JOBS 要是 1 到 64 的整數');
  jobs = Number(rawJobs);
} catch (error) {
  console.error(`錯誤：${error.message}\n${usage}`); process.exit(2);
}

selected.sort((a, b) => compareId(a.id, b.id));

if (process.env.CODENV_EXAM_INSPECT_SELECTION === '1') {
  const hasC587 = selected.some(c => c.id === 'C587') ? 1 : 0;
  const otherCount = selected.filter(c => c.id !== 'C587').length;
  console.log(`${hasC587} ${otherCount} ${selected.length}`);
  process.exit(0);
}

const activeSelected = splitRole === 'batch'
  ? selected.filter(c => c.id !== 'C587')
  : splitRole === 'c587'
    ? selected.filter(c => c.id === 'C587')
    : selected;

function skipped(c, reason) {
  const mandatory = required.has(c.id);
  return { c, kind: mandatory ? 'fail' : 'skip', seconds: 0, output: `${mandatory ? '失敗' : '略過'} ${c.id} ${c.name}（${mandatory ? '必跑案例被略過：' : ''}${reason}）` };
}

async function hashTestApp(appPath) {
  if (!appPath) return null;
  const files = [];
  async function collect(absolute, relative) {
    const info = await lstat(absolute);
    if (info.isSymbolicLink()) files.push({ absolute, relative, type: 'link' });
    else if (info.isDirectory()) {
      const children = (await readdir(absolute)).sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
      for (const child of children) await collect(path.join(absolute, child), path.posix.join(relative, child));
    } else if (info.isFile()) files.push({ absolute, relative, type: 'file' });
  }
  try {
    const base = await realpath(path.resolve(appPath));
    await collect(base, '.');
    files.sort((a, b) => a.relative < b.relative ? -1 : a.relative > b.relative ? 1 : 0);
    const hash = createHash('sha256');
    for (const file of files) {
      hash.update(`${file.type}\0${file.relative}\0`);
      if (file.type === 'link') hash.update(await readlink(file.absolute));
      else for await (const chunk of createReadStream(file.absolute)) hash.update(chunk);
      hash.update('\0');
    }
    return hash.digest('hex');
  } catch { return null; }
}

function currentCommit() {
  try { return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); }
  catch { return null; }
}

function isInside(directory, candidate) {
  const relative = path.relative(directory, candidate);
  return relative === '' || (relative !== '..' && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative));
}

async function appendHistory(rows) {
  const file = historyPath();
  if (isInside(root, file)) throw new Error('紀錄路徑不可放在 repo 內');
  await mkdir(path.dirname(file), { recursive: true, mode: 0o700 });
  const canonicalRoot = await realpath(root);
  const canonicalFile = path.join(await realpath(path.dirname(file)), path.basename(file));
  if (isInside(canonicalRoot, canonicalFile)) throw new Error('紀錄路徑解析後位於 repo 內');
  try { if ((await lstat(file)).isSymbolicLink()) throw new Error('紀錄檔不可是 symbolic link'); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  await appendFile(file, rows.map(row => JSON.stringify(row)).join('\n') + '\n', { encoding: 'utf8', mode: 0o600 });
  return file;
}

const runStartedAt = splitStartedAt || new Date().toISOString();
const runId = splitRunId || `${runStartedAt}-${process.pid}`;
const gitCommit = currentCommit();
const testAppHash = await hashTestApp(process.env.EXAM_APP);

// ---------- 斷點續跑初始化（僅在帶 --resume-dir 時啟用；fail-closed） ----------
let resumeCanWrite = false;
let activeHeaderSha = '';
let resumeCompareDetails = null;
let resumeInvalidatedReason = '';
let resumePmsetDisabledReason = '';
let batchDefaultRerunReason = '';
const reusedMap = new Map(); // id -> row
const rerunReasonMap = new Map(); // id -> reason
const resumeMode = process.env.CODENV_RELEASE_FULL === '1' ? 'full' : 'fast';

if (resumeDir) {
  resumeDir = path.resolve(resumeDir);
  const now = Date.now() / 1000;
  const appFp = computeAppFingerprint({ appPath: process.env.EXAM_APP || '', repoRoot: root });
  const examFp = computeExamFingerprint({
    repoRoot: root,
    fakeAgyBin: process.env.CODENV_TEST_AGY_BIN || '',
    mode: resumeMode,
  });
  const selFp = onlyId
    ? null
    : computeSelectionFingerprint({
        requiredPath: requiredSource,
        requiredIds: [...required],
        selectedIds: selected.map(c => c.id),
      });
  const osFp = computeOsBuild();

  const fpErrors = [];
  if (!appFp.ok) fpErrors.push(appFp.error);
  if (!examFp.ok) fpErrors.push(examFp.error);
  if (!onlyId && !selFp.ok) fpErrors.push(selFp.error);
  if (!osFp.ok) fpErrors.push(osFp.error);

  if (fpErrors.length) {
    resumeInvalidatedReason = `指紋無法確認（${fpErrors.join('；')}）`;
    batchDefaultRerunReason = `指紋作廢（${resumeInvalidatedReason}）`;
    console.error(`警告：${resumeInvalidatedReason}，本輪停用續跑讀寫。`);
    for (const c of activeSelected) rerunReasonMap.set(c.id, batchDefaultRerunReason);
  } else {
    const pmsetSnap = capturePmsetSnapshot(root, {
      pmsetLogOverride: resumePmsetFile !== undefined
        ? resumePmsetFile
        : process.env.CODENV_RELEASE_PMSET_LOG,
    });
    if (!pmsetSnap.ok) {
      resumePmsetDisabledReason = pmsetSnap.error;
      console.error(`警告：開跑前 pmset 檢查失敗（${pmsetSnap.error}），本輪停用續跑讀寫（視為全新重跑）。`);
      for (const c of selected) rerunReasonMap.set(c.id, '未完成（沒跑或被中斷）');
    } else {
      try {
        const stored = readHeader(resumeDir);
        if (onlyId) {
          // A.3：單題 --only 重跑不重算選題指紋，只驗 App／考卷／macOS／24 小時，也不因選題變小而作廢
          if (stored.ok) {
            const cmp = compareCacheValidity({
              storedHeader: stored.header,
              storedHeaderSha: stored.headerSha,
              currentApp: appFp,
              currentExam: examFp,
              currentSelection: null,
              currentOsBuild: osFp,
              resumeDir,
              checkSelection: false,
              now,
            });
            resumeCompareDetails = cmp.details;
            if (cmp.valid) {
              ensureTrailingNewline(resumeDir);
              activeHeaderSha = stored.headerSha;
              resumeCanWrite = true;
            } else {
              resumeInvalidatedReason = cmp.details.mismatches.join('、');
              console.error(`警告：單題重跑續跑存檔不符（${resumeInvalidatedReason}），本題結果不寫入舊存檔。`);
            }
          }
          for (const c of selected) rerunReasonMap.set(c.id, '失敗');
        } else if (stored.ok) {
          const cmp = compareCacheValidity({
            storedHeader: stored.header,
            storedHeaderSha: stored.headerSha,
            currentApp: appFp,
            currentExam: examFp,
            currentSelection: selFp,
            currentOsBuild: osFp,
            resumeDir,
            checkSelection: true,
            now,
          });
          resumeCompareDetails = cmp.details;
          if (cmp.valid) {
            const latestById = cmp.details.results.latestById;
            const passQueries = [];
            for (const c of activeSelected) {
              const row = latestById.get(c.id);
              if (row && row.status === 'pass') {
                passQueries.push({ id: c.id, start: row.start, end: row.end });
              }
            }
            const sleepEval = evaluateSleepBatch(root, pmsetSnap.file, passQueries);
            if (!sleepEval.ok || sleepEval.hasCoverageError) {
              resumePmsetDisabledReason = sleepEval.error || sleepEval.firstError || 'pmset 紀錄未涵蓋存檔題目區間';
              console.error(`警告：${resumePmsetDisabledReason}，本輪停用續跑讀寫（全不沿用）。`);
              batchDefaultRerunReason = '睡眠作廢';
              for (const c of activeSelected) rerunReasonMap.set(c.id, '睡眠作廢');
            } else {
              ensureTrailingNewline(resumeDir);
              activeHeaderSha = stored.headerSha;
              resumeCanWrite = true;
              for (const c of activeSelected) {
                const row = latestById.get(c.id);
                if (!row) {
                  rerunReasonMap.set(c.id, '未完成（沒跑或被中斷）');
                } else if (row.status === 'fail') {
                  rerunReasonMap.set(c.id, '失敗');
                } else {
                  const s = sleepEval.results.get(c.id);
                  if (s && s.status === 'AWAKE') {
                    reusedMap.set(c.id, row);
                  } else {
                    rerunReasonMap.set(c.id, '睡眠作廢');
                  }
                }
              }
            }
          } else {
            resumeInvalidatedReason = cmp.details.mismatches.join('、');
            const isExpiryOnly = cmp.details.mismatches.length === 1 && cmp.details.mismatches[0].includes('過期');
            const reasonLabel = isExpiryOnly ? '過期' : `指紋作廢（${resumeInvalidatedReason}）`;
            batchDefaultRerunReason = reasonLabel;
            console.log(`存檔作廢：${resumeInvalidatedReason}`);
            invalidateResumeCache(resumeDir, { keepBuild: true });
            const newHeader = {
              schemaVersion: 1,
              version: resumeVersion || path.basename(resumeDir),
              mode: resumeMode,
              createdAt: Math.floor(now),
              osBuild: osFp.osBuild,
              headTree: appFp.headTree,
              appHash: appFp.appHash,
              examHash: examFp.examHash,
              selectionHash: selFp.selectionHash,
              selectedIds: selFp.selectedIds,
              requiredIds: [...required].sort(compareId),
            };
            const written = writeHeaderAtomic(resumeDir, newHeader);
            activeHeaderSha = written.headerSha;
            resumeCanWrite = true;
            for (const c of activeSelected) rerunReasonMap.set(c.id, reasonLabel);
          }
        } else {
          if (!stored.missing) {
            resumeInvalidatedReason = stored.error;
            console.log(`存檔作廢：${resumeInvalidatedReason}`);
          }
          invalidateResumeCache(resumeDir, { keepBuild: true });
          const newHeader = {
            schemaVersion: 1,
            version: resumeVersion || path.basename(resumeDir),
            mode: resumeMode,
            createdAt: Math.floor(now),
            osBuild: osFp.osBuild,
            headTree: appFp.headTree,
            appHash: appFp.appHash,
            examHash: examFp.examHash,
            selectionHash: selFp.selectionHash,
            selectedIds: selFp.selectedIds,
            requiredIds: [...required].sort(compareId),
          };
          const written = writeHeaderAtomic(resumeDir, newHeader);
          activeHeaderSha = written.headerSha;
          resumeCanWrite = true;
          const reasonLabel = stored.missing ? '未完成（沒跑或被中斷）' : `指紋作廢（${stored.error}）`;
          batchDefaultRerunReason = reasonLabel;
          for (const c of activeSelected) rerunReasonMap.set(c.id, reasonLabel);
        }
      } finally {
        if (pmsetSnap.owned && pmsetSnap.file) rmSync(pmsetSnap.file, { force: true });
      }
    }
  }
}

async function check(c, args) {
  const timeout = c.timeout ?? (c.id === 'C17' ? 240000 : c.id === 'R04' || c.runner === 'native.sh' ? 120000 : c.runner === 'export-guard.sh' ? 180000 : 45000);
  const startEpoch = Math.floor(Date.now() / 1000);
  const started = process.hrtime.bigint();
  const r = await run(args, timeout);
  const seconds = Number((Number(process.hrtime.bigint() - started) / 1e9).toFixed(3));
  const endEpoch = Math.max(startEpoch, Math.floor(Date.now() / 1000));
  const kind = r.code === 0 ? 'pass' : 'fail';
  if (resumeCanWrite && resumeDir && activeHeaderSha) {
    // 單一主行程同步 O_APPEND + fsync 落盤，避免 EXAM_JOBS>1 交錯與 kill -9 殘留未完成題
    appendResultAtomic(resumeDir, {
      id: c.id,
      status: kind,
      start: startEpoch,
      end: endEpoch,
      headerSha: activeHeaderSha,
      runId,
    });
  }
  return {
    c,
    kind,
    seconds,
    startEpoch,
    endEpoch,
    output: `${kind === 'pass' ? '通過' : '失敗'} ${c.id} ${c.name}${r.output.trim() ? '\n' + r.output.trim().split('\n').map(line => '  ' + line).join('\n') : ''}`,
  };
}

const ready = [], results = new Map();
for (const c of activeSelected) {
  if (reusedMap.has(c.id)) {
    const row = reusedMap.get(c.id);
    results.set(c.id, {
      c,
      kind: 'reused',
      seconds: 0,
      row,
      output: `沿用 ${c.id} ${c.name}（原始通過時間 ${formatEpochIso(row.end)}）`,
    });
    continue;
  }
  if (c.pending) { results.set(c.id, skipped(c, '需要原生 App，測試尚未實作')); continue; }
  // C 類原生案例：要先做一個測試用 App（EXAM_APP=<路徑>）；會在背景開測試版（open -g、暫存資料夾）
  if (c.runner === 'native.sh' && !process.env.EXAM_APP) { results.set(c.id, skipped(c, '要開原生測試版，設 EXAM_APP=<測試用 codenv.app> 才跑')); continue; }
  // 網頁題要開無頭 Edge：Edge 每次啟動都會叫它自己的更新程式，11/5 讓使用者畫面跳出「EdgeUpdater.app 已損毀」。
  // 預設不跑，EXAM_BROWSER=1 才跑（之後改成用 WKWebView 跑，跟 codenv 同一個引擎）
  if (c.runner === 'browser.mjs' && process.env.EXAM_BROWSER !== '1') { results.set(c.id, skipped(c, '要開瀏覽器，EXAM_BROWSER=1 才跑')); continue; }
  ready.push(c);
}

async function runPool(items) {
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(jobs, items.length) }, async () => {
    while (next < items.length) {
      const c = items[next++];
      results.set(c.id, await check(c, c.args || command(c)));
    }
  }));
}

// EXAM_IGNORE_SERIAL=1 只給「重驗 serial 標記」用：serial 題也進並行池，印出警告。正式出版（release.sh）一律不吃這個開關。
const ignoreSerial = process.env.EXAM_IGNORE_SERIAL === '1';
if (ignoreSerial) console.log('警告：EXAM_IGNORE_SERIAL=1，serial 題一併並行（僅供重驗 serial 標記，不是正式考卷）');
await runPool(ignoreSerial ? ready : ready.filter(c => !c.serial));
for (const c of (ignoreSerial ? [] : ready.filter(c => c.serial)).sort((a, b) => compareId(a.id, b.id))) {
  results.set(c.id, await check(c, c.args || command(c)));
}

let passed = 0, failed = 0, skippedCount = 0, reusedCount = 0;
for (const c of activeSelected) {
  const result = results.get(c.id);
  console.log(result.output);
  if (result.kind === 'pass') passed++;
  else if (result.kind === 'fail') failed++;
  else if (result.kind === 'reused') reusedCount++;
  else skippedCount++;
}
// 縱深防禦：合併沿用＋實跑檢查每個必跑 id 都必須有一筆有效通過，缺或略過＝失敗
for (const reqId of required) {
  if (splitRole === 'batch' && reqId === 'C587') continue;
  if (splitRole === 'c587' && reqId !== 'C587') continue;
  const res = results.get(reqId);
  if (!res || (res.kind !== 'pass' && res.kind !== 'reused')) {
    if (!res || res.kind !== 'fail') {
      console.log(`失敗 ${reqId}（必跑案例未通過且無有效沿用）`);
      failed++;
    }
  }
}

const runnableSelectedCount = activeSelected.length - skippedCount;

if (splitRole) {
  const splitOut = splitOutPath;
  if (!splitOut) {
    console.error('錯誤：缺少 CODENV_EXAM_SPLIT_OUT');
    process.exit(2);
  }
  const splitHistoryRows = activeSelected
    .filter(c => results.get(c.id)?.kind !== 'reused')
    .map(c => {
      const result = results.get(c.id);
      return {
        schemaVersion: 1, runId, runStartedAt, caseId: c.id, caseName: c.name,
        status: result.kind === 'pass' ? 'pass' : result.kind === 'fail' ? 'fail' : 'skip',
        seconds: result.seconds, testAppHash, gitCommit, examJobs: jobs,
      };
    });
  let writtenHistoryFile = null;
  if (splitHistoryRows.length) {
    try { writtenHistoryFile = await appendHistory(splitHistoryRows); }
    catch (error) { console.error(`考卷歷史紀錄未寫入：${error.message}`); }
  }
  const splitPayload = {
    role: splitRole,
    passed,
    failed,
    skippedCount,
    reusedCount,
    runnableSelectedCount,
    selectedCount: selected.length,
    summaryLabel: `${onlyId ? `單題 ${onlyId}` : mode}${requiredSource === undefined ? '' : `；必跑 ${required.size} 題`}`,
    hasResume: Boolean(resumeDir),
    resumePlanOut: resumePlanOut || '',
    resumeMode,
    headerSha: activeHeaderSha,
    canWrite: resumeCanWrite,
    reusedEntries: activeSelected
      .filter(c => results.get(c.id)?.kind === 'reused')
      .map(c => {
        const row = results.get(c.id).row;
        return { id: c.id, start: row.start, end: row.end, headerSha: row.headerSha };
      }),
    rerunEntries: activeSelected
      .filter(c => results.get(c.id)?.kind !== 'reused' && results.get(c.id)?.kind !== 'skip')
      .map(c => ({ id: c.id, reason: rerunReasonMap.get(c.id) || batchDefaultRerunReason || '未完成（沒跑或被中斷）' })),
    compareDetails: resumeCompareDetails,
    invalidatedReason: resumeInvalidatedReason,
    pmsetDisabledReason: resumePmsetDisabledReason,
    batchDefaultRerunReason,
    historyFile: writtenHistoryFile,
  };
  mkdirSync(path.dirname(path.resolve(splitOut)), { recursive: true, mode: 0o700 });
  writeFileSync(path.resolve(splitOut), JSON.stringify(splitPayload, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });
  process.exit(failed ? 1 : 0);
}

console.log(`總結：通過 ${passed}、失敗 ${failed}、略過 ${skippedCount}（${onlyId ? `單題 ${onlyId}` : mode}${requiredSource === undefined ? '' : `；必跑 ${required.size} 題`}）`);
console.log(`應跑：${runnableSelectedCount}`);
const ranCount = passed + failed;
if (resumeDir) {
  console.log(`續跑：沿用 ${reusedCount}、實跑 ${ranCount}`);
}

if (resumePlanOut) {
  const reusedEntries = activeSelected
    .filter(c => results.get(c.id)?.kind === 'reused')
    .map(c => {
      const row = results.get(c.id).row;
      return { id: c.id, start: row.start, end: row.end, headerSha: row.headerSha };
    });
  const rerunEntries = activeSelected
    .filter(c => results.get(c.id)?.kind !== 'reused' && results.get(c.id)?.kind !== 'skip')
    .map(c => ({ id: c.id, reason: rerunReasonMap.get(c.id) || '未完成（沒跑或被中斷）' }));
  const planPayload = {
    mode: resumeMode,
    headerSha: activeHeaderSha,
    canWrite: resumeCanWrite,
    selectedCount: selected.length,
    runnableSelectedCount,
    reusedCount,
    ranCount,
    passed,
    failed,
    skippedCount,
    allReused: ranCount === 0 && failed === 0 && reusedCount > 0 && reusedCount === runnableSelectedCount,
    reusedEntries,
    rerunEntries,
    compareDetails: resumeCompareDetails,
    invalidatedReason: resumeInvalidatedReason,
    pmsetDisabledReason: resumePmsetDisabledReason,
  };
  mkdirSync(path.dirname(path.resolve(resumePlanOut)), { recursive: true, mode: 0o700 });
  writeFileSync(path.resolve(resumePlanOut), JSON.stringify(planPayload, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });
}

const historyRows = activeSelected
  .filter(c => results.get(c.id)?.kind !== 'reused')
  .map(c => {
    const result = results.get(c.id);
    return {
      schemaVersion: 1, runId, runStartedAt, caseId: c.id, caseName: c.name,
      status: result.kind === 'pass' ? 'pass' : result.kind === 'fail' ? 'fail' : 'skip',
      seconds: result.seconds, testAppHash, gitCommit, examJobs: jobs,
    };
  });
if (historyRows.length) {
  try {
    const file = await appendHistory(historyRows);
    try {
      const recentRuns = parseRecentRuns();
      const attention = formatAttention(await readHistory(file), recentRuns);
      if (attention) console.log(attention);
    } catch (error) { console.error(`考卷穩定度摘要未完成：${error.message}`); }
  } catch (error) { console.error(`考卷歷史紀錄未寫入：${error.message}`); }
}
process.exitCode = failed ? 1 : 0;
