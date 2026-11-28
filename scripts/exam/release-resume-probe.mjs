#!/usr/bin/env node
/**
 * C540 / C541 / C542 / C543：考卷／出版斷點續跑離線全套驗收探針（純邏輯＋假考卷＋假 pmset＋隔離暫存 repo）。
 * 絕不碰正式 ~/Library/Caches/codenv-release-resume、~/.claude、正式 Preferences、正式考卷歷史或遠端 repo。
 *
 * 用法：node scripts/exam/release-resume-probe.mjs <C540|C541|C542|C543|all> [repoRoot]
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const DEFAULT_ROOT = path.resolve(fileURLToPath(new URL('../..', import.meta.url)));
const MODE = process.argv[2] || 'all';
const REPO_ROOT = path.resolve(process.argv[3] || DEFAULT_ROOT);
const TMP_PARENT = '/private/tmp';

function fmtPmsetTime(epochSec) {
  // 轉成 UTC +0000，避免本地時區夏令時間邊界問題；release-sleep.py 支援任意 [+-]HHMM offset
  const d = new Date(epochSec * 1000);
  const pad = n => String(n).padStart(2, '0');
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())} +0000`;
}

function makeAwakePmset(nowSec) {
  return [
    `${fmtPmsetTime(nowSec - 7200)} Sleep Entering Sleep state due to 'Idle Sleep'`,
    `${fmtPmsetTime(nowSec - 7100)} Wake Wake from Deep Idle [CDNVA]`,
    `${fmtPmsetTime(nowSec - 3600)} Summary- [System: No Assertions] Using AC`,
  ].join('\n') + '\n';
}

function sh(cmd, args, { cwd, env, allowFail = false, input } = {}) {
  const res = spawnSync(cmd, args, {
    cwd,
    env,
    input,
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
    maxBuffer: 16 * 1024 * 1024,
  });
  const code = res.status ?? 1;
  const stdout = res.stdout ? String(res.stdout) : '';
  const stderr = res.stderr ? String(res.stderr) : '';
  if (res.error || (code !== 0 && !allowFail)) {
    throw new Error(`指令失敗（code=${code}${res.error ? `，err=${res.error.message}` : ''}）：${cmd} ${args.join(' ')}\nSTDOUT:\n${stdout}\nSTDERR:\n${stderr}`);
  }
  return { code, stdout, stderr, output: stdout + stderr };
}

function shAsync(cmd, args, { cwd, env, allowFail = false } = {}) {
  return new Promise((resolve, reject) => {
    const p = spawn(cmd, args, { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    p.stdout.on('data', d => { stdout += d; });
    p.stderr.on('data', d => { stderr += d; });
    p.on('error', err => reject(err));
    p.once('close', rawCode => {
      const code = rawCode ?? 1;
      if (code !== 0 && !allowFail) {
        reject(new Error(`指令失敗（code=${code}）：${cmd} ${args.join(' ')}\nSTDOUT:\n${stdout}\nSTDERR:\n${stderr}`));
        return;
      }
      resolve({ code, stdout, stderr, output: stdout + stderr });
    });
  });
}

async function runPoolConcurrent(tasks, concurrency = 4) {
  let idx = 0;
  await Promise.all(
    Array.from({ length: Math.min(concurrency, tasks.length) }, async () => {
      while (idx < tasks.length) {
        const task = tasks[idx++];
        await task();
      }
    }),
  );
}

function writeExec(filePath, content) {
  mkdirSync(path.dirname(filePath), { recursive: true });
  writeFileSync(filePath, content, { encoding: 'utf8', mode: 0o755 });
  chmodSync(filePath, 0o755);
}

/**
 * 建立完全隔離的暫存 fixture git repo（附帶真實 release.sh、exam.sh、run.mjs、resume.mjs、
 * release-sleep.py、release-select.mjs、release-resume.sh、prefs-sweep 與 5 題小型假考卷 T01～T05）。
 */
function createFixture(label, { customCases } = {}) {
  const base = mkdtempSync(path.join(TMP_PARENT, `codenv-resume-probe-${label}-`));
  const repo = path.join(base, 'repo');
  const bare = path.join(base, 'origin.git');
  const fakeHome = path.join(base, 'home');
  const fakeBin = path.join(base, 'bin');
  const prefsDir = path.join(base, 'prefs');
  const resumeRoot = path.join(base, 'resume-cache');
  const historyFile = path.join(base, 'exam-history.jsonl');
  const controlDir = path.join(base, 'control');
  const logsDir = path.join(base, 'logs');
  const fakeAgy = path.join(base, 'fake-agy-noop');
  const pmsetAwakeFile = path.join(base, 'pmset-awake.log');

  for (const d of [repo, fakeHome, fakeBin, prefsDir, resumeRoot, controlDir, logsDir]) {
    mkdirSync(d, { recursive: true, mode: 0o700 });
  }
  writeExec(fakeAgy, '#!/bin/sh\nexit 0\n');
  writeFileSync(pmsetAwakeFile, makeAwakePmset(Math.floor(Date.now() / 1000)), 'utf8');

  // 假 gh 與假 hdiutil（不連網、不建真 DMG，只記錄呼叫並可由 controlDir 控制成敗）
  writeExec(path.join(fakeBin, 'gh'), `#!/bin/bash
set -eu
printf 'gh %s\\n' "$*" >> "${logsDir}/gh.log"
if [ "$1" = release ] && [ "$2" = view ]; then
  exit 1
fi
if [ "$1" = release ] && [ "$2" = create ]; then
  # 記錄 --notes 內容以驗證續跑紀錄未進公開 Release 內文
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--notes" ]; then
      printf '%s\\n' "$a" > "${logsDir}/gh-notes.txt"
    fi
    prev="$a"
  done
  if [ -f "${controlDir}/fail-gh" ]; then
    rm -f "${controlDir}/fail-gh"
    exit 1
  fi
fi
exit 0
`);
  writeExec(path.join(fakeBin, 'hdiutil'), `#!/bin/bash
set -eu
printf 'hdiutil %s\\n' "$*" >> "${logsDir}/hdiutil.log"
if [ -f "${controlDir}/fail-dmg" ]; then
  rm -f "${controlDir}/fail-dmg"
  exit 1
fi
for last; do :; done
mkdir -p "$(dirname "$last")"
printf 'fake-dmg\\n' > "$last"
exit 0
`);
  // 假 heavy-lock（避免測試受外部排隊影響，同時保留直接執行語意）
  writeExec(path.join(fakeBin, 'heavy-lock'), `#!/bin/bash
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--" ]; then shift; exec "$@"; fi
  shift
done
exit 2
`);

  const baseGitEnv = {
    PATH: `${fakeBin}:${process.env.PATH}`,
    HOME: fakeHome,
    TMPDIR: base,
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_TERMINAL_PROMPT: '0',
    PYTHONDONTWRITEBYTECODE: '1',
  };

  sh('git', ['init', '-q', '--bare', '-b', 'main', bare], { env: baseGitEnv });
  sh('git', ['init', '-q', '-b', 'main', repo], { env: baseGitEnv });
  sh('git', ['config', 'user.name', 'resume-test'], { cwd: repo, env: baseGitEnv });
  sh('git', ['config', 'user.email', 'resume-test@example.invalid'], { cwd: repo, env: baseGitEnv });
  sh('git', ['config', 'commit.gpgsign', 'false'], { cwd: repo, env: baseGitEnv });
  sh('git', ['config', 'tag.gpgsign', 'false'], { cwd: repo, env: baseGitEnv });
  sh('git', ['remote', 'add', 'origin', bare], { cwd: repo, env: baseGitEnv });

  // 複製真實生產腳本進 fixture repo
  mkdirSync(path.join(repo, 'scripts', 'exam', 'dev'), { recursive: true });
  mkdirSync(path.join(repo, 'scripts', 'exam', 'holdout'), { recursive: true });

  const copyPairs = [
    ['release.sh', 'release.sh'],
    ['scripts/exam.sh', 'scripts/exam.sh'],
    ['scripts/release-sleep.py', 'scripts/release-sleep.py'],
    ['scripts/release-resume.sh', 'scripts/release-resume.sh'],
    ['scripts/exam/run.mjs', 'scripts/exam/run.mjs'],
    ['scripts/exam/resume.mjs', 'scripts/exam/resume.mjs'],
    ['scripts/exam/resume-lock.py', 'scripts/exam/resume-lock.py'],
    ['scripts/exam/common.mjs', 'scripts/exam/common.mjs'],
    ['scripts/exam/report.mjs', 'scripts/exam/report.mjs'],
    ['scripts/exam/release-select.mjs', 'scripts/exam/release-select.mjs'],
    ['scripts/exam/prefs-sweep', 'scripts/exam/prefs-sweep'],
    ['scripts/exam/clean-test-defaults.py', 'scripts/exam/clean-test-defaults.py'],
  ];
  for (const [srcRel, dstRel] of copyPairs) {
    const src = path.join(REPO_ROOT, srcRel);
    const dst = path.join(repo, dstRel);
    copyFileSync(src, dst);
    chmodSync(dst, statSync(src).mode & 0o777);
  }

  // Info.plist 與程式原始檔（改一行程式即可觸發不同 tree 與不同編譯產物）
  writeFileSync(
    path.join(repo, 'Info.plist'),
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleShortVersionString</key><string>00.00.00</string>
<key>CFBundleVersion</key><string>00.00.00</string>
</dict></plist>
`,
    'utf8',
  );
  writeFileSync(path.join(repo, 'AppSource.txt'), 'version-line-1\n', 'utf8');

  // 快速真實型 build.sh 替身：依 AppSource.txt 與 Info.plist 產出含實體檔案、權限與 symlink 的 .app
  writeExec(path.join(repo, 'build.sh'), `#!/bin/bash
set -eu
: "\${APP:?}"
printf 'build %s\\n' "$APP" >> "${logsDir}/build.log"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/_CodeSignature"
cp Info.plist "$APP/Contents/Info.plist"
cp AppSource.txt "$APP/Contents/MacOS/Workbench"
chmod 755 "$APP/Contents/MacOS/Workbench"
printf 'sig-%s\\n' "$(cksum AppSource.txt | awk '{print $1}')" > "$APP/Contents/_CodeSignature/CodeResources"
ln -sf Info.plist "$APP/Contents/InfoLink"
exit 0
`);

  // 小型 5 題假考卷探針：受 controlDir 控制失敗、延遲、建立偏好 plist 汙染、與記錄執行次數
  writeExec(path.join(repo, 'scripts', 'exam', 'fake-probe.mjs'), `#!/usr/bin/env node
import { appendFileSync, existsSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import path from 'node:path';

const id = process.argv[2];
const control = process.env.PROBE_CONTROL_DIR;
const logFile = process.env.PROBE_RUN_LOG;
if (logFile) appendFileSync(logFile, id + '\\n');

// 觸發檔案：寫出正在執行標記，供 kill -9 測試精準卡在第 3 題
if (control) {
  const readyFile = path.join(control, 'started-' + id);
  writeFileSync(readyFile, String(process.pid));
  const waitMsFile = path.join(control, 'sleep-ms-' + id);
  if (existsSync(waitMsFile)) {
    const ms = Number(readFileSync(waitMsFile, 'utf8').trim() || '0');
    if (ms > 0) await new Promise(r => setTimeout(r, ms));
  }
  const blockFile = path.join(control, 'block-' + id);
  while (existsSync(blockFile)) {
    await new Promise(r => setTimeout(r, 30));
  }
  // 模擬測試汙染 prefs（建一個無法刪除或比開始數多的 plist：放到唯讀或用特殊時戳）
  const polluteFile = path.join(control, 'pollute-prefs-' + id);
  if (existsSync(polluteFile)) {
    const prefsDir = process.env.EXAM_PREFS_DIR;
    const p = path.join(prefsDir, 'com.local.aiworkbench.test.0123456789abcdef0123456789abcdef.plist');
    writeFileSync(p, 'polluted\\n');
    // 把 mtime 調早於 marker 讓 prefs-sweep 不刪它但數量增加（觸發 prefs-sweep 失敗！）
    const past = new Date(Date.now() - 60000);
    const { utimesSync } = await import('node:fs');
    utimesSync(p, past, past);
  }
  const failOnce = path.join(control, 'fail-once-' + id);
  if (existsSync(failOnce)) {
    unlinkSync(failOnce);
    console.error('模擬單次失敗：' + id);
    process.exit(1);
  }
  const failAlways = path.join(control, 'fail-' + id);
  if (existsSync(failAlways)) {
    console.error('模擬失敗：' + id);
    process.exit(1);
  }
}
console.log('假考卷通過：' + id);
`);

  const devCases = customCases || [
    { id: 'T01', name: '假題 1', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
    { id: 'T02', name: '假題 2', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
    { id: 'T03', name: '假題 3', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
    { id: 'T04', name: '假題 4', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
    { id: 'T05', name: '假題 5', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
  ];
  writeFileSync(path.join(repo, 'scripts', 'exam', 'dev', 'cases.json'), JSON.stringify(devCases, null, 2) + '\n', 'utf8');
  writeFileSync(path.join(repo, 'scripts', 'exam', 'holdout', 'cases.json'), '[]\n', 'utf8');
  writeFileSync(path.join(repo, 'scripts', 'exam', 'release-required.txt'), 'T01\nT02\n', 'utf8');
  writeFileSync(path.join(repo, 'scripts', 'exam', 'release-smoke.txt'), 'T03\nT04\nT05\n', 'utf8');
  writeFileSync(path.join(repo, 'scripts', 'exam', 'release-flaky.txt'), 'T03\n', 'utf8');
  writeFileSync(path.join(repo, 'scripts', 'exam', 'release-select-ignore.txt'), '', 'utf8');

  sh('git', ['add', '.'], { cwd: repo, env: baseGitEnv });
  sh('git', ['commit', '-qm', '初始測試版'], { cwd: repo, env: baseGitEnv });
  sh('git', ['tag', '-a', 'v00.00.00', '-m', 'base'], { cwd: repo, env: baseGitEnv });
  sh('git', ['push', '-q', 'origin', 'main', 'v00.00.00'], { cwd: repo, env: baseGitEnv });

  function makeEnv(extra = {}) {
    const e = {
      ...baseGitEnv,
      CODENV_TEST_AGY_BIN: fakeAgy,
      EXAM_HISTORY_FILE: historyFile,
      EXAM_PREFS_DIR: prefsDir,
      EXAM_JOBS: '1',
      CODENV_RELEASE_RESUME_DIR: resumeRoot,
      CODENV_RELEASE_PMSET_LOG: pmsetAwakeFile,
      CODENV_RELEASE_REPO: 'test/offline',
      INSTALL: '0',
      PROBE_CONTROL_DIR: controlDir,
      PROBE_RUN_LOG: path.join(logsDir, 'runs.log'),
      ...extra,
    };
    for (const [k, v] of Object.entries(e)) {
      if (v === undefined) delete e[k];
    }
    return e;
  }

  function clearRunLog() {
    rmSync(path.join(logsDir, 'runs.log'), { force: true });
    rmSync(path.join(logsDir, 'build.log'), { force: true });
  }
  function readRuns() {
    const f = path.join(logsDir, 'runs.log');
    return existsSync(f) ? readFileSync(f, 'utf8').trim().split('\n').filter(Boolean) : [];
  }
  function readBuilds() {
    const f = path.join(logsDir, 'build.log');
    return existsSync(f) ? readFileSync(f, 'utf8').trim().split('\n').filter(Boolean) : [];
  }
  function runRelease(ver = '00.99.01', extraEnv = {}, { allowFail = false } = {}) {
    return sh('bash', ['./release.sh', ver, '離線測試說明'], {
      cwd: repo,
      env: makeEnv(extraEnv),
      allowFail,
    });
  }
  function runReleaseAsync(ver = '00.99.01', extraEnv = {}, { allowFail = false } = {}) {
    return shAsync('bash', ['./release.sh', ver, '離線測試說明'], {
      cwd: repo,
      env: makeEnv(extraEnv),
      allowFail,
    });
  }

  return {
    base,
    repo,
    bare,
    fakeHome,
    fakeBin,
    prefsDir,
    resumeRoot,
    historyFile,
    controlDir,
    logsDir,
    fakeAgy,
    pmsetAwakeFile,
    baseGitEnv,
    makeEnv,
    clearRunLog,
    readRuns,
    readBuilds,
    runRelease,
    runReleaseAsync,
    cleanup() {
      rmSync(base, { recursive: true, force: true });
    },
  };
}

let passedCount = 0;
let failedCount = 0;
async function test(name, fn) {
  try {
    await fn();
    passedCount += 1;
    console.log(`通過：${name}`);
  } catch (err) {
    failedCount += 1;
    console.error(`失敗：${name}\n  ${err && err.stack ? err.stack : err}`);
  }
}

async function waitForFile(filePath, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(filePath)) return;
    await new Promise(r => setTimeout(r, 40));
  }
  throw new Error(`等待檔案逾時：${filePath}`);
}

async function runC540() {
  const tasks = [
    // 驗收 1：跑到第 3 題 kill -9 → 續跑：第 1、2 題沿用、第 3～5 題重跑（且死鎖自動復原）
    () => test('驗收 1：第 3 題 kill -9 → 續跑沿用 T01/T02、從 T03 重跑並自動回收死鎖', async () => {
      const fx = createFixture('acc1');
      try {
        const ver = '00.99.01';
        writeFileSync(path.join(fx.controlDir, 'block-T03'), '1');
        const child = spawn('bash', ['./release.sh', ver, '中斷測試'], {
          cwd: fx.repo,
          env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1' }),
          stdio: ['ignore', 'pipe', 'pipe'],
          detached: true,
        });
        await waitForFile(path.join(fx.controlDir, 'started-T03'));
        // 整組程序樹 SIGKILL 模擬斷電／強制終止（含 release.sh、exam.sh、run.mjs 與探針）
        try { process.kill(-child.pid, 'SIGKILL'); } catch {}
        await new Promise(r => child.once('close', r));
        rmSync(path.join(fx.controlDir, 'block-T03'), { force: true });

        // 確認 results.jsonl 僅含已完成的 T01、T02，不含被 kill 的 T03
        const cacheDir = path.join(fx.resumeRoot, ver);
        const rows = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8').trim().split('\n').map(l => JSON.parse(l));
        assert.deepEqual(rows.map(r => r.id), ['T01', 'T02']);

        // 續跑：T01、T02 沿用，只跑 T03、T04、T05，且略過重編（build 次數為 0）
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T03', 'T04', 'T05']);
        assert.equal(fx.readBuilds().length, 0, '續跑應沿用保留的測試 App，不重編');
        assert.match(r2.output, /續跑：沿用 2、實跑 3/);
      } finally {
        fx.cleanup();
      }
    }),

    // 驗收 2：有一題失敗 → 續跑：該題重跑、已通過題沿用
    () => test('驗收 2：T04 失敗 → 續跑沿用已過題、重跑 T04', async () => {
      const fx = createFixture('acc2');
      try {
        const ver = '00.99.02';
        writeFileSync(path.join(fx.controlDir, 'fail-T04'), '1');
        const r1 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
        assert.notEqual(r1.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);

        rmSync(path.join(fx.controlDir, 'fail-T04'), { force: true });
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T04']);
        assert.match(r2.output, /續跑：沿用 4、實跑 1/);
        assert.match(r2.output, /T04（失敗）/);
      } finally {
        fx.cleanup();
      }
    }),

    // 驗收 3：改一行程式 → 重新編譯 → 存檔必須作廢
    () => test('驗收 3：改一行程式 commit → 存檔作廢、重編並全 5 題重跑', async () => {
      const fx = createFixture('acc3');
      try {
        const ver = '00.99.03';
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(fx.readBuilds().length, 1);

        writeFileSync(path.join(fx.repo, 'AppSource.txt'), 'version-line-2\n', 'utf8');
        await shAsync('git', ['add', 'AppSource.txt'], { cwd: fx.repo, env: fx.baseGitEnv });
        await shAsync('git', ['commit', '-qm', '改一行程式'], { cwd: fx.repo, env: fx.baseGitEnv });

        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.equal(fx.readBuilds().length, 1, '改程式必須重新編譯');
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r2.output, /存檔作廢：.*App 指紋/);
        assert.match(r2.output, /續跑：沿用 0、實跑 5/);
      } finally {
        fx.cleanup();
      }
    }),

    // 驗收 4：改 cases.json、改任一探針、改 release-required.txt、改 release-flaky.txt 各一格必作廢
    ...[
      ['cases.json', 'scripts/exam/dev/cases.json', p => writeFileSync(p, readFileSync(p, 'utf8').replace('假題 1', '假題 1 已改'))],
      ['探針腳本', 'scripts/exam/fake-probe.mjs', p => writeFileSync(p, readFileSync(p, 'utf8') + '\n// probe-changed\n')],
      ['release-required.txt', 'scripts/exam/release-required.txt', p => writeFileSync(p, 'T01\nT02\nT03\n')],
      ['release-flaky.txt', 'scripts/exam/release-flaky.txt', p => writeFileSync(p, 'T03\nT04\n')],
    ].map(([label, relPath, mutateFn]) => () => test(`驗收 4：改 ${label} → 存檔必須作廢重跑`, async () => {
      const fx = createFixture('acc4');
      try {
        const ver = '00.99.04';
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        mutateFn(path.join(fx.repo, relPath));
        await shAsync('git', ['add', relPath], { cwd: fx.repo, env: fx.baseGitEnv });
        await shAsync('git', ['commit', '-qm', `改 ${label}`], { cwd: fx.repo, env: fx.baseGitEnv });

        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r2.output, /存檔作廢：/);
        assert.match(r2.output, /續跑：沿用 0、實跑 5/);
      } finally {
        fx.cleanup();
      }
    })),

    // 驗收 5：換假 agy 內容 → 作廢；切換快速／全套 → 作廢
    () => test('驗收 5：換假 agy 內容作廢；切換快速／全套模式作廢', async () => {
      const fx = createFixture('acc5');
      try {
        const ver = '00.99.05';
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });

        // 換假 agy（仍滿足前置檢查 #!/bin/shexit0，但加上空白差異使內容雜湊不同）
        const fakeAgy2 = path.join(fx.base, 'fake-agy-noop-2');
        writeExec(fakeAgy2, '#!/bin/sh\n\nexit 0\n');
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_TEST_AGY_BIN: fakeAgy2 });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r2.output, /存檔作廢：.*考卷指紋/);

        // 切換為全套模式 CODENV_RELEASE_FULL=1
        fx.clearRunLog();
        const r3 = await fx.runReleaseAsync(ver, {
          CODENV_RELEASE_TEST_ONLY: '1',
          CODENV_TEST_AGY_BIN: fakeAgy2,
          CODENV_RELEASE_FULL: '1',
        });
        assert.equal(r3.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r3.output, /存檔作廢：.*考卷指紋/);
      } finally {
        fx.cleanup();
      }
    }),

    // 驗收 6：保留的 App 被刪或被改 1 位元組 → 重編、存檔作廢
    () => test('驗收 6：保留的 App 被刪或被改 1 位元組 → 重編並作廢存檔', async () => {
      const fx = createFixture('acc6');
      try {
        const ver = '00.99.06';
        const cacheDir = path.join(fx.resumeRoot, ver);
        const appPath = path.join(cacheDir, 'build', 'codenv-test.app');
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });

        // 改 1 位元組
        const binFile = path.join(appPath, 'Contents', 'MacOS', 'Workbench');
        const buf = readFileSync(binFile);
        buf[0] ^= 0x01;
        writeFileSync(binFile, buf);
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.equal(fx.readBuilds().length, 1);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r2.output, /存檔作廢：.*App 指紋/);

        // 刪掉保留的 App
        rmSync(appPath, { recursive: true, force: true });
        fx.clearRunLog();
        const r3 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r3.code, 0);
        assert.equal(fx.readBuilds().length, 1);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r3.output, /存檔作廢：.*App 指紋/);
      } finally {
        fx.cleanup();
      }
    }),

    // 驗收 7 + 補格 f：最後一行截斷／中間行損毀／headerSha 不符／未來時間戳／0 題通過超 24 小時
    () => test('驗收 7 與補格 f：截斷末行、中間壞行、headerSha 不符、未來時間戳與 0 題超 24 小時', async () => {
      const fx = createFixture('acc7f');
      try {
        const ver = '00.99.07';
        const cacheDir = path.join(fx.resumeRoot, ver);
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        const resultsPath = path.join(cacheDir, 'results.jsonl');
        const origLines = readFileSync(resultsPath, 'utf8').trim().split('\n');
        assert.equal(origLines.length, 5);

        // (1) 最後一行被截斷（無結尾換行）+ 中間行損毀（T03 壞 JSON，T05 截斷）→ T01/T02/T04 沿用，T03/T05 重跑且新寫入行不被截斷尾汙染
        const mangled = [
          origLines[0],
          origLines[1],
          '{corrupt-middle-line',
          origLines[3],
          origLines[4].slice(0, 20),
        ].join('\n');
        writeFileSync(resultsPath, mangled, 'utf8');
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T03', 'T05']);
        assert.match(r2.output, /續跑：沿用 3、實跑 2/);

        // (2) headerSha 不符的紀錄被拒（過濾掉前面刻意注入的壞行後，把 T02 的 headerSha 竄改）
        const rowsNow = readFileSync(resultsPath, 'utf8')
          .split('\n')
          .map(l => { try { return JSON.parse(l); } catch { return null; } })
          .filter(Boolean);
        const badShaRows = rowsNow.map(r => (r.id === 'T02' ? { ...r, headerSha: '0'.repeat(64) } : r));
        writeFileSync(resultsPath, badShaRows.map(r => JSON.stringify(r)).join('\n') + '\n', 'utf8');
        fx.clearRunLog();
        const r3 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r3.code, 0);
        assert.deepEqual(fx.readRuns(), ['T02']);

        // (3) 未來時間戳（start > now）→ 整份作廢重跑
        const curLines = readFileSync(resultsPath, 'utf8').trim().split('\n').map(l => JSON.parse(l));
        curLines[0].start = Math.floor(Date.now() / 1000) + 3600;
        curLines[0].end = curLines[0].start + 1;
        writeFileSync(resultsPath, curLines.map(r => JSON.stringify(r)).join('\n') + '\n', 'utf8');
        fx.clearRunLog();
        const r4 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r4.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r4.output, /存檔作廢：.*時間異常/);

        // (4) 0 題通過且 header.createdAt 超過 24 小時 → 過期作廢
        const headerPath = path.join(cacheDir, 'header.json');
        const header = JSON.parse(readFileSync(headerPath, 'utf8'));
        header.createdAt = Math.floor(Date.now() / 1000) - 90000;
        writeFileSync(headerPath, JSON.stringify(header, null, 2) + '\n', 'utf8');
        writeFileSync(resultsPath, '', 'utf8');
        fx.clearRunLog();
        const r5 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r5.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r5.output, /存檔作廢：.*過期/);

        // (5) 最早一題通過時間超過 24 小時（即使 header.createdAt 是新的）→ 過期作廢
        const h2Raw = readFileSync(headerPath);
        const { createHash } = await import('node:crypto');
        const h2Sha = createHash('sha256').update(h2Raw).digest('hex');
        const oldStart = Math.floor(Date.now() / 1000) - 90000;
        writeFileSync(
          resultsPath,
          JSON.stringify({ id: 'T01', status: 'pass', start: oldStart, end: oldStart + 1, headerSha: h2Sha, runId: 'old' }) + '\n',
          'utf8',
        );
        fx.clearRunLog();
        const r6 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r6.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r6.output, /存檔作廢：.*過期/);
      } finally {
        fx.cleanup();
      }
    }),

    // v1.1 加格：macOS sw_vers -buildVersion 變更 → 作廢；sw_vers 失敗 → 無法確認、不沿用
    () => test('v1.1 加格：macOS buildVersion 變更作廢；sw_vers 失敗則不沿用', async () => {
      const fx = createFixture('osver');
      try {
        const ver = '00.99.08';
        const swVersBin = path.join(fx.fakeBin, 'sw_vers');
        writeExec(swVersBin, '#!/bin/sh\necho 25A100\n');
        await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });

        // 換系統 buildVersion
        writeExec(swVersBin, '#!/bin/sh\necho 25A200\n');
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r2.output, /存檔作廢：.*macOS 版本/);

        // sw_vers 失敗 → fail-closed 不沿用
        writeExec(swVersBin, '#!/bin/sh\nexit 1\n');
        fx.clearRunLog();
        const r3 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
        assert.equal(r3.code, 0);
        assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
        assert.match(r3.output, /指紋無法確認/);
      } finally {
        fx.cleanup();
      }
    }),

    // 補格 e：EXAM_JOBS=2 平行寫入與中途 kill -9 不交錯、不遺失
    () => test('補格 e：EXAM_JOBS=2 平行寫入不交錯且中途 kill -9 每行皆為完整 JSON', async () => {
      const parallelCases = [
        { id: 'T01', name: '平行 1', runner: 'fake-probe.mjs', files: ['AppSource.txt'] },
        { id: 'T02', name: '平行 2', runner: 'fake-probe.mjs', files: ['AppSource.txt'] },
        { id: 'T03', name: '平行 3', runner: 'fake-probe.mjs', files: ['AppSource.txt'] },
        { id: 'T04', name: '平行 4', runner: 'fake-probe.mjs', files: ['AppSource.txt'] },
        { id: 'T05', name: '平行 5', runner: 'fake-probe.mjs', files: ['AppSource.txt'] },
      ];
      const fx = createFixture('parallel', { customCases: parallelCases });
      try {
        const ver = '00.99.09';
        writeFileSync(path.join(fx.controlDir, 'sleep-ms-T01'), '120');
        writeFileSync(path.join(fx.controlDir, 'sleep-ms-T02'), '120');
        writeFileSync(path.join(fx.controlDir, 'block-T03'), '1');
        writeFileSync(path.join(fx.controlDir, 'block-T04'), '1');
        const child = spawn('bash', ['./release.sh', ver, '平行測試'], {
          cwd: fx.repo,
          env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1', EXAM_JOBS: '2' }),
          stdio: ['ignore', 'pipe', 'pipe'],
          detached: true,
        });
        await waitForFile(path.join(fx.controlDir, 'started-T03'));
        await waitForFile(path.join(fx.controlDir, 'started-T04'));
        try { process.kill(-child.pid, 'SIGKILL'); } catch {}
        await new Promise(r => child.once('close', r));
        rmSync(path.join(fx.controlDir, 'block-T03'), { force: true });
        rmSync(path.join(fx.controlDir, 'block-T04'), { force: true });

        const cacheDir = path.join(fx.resumeRoot, ver);
        const rawLines = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8').trim().split('\n').filter(Boolean);
        const parsed = rawLines.map(l => JSON.parse(l)); // 不可有半行交錯損毀
        assert.deepEqual(parsed.map(r => r.id).sort(), ['T01', 'T02']);

        // 續跑補完剩下 3 題
        fx.clearRunLog();
        const r2 = await fx.runReleaseAsync(ver, { CODENV_RELEASE_TEST_ONLY: '1', EXAM_JOBS: '2' });
        assert.equal(r2.code, 0);
        assert.deepEqual(fx.readRuns().sort(), ['T03', 'T04', 'T05']);
        const finalLines = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8').trim().split('\n').map(l => JSON.parse(l));
        assert.equal(finalLines.length, 5);
      } finally {
        fx.cleanup();
      }
    }),
  ];
  await runPoolConcurrent(tasks, 4);

  // 變異檢查：把指紋比對拿掉任一項 → 對應驗收格變紅
  await test('變異檢查：拿掉任一項指紋／有效期比對 → 對應檢核變紅', async () => {
    const resumeSrc = readFileSync(path.join(REPO_ROOT, 'scripts', 'exam', 'resume.mjs'), 'utf8');
    const mutations = [
      {
        name: '拿掉 App 指紋比對',
        needle: 'appMatch: Boolean(currentApp?.ok && storedHeader.appHash === currentApp.appHash && storedHeader.headTree === currentApp.headTree),',
        replacement: 'appMatch: true,',
        mutateFixture: fx => {
          writeFileSync(path.join(fx.repo, 'AppSource.txt'), 'mutated-app\n');
          sh('git', ['add', 'AppSource.txt'], { cwd: fx.repo, env: fx.baseGitEnv });
          sh('git', ['commit', '-qm', 'mut-app'], { cwd: fx.repo, env: fx.baseGitEnv });
        },
      },
      {
        name: '拿掉考卷指紋比對',
        needle: 'examMatch: Boolean(currentExam?.ok && storedHeader.examHash === currentExam.examHash && storedHeader.mode === currentExam.mode),',
        replacement: 'examMatch: true,',
        mutateFixture: fx => {
          const fakeAgy2 = path.join(fx.base, 'fake-agy-mut');
          writeExec(fakeAgy2, '#!/bin/sh\n\nexit 0\n');
          return { CODENV_TEST_AGY_BIN: fakeAgy2 };
        },
      },
      {
        name: '拿掉選題指紋比對',
        needle: 'selectionMatch: !checkSelection || Boolean(currentSelection?.ok && storedHeader.selectionHash === currentSelection.selectionHash),',
        replacement: 'selectionMatch: true,',
        mutateFixture: (fx, ver) => {
          const hp = path.join(fx.resumeRoot, ver, 'header.json');
          const h = JSON.parse(readFileSync(hp, 'utf8'));
          h.selectionHash = 'f'.repeat(64);
          writeFileSync(hp, JSON.stringify(h, null, 2) + '\n');
          // 同步更新 results.jsonl 的 headerSha 讓只剩 selectionHash 不同
          const { createHash } = requireCrypto();
          const newSha = createHash('sha256').update(readFileSync(hp)).digest('hex');
          const rp = path.join(fx.resumeRoot, ver, 'results.jsonl');
          const rows = readFileSync(rp, 'utf8').trim().split('\n').map(l => ({ ...JSON.parse(l), headerSha: newSha }));
          writeFileSync(rp, rows.map(r => JSON.stringify(r)).join('\n') + '\n');
        },
      },
      {
        name: '拿掉 macOS 版本比對',
        needle: 'osMatch: Boolean(currentOsBuild?.ok && storedHeader.osBuild === currentOsBuild.osBuild),',
        replacement: 'osMatch: true,',
        mutateFixture: fx => {
          writeExec(path.join(fx.fakeBin, 'sw_vers'), '#!/bin/sh\necho 99Z999\n');
        },
      },
      {
        name: '拿掉 24 小時有效期比對',
        needle: 'if (ageSeconds > MAX_AGE_SECONDS) {',
        replacement: 'if (false && ageSeconds > MAX_AGE_SECONDS) {',
        mutateFixture: (fx, ver) => {
          const hp = path.join(fx.resumeRoot, ver, 'header.json');
          const h = JSON.parse(readFileSync(hp, 'utf8'));
          h.createdAt = Math.floor(Date.now() / 1000) - 100000;
          writeFileSync(hp, JSON.stringify(h, null, 2) + '\n');
          const { createHash } = requireCrypto();
          const newSha = createHash('sha256').update(readFileSync(hp)).digest('hex');
          const rp = path.join(fx.resumeRoot, ver, 'results.jsonl');
          const rows = readFileSync(rp, 'utf8').trim().split('\n').map(l => ({ ...JSON.parse(l), headerSha: newSha }));
          writeFileSync(rp, rows.map(r => JSON.stringify(r)).join('\n') + '\n');
        },
      },
    ];

    const cryptoMod = await import('node:crypto');
    function requireCrypto() { return cryptoMod; }

    await Promise.all(mutations.map(async (mut, idx) => {
      assert.ok(resumeSrc.includes(mut.needle), `變異目標不存在：${mut.name}`);
      const fx = createFixture(`mut${idx}`);
      try {
        const ver = `00.99.${10 + idx}`;
        writeExec(path.join(fx.fakeBin, 'sw_vers'), '#!/bin/sh\necho 25A100\n');

        // 注入變異進暫存 fixture repo（絕不改正式工作樹），先在變異版本下跑出乾淨存檔
        const mutatedPath = path.join(fx.repo, 'scripts', 'exam', 'resume.mjs');
        writeFileSync(mutatedPath, resumeSrc.replace(mut.needle, mut.replacement), 'utf8');
        sh('git', ['add', 'scripts/exam/resume.mjs'], { cwd: fx.repo, env: fx.baseGitEnv });
        sh('git', ['commit', '-qm', 'inject-mutation'], { cwd: fx.repo, env: fx.baseGitEnv });

        const runAsync = (extraEnv = {}) => new Promise((resolve, reject) => {
          const p = spawn('bash', ['./release.sh', ver, '變異檢查'], {
            cwd: fx.repo,
            env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1', ...extraEnv }),
            stdio: ['ignore', 'pipe', 'pipe'],
          });
          let out = '';
          p.stdout.on('data', d => { out += d; });
          p.stderr.on('data', d => { out += d; });
          p.on('error', reject);
          p.once('close', code => resolve({ code, output: out }));
        });

        const baseRun = await runAsync();
        assert.equal(baseRun.code, 0, baseRun.output);
        // 再套用應觸發作廢的變更
        const extraEnv = mut.mutateFixture(fx, ver) || {};
        fx.clearRunLog();
        const rMut = await runAsync(extraEnv);
        assert.equal(rMut.code, 0, rMut.output);
        // 變異後應錯誤沿用（ran < 5），證明原驗收格「必須 5 題重跑」會變紅！
        assert.ok(
          fx.readRuns().length < 5,
          `變異「${mut.name}」應讓原本必重跑的驗收格被放行（實際重跑 ${fx.readRuns().length} 題）`,
        );
      } finally {
        fx.cleanup();
      }
    }));
  });
}

async function runC541() {
  // 驗收 8 + 補格 i：睡眠落在 T03 中間 → 本輪 exit 3；續跑時 T01/T02（睡眠前）與 T04/T05（醒後自身未跨睡眠）沿用，僅 T03 重跑
  await test('驗收 8 與補格 i：假 pmset 睡在 T03 中間 → exit 3；續跑 T01/T02/T04/T05 沿用、僅 T03 重跑', async () => {
    const fx = createFixture('sleep8i');
    try {
      const ver = '00.99.21';
      // 讓每題至少隔開，確保 T03 有清楚的獨立時段；先跑一次拿到真實時間戳後，再造涵蓋 T03 的假 pmset 實測！
      // 做法：直接讓 T01..T05 跑完（T03 延遲 2.2s），並於 T03 執行時點放一個睡眠事件到假 pmset 檔：
      // 但 release.sh 結束後立刻讀假 pmset，所以在 T03 期間寫入睡眠事件進假 pmset 檔最貼近真實！
      const now = Math.floor(Date.now() / 1000);
      // 預先放一個涵蓋 now-600 的 awake 紀錄，且在 T03 執行中（靠 sleep-ms-T03=2200）後於 T04/T05 前發生 1 秒睡眠
      writeFileSync(fx.pmsetAwakeFile, makeAwakePmset(now), 'utf8');
      writeFileSync(path.join(fx.controlDir, 'sleep-ms-T03'), '2200');
      const child = spawn('bash', ['./release.sh', ver, '睡眠測試'], {
        cwd: fx.repo,
        env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1' }),
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      let out1 = '';
      child.stdout.on('data', d => { out1 += d; });
      child.stderr.on('data', d => { out1 += d; });
      await waitForFile(path.join(fx.controlDir, 'started-T03'));
      await new Promise(r => setTimeout(r, 1100));
      const sleepSec = Math.floor(Date.now() / 1000);
      // 寫入 1 秒的睡眠→醒來事件（落在 T03 區間內，早於 T04 開始，晚於 T01/T02 結束）
      const sleepPmset = [
        makeAwakePmset(now).trim(),
        `${fmtPmsetTime(sleepSec)} Sleep Entering Sleep state due to 'Idle Sleep'`,
        `${fmtPmsetTime(sleepSec)} Wake Wake from Deep Idle [CDNVA]`,
      ].join('\n') + '\n';
      writeFileSync(fx.pmsetAwakeFile, sleepPmset, 'utf8');
      const code1 = await new Promise(r => child.once('close', r));
      assert.equal(code1, 3, `睡眠期間應以 exit 3 結束（實際 ${code1}）：\n${out1}`);
      assert.match(out1, /考卷期間電腦睡過（T03）/);

      // 第 2 輪續跑（仍帶著含該次歷史睡眠紀錄的 pmset 檔）：
      // T01、T02 落在睡眠前 → 沿用；T03 跨過睡眠 → 睡眠作廢重跑；T04、T05 在醒來後才跑且未再跨睡眠 → 沿用
      rmSync(path.join(fx.controlDir, 'sleep-ms-T03'), { force: true });
      fx.clearRunLog();
      const r2 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(r2.code, 0, r2.output);
      assert.deepEqual(fx.readRuns(), ['T03'], `應只重跑跨過睡眠的 T03，實際重跑：${fx.readRuns().join(',')}`);
      assert.match(r2.output, /續跑：沿用 4、實跑 1/);
      assert.match(r2.output, /T03（睡眠作廢）/);
    } finally {
      fx.cleanup();
    }
  });

  // 補格 j：pmset 解析失敗 → ERROR 全不沿用不寫入；pmset log 輪替未涵蓋 → ERROR 全不沿用；結束後 pmset ERROR 回滾本輪行
  await test('補格 j：pmset 解析失敗、log 輪替未涵蓋與結束後 ERROR 回滾', async () => {
    const fx = createFixture('pmsetj');
    try {
      const ver = '00.99.22';
      // 先跑出有效存檔（5 題皆通過）
      fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
      const cacheDir = path.join(fx.resumeRoot, ver);
      const beforeResults = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8');

      // (1) 開跑前 pmset 格式壞掉 → ERROR → 停用讀寫，全 5 題重跑，不改動存檔
      const badPmset = path.join(fx.base, 'bad-pmset.log');
      writeFileSync(badPmset, '這不是 pmset 格式\n', 'utf8');
      fx.clearRunLog();
      const rBad = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_PMSET_LOG: badPmset });
      assert.equal(rBad.code, 0);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(rBad.output, /開跑前 pmset 檢查失敗/);
      assert.equal(readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8'), beforeResults);

      // (2) pmset log 輪替（最早時間晚於存檔題目起點）→ ERROR → 全不沿用
      const rotatedPmset = path.join(fx.base, 'rotated-pmset.log');
      const futureEarliest = Math.floor(Date.now() / 1000) + 10;
      writeFileSync(rotatedPmset, `${fmtPmsetTime(futureEarliest)} Summary- [System: No Assertions] Using AC\n`, 'utf8');
      fx.clearRunLog();
      const rRot = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_PMSET_LOG: rotatedPmset });
      assert.equal(rRot.code, 0);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(rRot.output, /可能已輪替/);
      assert.match(rRot.output, /續跑：沿用 0、實跑 5/);

      // (3) 開跑前 pmset 正常，但結束後 pmset 損毀 → 回滾本輪新增行
      const ver2 = '00.99.23';
      const dynamicPmset = path.join(fx.base, 'dyn-pmset.log');
      writeFileSync(dynamicPmset, makeAwakePmset(Math.floor(Date.now() / 1000)), 'utf8');
      rmSync(path.join(fx.controlDir, 'started-T05'), { force: true });
      writeFileSync(path.join(fx.controlDir, 'sleep-ms-T05'), '1200');
      const child = spawn('bash', ['./release.sh', ver2, '結束後pmset壞掉測試'], {
        cwd: fx.repo,
        env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_PMSET_LOG: dynamicPmset }),
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      let outDyn = '';
      child.stdout.on('data', d => { outDyn += d; });
      child.stderr.on('data', d => { outDyn += d; });
      await waitForFile(path.join(fx.controlDir, 'started-T05'));
      writeFileSync(dynamicPmset, '壞掉的結尾 pmset\n', 'utf8');
      const dynCode = await new Promise(r => child.once('close', r));
      assert.equal(dynCode, 0, outDyn);
      assert.match(outDyn, /已回滾本輪新增的續跑紀錄/);
      const rolledSize = existsSync(path.join(fx.resumeRoot, ver2, 'results.jsonl'))
        ? statSync(path.join(fx.resumeRoot, ver2, 'results.jsonl')).size
        : 0;
      assert.equal(rolledSize, 0, '結束後 pmset ERROR 必須回滾本輪寫入的 results.jsonl');
    } finally {
      fx.cleanup();
    }
  });

  // 補格 a：全過但 prefs-sweep 失敗 → 本輪寫入回滾且存檔作廢，續跑不得過關
  await test('補格 a：全過但 prefs-sweep 失敗 → 撤銷寫入並作廢存檔，續跑不可直接過關', async () => {
    const fx = createFixture('sweepA');
    try {
      const ver = '00.99.24';
      const cacheDir = path.join(fx.resumeRoot, ver);
      writeFileSync(path.join(fx.controlDir, 'pollute-prefs-T05'), '1');
      const r1 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(r1.code, 0, 'prefs-sweep 失敗必須讓整輪失敗');
      assert.match(r1.output, /prefs-sweep 失敗，已撤銷本輪寫入的續跑紀錄並作廢存檔/);
      assert.equal(existsSync(path.join(cacheDir, 'header.json')), false, '存檔 header 必須已作廢');
      assert.equal(existsSync(path.join(cacheDir, 'results.jsonl')), false, 'results.jsonl 必須已清除');

      // 移掉汙染控制與殘留假 plist 後重跑，必須全 5 題重跑（不得沿用汙染那輪的結果）
      rmSync(path.join(fx.controlDir, 'pollute-prefs-T05'), { force: true });
      rmSync(path.join(fx.prefsDir, 'com.local.aiworkbench.test.0123456789abcdef0123456789abcdef.plist'), { force: true });
      fx.clearRunLog();
      const r2 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(r2.code, 0);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(r2.output, /續跑：沿用 0、實跑 5/);

      // 同理：主輪偶發題失敗且同時 prefs-sweep 失敗時，偶發題重跑不可覆蓋 prefs-sweep 失敗
      const verCombo = '00.99.31';
      writeFileSync(path.join(fx.controlDir, 'fail-once-T03'), '1');
      writeFileSync(path.join(fx.controlDir, 'pollute-prefs-T05'), '1');
      const rCombo = fx.runRelease(verCombo, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(rCombo.code, 0, '偶發題失敗合併 prefs-sweep 失敗不可靠重跑翻盤通過');
      assert.ok(!rCombo.output.includes('偶發題重跑通過'), 'prefs-sweep 失敗時不應靠偶發重跑宣稱通過');
      rmSync(path.join(fx.controlDir, 'fail-once-T03'), { force: true });
      rmSync(path.join(fx.controlDir, 'pollute-prefs-T05'), { force: true });
      rmSync(path.join(fx.prefsDir, 'com.local.aiworkbench.test.0123456789abcdef0123456789abcdef.plist'), { force: true });

      // 同理：偶發題 --only 重跑若觸發 prefs-sweep 失敗，也必須回滾並作廢存檔
      const verFlaky = '00.99.30';
      const flakyCache = path.join(fx.resumeRoot, verFlaky);
      fx.runRelease(verFlaky, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(existsSync(path.join(flakyCache, 'header.json')), true);
      writeFileSync(path.join(fx.controlDir, 'pollute-prefs-T03'), '1');
      const rOnlySweep = sh(
        'bash',
        ['scripts/exam.sh', '--only', 'T03', '--resume-dir', flakyCache, '--resume-pmset-file', fx.pmsetAwakeFile],
        {
          cwd: fx.repo,
          env: fx.makeEnv({ EXAM_APP: path.join(flakyCache, 'build', 'codenv-test.app') }),
          allowFail: true,
        },
      );
      assert.notEqual(rOnlySweep.code, 0, '--only 單題重跑 prefs-sweep 失敗必須回傳非 0');
      assert.match(rOnlySweep.output, /prefs-sweep 失敗，已撤銷本輪寫入的續跑紀錄並作廢存檔/);
      assert.equal(existsSync(path.join(flakyCache, 'header.json')), false, '--only prefs-sweep 失敗必須作廢存檔');
      rmSync(path.join(fx.controlDir, 'pollute-prefs-T03'), { force: true });
      rmSync(path.join(fx.prefsDir, 'com.local.aiworkbench.test.0123456789abcdef0123456789abcdef.plist'), { force: true });
    } finally {
      fx.cleanup();
    }
  });
}

async function runC542() {
  // 補格 b + 驗收 9 + 補格 h + 驗收 10 + 補格 g：
  // 偶發題 T03 fail→單題重跑 pass→DMG 失敗中斷→續跑「本輪全部沿用（實跑 0 題）」→出版紀錄驗證（不進 Release BODY）→出版成功才刪存檔→換版號不讀舊快取
  await test('補格 b、h、g 與驗收 9、10：偶發重跑沿用、全部沿用（實跑 0 題）、出版紀錄與成功才刪存檔', async () => {
    const fx = createFixture('bhg910');
    try {
      const ver = '00.99.25';
      const cacheDir = path.join(fx.resumeRoot, ver);
      // T03 列在 release-flaky.txt：首次跑失敗，偶發重跑通過；但故意讓 hdiutil DMG 失敗中斷！
      writeFileSync(path.join(fx.controlDir, 'fail-once-T03'), '1');
      writeFileSync(path.join(fx.controlDir, 'fail-dmg'), '1');
      // 用正式流程（隔離 clone + 暫存 bare origin + 假 gh/hdiutil + INSTALL=0 + 暫存 resumeRoot + 暫存 pmset）
      // 注意：因為設了 CODENV_RELEASE_PMSET_LOG，RESUME_IS_TEST_MODE=1，但因 CODENV_RELEASE_RESUME_DIR 指向 /private/tmp 暫存目錄，會沿用該暫存目錄！
      const r1 = fx.runRelease(ver, {}, { allowFail: true });
      assert.notEqual(r1.code, 0, 'DMG 失敗應中止');
      assert.match(r1.output, /偶發題單題重跑：T03/);
      assert.match(r1.output, /偶發題重跑通過：T03/);
      assert.equal(existsSync(path.join(cacheDir, 'header.json')), true, 'DMG 失敗時存檔必須保留');
      assert.equal(existsSync(path.join(cacheDir, 'last-run.txt')), true, '應寫出 last-run.txt');

      // 確認 results.jsonl 有 T03 先 fail 再 pass（最後一筆有效紀錄為 pass），並收集每題原始通過時間
      const allRows = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8')
        .trim().split('\n').map(l => JSON.parse(l));
      const t03Rows = allRows.filter(r => r.id === 'T03');
      assert.deepEqual(t03Rows.map(r => r.status), ['fail', 'pass']);
      const latestPassEndIso = new Map();
      for (const r of allRows) {
        if (r.status === 'pass') latestPassEndIso.set(r.id, new Date(r.end * 1000).toISOString());
      }
      assert.equal(latestPassEndIso.size, 5);

      // 補格 g：換版本號（00.99.26）不得讀取 00.99.25 的快取
      fx.clearRunLog();
      const rOtherVer = fx.runRelease('00.99.26', { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(rOtherVer.code, 0);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(rOtherVer.output, /續跑：沿用 0、實跑 5/);

      // 先以 TEST_ONLY=1 跑一次 00.99.25 全部沿用（保留 cacheDir），驗證 log 與 last-run.txt 皆逐題寫出「原始通過時間」
      fx.clearRunLog();
      const rReusedOnly = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(rReusedOnly.code, 0, rReusedOnly.output);
      assert.deepEqual(fx.readRuns(), [], '全部沿用時本輪應實跑 0 題');
      assert.match(rReusedOnly.output, /總結：通過 0、失敗 0、略過 0/);
      assert.match(rReusedOnly.output, /應跑：5/);
      assert.match(rReusedOnly.output, /續跑：沿用 5、實跑 0/);
      assert.match(rReusedOnly.output, /本輪全部沿用/);
      const lastRunReused = readFileSync(path.join(cacheDir, 'last-run.txt'), 'utf8');
      assert.match(lastRunReused, /本輪全部沿用/);
      for (const id of ['T01', 'T02', 'T03', 'T04', 'T05']) {
        const iso = latestPassEndIso.get(id);
        assert.ok(rReusedOnly.output.includes(`沿用 ${id}`), `log 應包含 ${id}`);
        assert.ok(rReusedOnly.output.includes(`原始通過時間 ${iso}`), `log 應包含 ${id} 原始通過時間 ${iso}`);
        assert.ok(lastRunReused.includes(`${id}：原始通過時間 ${iso}`), `last-run.txt 應逐題列出 ${id} 原始通過時間 ${iso}`);
      }

      // 回到 00.99.25 正式流程續跑（DMG 此次成功）：全部 5 題沿用（實跑 0 題），完整出版成功後刪除存檔！
      fx.clearRunLog();
      const r2 = fx.runRelease(ver, {});
      assert.equal(r2.code, 0, r2.output);
      assert.deepEqual(fx.readRuns(), [], '全部沿用時本輪應實跑 0 題');
      assert.match(r2.output, /總結：通過 0、失敗 0、略過 0/);
      assert.match(r2.output, /應跑：5/);
      assert.match(r2.output, /續跑：沿用 5、實跑 0/);
      assert.match(r2.output, /本輪全部沿用/);
      assert.match(r2.output, /續跑：沿用 5 題（.*T01.*T02.*T03.*T04.*T05.*）；重跑 0 題（無）；指紋比對：App 同／考卷 同／必跑清單 同／macOS 版本 同／24 小時有效期 有效/);
      for (const id of ['T01', 'T02', 'T03', 'T04', 'T05']) {
        const iso = latestPassEndIso.get(id);
        assert.ok(r2.output.includes(`${id}：原始通過時間 ${iso}`), `出版 log 應逐題列出 ${id} 原始通過時間 ${iso}`);
      }
      assert.equal(existsSync(cacheDir), false, '出版全部成功後必須刪除該版存檔資料夾');

      // 驗收 10：GitHub Release 公開內文不得含續跑紀錄
      const ghNotes = readFileSync(path.join(fx.logsDir, 'gh-notes.txt'), 'utf8');
      assert.ok(!ghNotes.includes('續跑：'), '續跑紀錄不得寫進公開 GitHub Release 內文');
      assert.ok(!ghNotes.includes('本輪全部沿用'), '本輪全部沿用不得寫進公開 GitHub Release 內文');
      assert.ok(!ghNotes.includes('原始通過時間'), '原始通過時間不得寫進公開 GitHub Release 內文');
    } finally {
      fx.cleanup();
    }
  });

  // 補格 c：沿用的必跑題仍通過 --require；必跑題略過（pending）→ 失敗
  await test('補格 c：必跑題沿用可通過 --require；必跑題被略過則失敗', async () => {
    const fx = createFixture('reqC');
    try {
      const ver = '00.99.27';
      // 第 1 輪讓 T05 失敗，T01/T02（必跑題）通過
      writeFileSync(path.join(fx.controlDir, 'fail-T05'), '1');
      const r1 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(r1.code, 0);

      // 第 2 輪移除 T05 失敗：必跑題 T01/T02 皆沿用，只跑 T05 → 仍通過 --require
      rmSync(path.join(fx.controlDir, 'fail-T05'), { force: true });
      fx.clearRunLog();
      const r2 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(r2.code, 0);
      assert.deepEqual(fx.readRuns(), ['T05']);
      assert.match(r2.output, /續跑：沿用 4、實跑 1/);

      // 把必跑題 T01 標成 pending: true（會被略過）→ 必跑題被略過必須失敗
      const casesPath = path.join(fx.repo, 'scripts', 'exam', 'dev', 'cases.json');
      const arr = JSON.parse(readFileSync(casesPath, 'utf8'));
      arr[0].pending = true;
      writeFileSync(casesPath, JSON.stringify(arr, null, 2) + '\n', 'utf8');
      sh('git', ['add', 'scripts/exam/dev/cases.json'], { cwd: fx.repo, env: fx.baseGitEnv });
      sh('git', ['commit', '-qm', 'pending required case'], { cwd: fx.repo, env: fx.baseGitEnv });
      const r3 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(r3.code, 0);
      assert.match(r3.output, /必跑案例被略過/);
    } finally {
      fx.cleanup();
    }
  });

  // 補格 d：CODENV_RELEASE_FRESH=1 與 scripts/release-resume.sh {status|clean}
  await test('補格 d：CODENV_RELEASE_FRESH=1 強制重來與 release-resume.sh status／clean', async () => {
    const fx = createFixture('freshD');
    try {
      const ver = '00.99.28';
      fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' });

      const st = sh('bash', ['scripts/release-resume.sh', 'status', ver], { cwd: fx.repo, env: fx.makeEnv() });
      assert.equal(st.code, 0);
      assert.match(st.output, /進度：通過 5、失敗 0、未完成 0/);
      assert.match(st.output, /保留測試 App：存在/);

      // FRESH=1 強制忽略存檔重來
      fx.clearRunLog();
      const rFresh = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_FRESH: '1' });
      assert.equal(rFresh.code, 0);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(rFresh.output, /CODENV_RELEASE_FRESH=1/);

      // release-resume.sh clean 清除存檔
      const cl = sh('bash', ['scripts/release-resume.sh', 'clean', ver], { cwd: fx.repo, env: fx.makeEnv() });
      assert.equal(cl.code, 0);
      assert.equal(existsSync(path.join(fx.resumeRoot, ver)), false);

      const st2 = sh('bash', ['scripts/release-resume.sh', 'status', ver], { cwd: fx.repo, env: fx.makeEnv() });
      assert.match(st2.output, /無續跑存檔/);
    } finally {
      fx.cleanup();
    }
  });

  // 補格 k + 目錄鎖互斥：TEST_ONLY／假 pmset 不寫正式快取；同版本同目錄並發鎖互斥
  await test('補格 k 與目錄鎖：TEST_ONLY／假 pmset 強制隔離不寫正式快取；同版本並發鎖互斥', async () => {
    const fx = createFixture('kLock');
    try {
      const ver = '00.99.29';
      const formalCacheDir = path.join(fx.fakeHome, 'Library', 'Caches', 'codenv-release-resume');
      assert.equal(existsSync(formalCacheDir), false);

      // (1) 不設 CODENV_RELEASE_RESUME_DIR 跑 TEST_ONLY=1 → 不得寫入 $HOME/Library/Caches/codenv-release-resume
      const r1 = fx.runRelease(ver, {
        CODENV_RELEASE_TEST_ONLY: '1',
        CODENV_RELEASE_RESUME_DIR: undefined,
      });
      assert.equal(r1.code, 0);
      assert.match(r1.output, /測試模式：續跑存檔隔離至暫存路徑/);
      assert.equal(existsSync(formalCacheDir), false, 'TEST_ONLY 不得建立或寫入正式快取目錄');

      // (2) 明確把 CODENV_RELEASE_RESUME_DIR 設成正式路徑 + 帶假 pmset → 仍強制隔離不寫正式快取
      const r2 = fx.runRelease(ver, {
        CODENV_RELEASE_TEST_ONLY: '1',
        CODENV_RELEASE_RESUME_DIR: formalCacheDir,
      });
      assert.equal(r2.code, 0);
      assert.equal(existsSync(formalCacheDir), false, '帶假 pmset 不得寫入正式快取目錄');

      // (3) 同快取目錄同版本號並發執行 → 第二個程序被目錄鎖拒絕
      // 前面 (1)(2) 已留下 started-T01；不清掉的話下面的等待會立刻回傳，
      // 對手可能在持鎖者拿到目錄鎖之前開跑（高負載下偶發失敗的根因）。
      rmSync(path.join(fx.controlDir, 'started-T01'), { force: true });
      writeFileSync(path.join(fx.controlDir, 'block-T01'), '1');
      const holder = spawn('bash', ['./release.sh', ver, '持鎖者'], {
        cwd: fx.repo,
        env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1' }),
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      await waitForFile(path.join(fx.controlDir, 'started-T01'));
      const rival = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(rival.code, 0, '第二個同版本程序必須被目錄鎖擋下');
      assert.match(rival.output, /正在被另一個程序/);

      // release-resume.sh clean 也必須被存活鎖擋下
      const cleanLocked = sh('bash', ['scripts/release-resume.sh', 'clean', ver], {
        cwd: fx.repo,
        env: fx.makeEnv(),
        allowFail: true,
      });
      assert.notEqual(cleanLocked.code, 0, '有存活程序持鎖時 clean 必須拒絕');
      assert.match(cleanLocked.output, /拒絕清理/);

      rmSync(path.join(fx.controlDir, 'block-T01'), { force: true });
      const holderCode = await new Promise(r => holder.once('close', r));
      assert.equal(holderCode, 0);
    } finally {
      fx.cleanup();
    }
  });
}

async function runC543() {
  // (a) release_exam_verdict：has_resume==1 時 expected_selected 必填（沒傳或非正整數 → invalid）；無續跑行維持選填不變
  await test('C543(a)：有續跑行但沒傳／錯傳 expected → invalid；無續跑行維持選填', async () => {
    const tmpDir = mkdtempSync(path.join(TMP_PARENT, 'codenv-c543-a-'));
    try {
      const resumeLog = path.join(tmpDir, 'resume.log');
      const resumeZeroLog = path.join(tmpDir, 'resume-zero.log');
      const plainLog = path.join(tmpDir, 'plain.log');
      writeFileSync(resumeLog, '總結：通過 0、失敗 0、略過 0（dev；必跑 2 題）\n應跑：5\n續跑：沿用 5、實跑 0\n', 'utf8');
      writeFileSync(resumeZeroLog, '總結：通過 0、失敗 0、略過 0（dev；必跑 2 題）\n應跑：5\n續跑：沿用 0、實跑 0\n', 'utf8');
      writeFileSync(plainLog, '總結：通過 5、失敗 0、略過 0（dev）\n', 'utf8');

      const invokeVerdict = (logPath, expectedArg) => {
        const cmd = `source "$1"; if release_exam_verdict "$2" "$3"; then rc=0; else rc=$?; fi; printf 'RC=%s KIND=%s\\n' "$rc" "$RELEASE_EXAM_VERDICT_KIND"`;
        return sh('bash', ['-c', cmd, '_', path.join(REPO_ROOT, 'release.sh'), logPath, expectedArg]);
      };

      for (const badExpected of ['', '0', 'abc', '-5']) {
        const r = invokeVerdict(resumeLog, badExpected);
        assert.match(r.output, /RC=1 KIND=invalid/, `預期 invalid（expected=${JSON.stringify(badExpected)}）：\n${r.output}`);
      }
      const rZeroMissing = invokeVerdict(resumeZeroLog, '');
      assert.match(rZeroMissing.output, /RC=1 KIND=invalid/, `0/0 且沒傳 expected 應判 invalid：\n${rZeroMissing.output}`);

      // 無續跑行時不傳 expected_selected 維持舊行為（ok）
      const rPlain = invokeVerdict(plainLog, '');
      assert.match(rPlain.output, /RC=0 KIND=ok/, `無續跑行應維持選填：\n${rPlain.output}`);
    } finally {
      rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  // (b) 有續跑、effective < expected → incomplete（verdict 單元＋release.sh 端到端）
  await test('C543(b)：有續跑且 effective < expected → incomplete（單元與 release.sh 端到端）', async () => {
    const fx = createFixture('c543b');
    try {
      // 單元確認：effective = 2 + 1 = 3 < expected = 5 → incomplete
      const shortLog = path.join(fx.base, 'short.log');
      writeFileSync(shortLog, '總結：通過 2、失敗 0、略過 0（dev；必跑 2 題）\n應跑：5\n續跑：沿用 1、實跑 2\n', 'utf8');
      const rUnit = sh('bash', [
        '-c',
        `source "$1"; if release_exam_verdict "$2" "5"; then rc=0; else rc=$?; fi; printf 'RC=%s KIND=%s\\n' "$rc" "$RELEASE_EXAM_VERDICT_KIND"`,
        '_',
        path.join(REPO_ROOT, 'release.sh'),
        shortLog,
      ]);
      assert.match(rUnit.output, /RC=1 KIND=incomplete/, rUnit.output);

      // 端到端：在隔離暫存 repo 內刻意讓 run.mjs 少計通過數（總結通過 2、沿用 1、實跑 2、應跑 5）→ release.sh 必判 incomplete 失敗
      const runMjsPath = path.join(fx.repo, 'scripts', 'exam', 'run.mjs');
      const origRun = readFileSync(runMjsPath, 'utf8');
      const patched = origRun.replace(
        'console.log(`總結：通過 ${passed}、失敗 ${failed}、略過 ${skippedCount}（${onlyId ? `單題 ${onlyId}` : mode}${requiredSource === undefined ? \'\' : `；必跑 ${required.size} 題`}）`);\nconsole.log(`應跑：${runnableSelectedCount}`);\nconst ranCount = passed + failed;\nif (resumeDir) {\n  console.log(`續跑：沿用 ${reusedCount}、實跑 ${ranCount}`);\n}',
        'console.log(`總結：通過 2、失敗 0、略過 ${skippedCount}（${onlyId ? `單題 ${onlyId}` : mode}${requiredSource === undefined ? \'\' : `；必跑 ${required.size} 題`}）`);\nconsole.log(`應跑：${runnableSelectedCount}`);\nconst ranCount = 2;\nif (resumeDir) {\n  console.log(`續跑：沿用 1、實跑 2`);\n}',
      );
      assert.notEqual(patched, origRun, '應成功替換 run.mjs 輸出段落');
      writeFileSync(runMjsPath, patched, 'utf8');
      sh('git', ['add', 'scripts/exam/run.mjs'], { cwd: fx.repo, env: fx.baseGitEnv });
      sh('git', ['commit', '-qm', 'simulate incomplete effective count'], { cwd: fx.repo, env: fx.baseGitEnv });

      const rEnd = fx.runRelease('00.99.41', { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(rEnd.code, 0, 'effective < expected 必須讓 release.sh 失敗');
      assert.match(rEnd.output, /不等於選題數/, rEnd.output);
    } finally {
      fx.cleanup();
    }
  });

  // (c) FULL 模式正常整跑、依規則略過 9 題（假 cases 造 3 題 pending + 6 題 browser 非必跑）→ ok，不得誤判 incomplete
  await test('C543(c)：FULL 模式依規則略過 9 題（pending／browser 非必跑）→ ok 且續跑全部沿用通過', async () => {
    const fullCases = [
      { id: 'T01', name: '必跑 1', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
      { id: 'T02', name: '必跑 2', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
      { id: 'T03', name: '一般 3', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
      { id: 'T04', name: '一般 4', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
      { id: 'T05', name: '一般 5', runner: 'fake-probe.mjs', serial: true, files: ['AppSource.txt'] },
      { id: 'P01', name: '未實作 1', runner: 'fake-probe.mjs', pending: true, files: ['AppSource.txt'] },
      { id: 'P02', name: '未實作 2', runner: 'fake-probe.mjs', pending: true, files: ['AppSource.txt'] },
      { id: 'P03', name: '未實作 3', runner: 'fake-probe.mjs', pending: true, files: ['AppSource.txt'] },
      { id: 'B01', name: '瀏覽器 1', runner: 'browser.mjs', files: ['AppSource.txt'] },
      { id: 'B02', name: '瀏覽器 2', runner: 'browser.mjs', files: ['AppSource.txt'] },
      { id: 'B03', name: '瀏覽器 3', runner: 'browser.mjs', files: ['AppSource.txt'] },
      { id: 'B04', name: '瀏覽器 4', runner: 'browser.mjs', files: ['AppSource.txt'] },
      { id: 'B05', name: '瀏覽器 5', runner: 'browser.mjs', files: ['AppSource.txt'] },
      { id: 'B06', name: '瀏覽器 6', runner: 'browser.mjs', files: ['AppSource.txt'] },
    ];
    const fx = createFixture('c543c', { customCases: fullCases });
    try {
      const ver = '00.99.42';
      const r1 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_FULL: '1', EXAM_BROWSER: undefined });
      assert.equal(r1.code, 0, `FULL 模式略過 9 題應通過，不可誤判 incomplete：\n${r1.output}`);
      assert.deepEqual(fx.readRuns(), ['T01', 'T02', 'T03', 'T04', 'T05']);
      assert.match(r1.output, /總結：通過 5、失敗 0、略過 9/);
      assert.match(r1.output, /應跑：5/);
      assert.match(r1.output, /續跑：沿用 0、實跑 5/);

      const cacheDir = path.join(fx.resumeRoot, ver);
      const rows = readFileSync(path.join(cacheDir, 'results.jsonl'), 'utf8')
        .trim().split('\n').map(l => JSON.parse(l));
      const endIsoById = new Map(rows.map(r => [r.id, new Date(r.end * 1000).toISOString()]));

      // 第 2 輪 FULL 模式續跑全部沿用：仍須通過且 last-run.txt 逐題列出原始通過時間
      fx.clearRunLog();
      const r2 = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1', CODENV_RELEASE_FULL: '1', EXAM_BROWSER: undefined });
      assert.equal(r2.code, 0, r2.output);
      assert.deepEqual(fx.readRuns(), []);
      assert.match(r2.output, /總結：通過 0、失敗 0、略過 9/);
      assert.match(r2.output, /應跑：5/);
      assert.match(r2.output, /續跑：沿用 5、實跑 0/);
      assert.match(r2.output, /本輪全部沿用/);
      const lastRun = readFileSync(path.join(cacheDir, 'last-run.txt'), 'utf8');
      for (const id of ['T01', 'T02', 'T03', 'T04', 'T05']) {
        const iso = endIsoById.get(id);
        assert.ok(lastRun.includes(`${id}：原始通過時間 ${iso}`), `FULL 全部沿用 last-run.txt 應含 ${id} 原始通過時間 ${iso}`);
      }
    } finally {
      fx.cleanup();
    }
  });

  // (d) run.mjs 印的應跑數與 release.sh 選題清單對不上（或缺少／格式錯）→ invalid（涵蓋快速與 FULL 模式）
  await test('C543(d)：run.mjs 應跑數與選題清單對不上、缺行或格式錯 → invalid（快速與 FULL 模式）', async () => {
    const casesToCheck = [
      { label: '大於選題總數（應跑：9）', line: 'console.log("應跑：9");', full: false, expectMsg: /大於選題總數/ },
      { label: '應跑＋略過不等於選題總數（應跑：3）', line: 'console.log("應跑：3");', full: false, expectMsg: /不等於選題總數/ },
      { label: '小於必跑題數（應跑：1）', line: 'console.log("應跑：1");', full: false, expectMsg: /小於必跑題數/ },
      { label: '缺少應跑行', line: '', full: false, expectMsg: /沒有輸出應跑題數/ },
      { label: '應跑格式錯誤（應跑：0）', line: 'console.log("應跑：0");', full: false, expectMsg: /格式無效/ },
      { label: 'FULL 模式應跑大於選題總數（應跑：99）', line: 'console.log("應跑：99");', full: true, expectMsg: /大於選題總數/ },
    ];
    for (let i = 0; i < casesToCheck.length; i += 1) {
      const tc = casesToCheck[i];
      const fx = createFixture(`c543d${i}`);
      try {
        const runMjsPath = path.join(fx.repo, 'scripts', 'exam', 'run.mjs');
        const orig = readFileSync(runMjsPath, 'utf8');
        const needle = 'console.log(`應跑：${runnableSelectedCount}`);';
        assert.ok(orig.includes(needle), 'run.mjs 應包含應跑輸出行');
        writeFileSync(runMjsPath, orig.replace(needle, tc.line), 'utf8');
        sh('git', ['add', 'scripts/exam/run.mjs'], { cwd: fx.repo, env: fx.baseGitEnv });
        sh('git', ['commit', '-qm', `mutate runnable line: ${tc.label}`], { cwd: fx.repo, env: fx.baseGitEnv });

        const extraEnv = { CODENV_RELEASE_TEST_ONLY: '1' };
        if (tc.full) extraEnv.CODENV_RELEASE_FULL = '1';
        const r = fx.runRelease(`00.99.${50 + i}`, extraEnv, { allowFail: true });
        assert.notEqual(r.code, 0, `${tc.label} 應判 invalid 失敗：\n${r.output}`);
        assert.match(r.output, tc.expectMsg, `${tc.label} 錯誤訊息不符：\n${r.output}`);
      } finally {
        fx.cleanup();
      }
    }
  });

  // (e) 鎖初始化競態與死鎖 PID 回收（原子暫存目錄＋rename；長暫停活鎖不得移走；手動暫存目錄／空鎖保護；死鎖回收）
  await test('C543(e)：原子目錄鎖競態（長暫停活鎖、暫存目錄未 rename、空鎖保護）與死鎖 PID 回收', async () => {
    const fx = createFixture('c543lock');
    try {
      const ver = '00.99.60';
      const lockDir = path.join(fx.resumeRoot, `.lock-${ver}`);

      // (1) 持鎖者建鎖後立刻長時間暫停（SIGSTOP > 0.6s）：確認鎖一出現就有 pid，競爭者 release.sh 與 clean 均不得移走活鎖
      writeFileSync(path.join(fx.controlDir, 'block-T01'), '1');
      const holder = spawn('bash', ['./release.sh', ver, '長暫停持鎖者'], {
        cwd: fx.repo,
        env: fx.makeEnv({ CODENV_RELEASE_TEST_ONLY: '1' }),
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      await waitForFile(lockDir);
      // 鎖目錄一出現，pid 檔必已存在且為正整數（永無「有鎖目錄沒 pid」中間狀態）
      const pidFile = path.join(lockDir, 'pid');
      assert.equal(existsSync(pidFile), true, '鎖目錄一出現就必須已含 pid 檔');
      const holderPid = Number(readFileSync(pidFile, 'utf8').trim());
      assert.ok(Number.isInteger(holderPid) && holderPid > 0, `鎖 pid 應為正整數，收到：${holderPid}`);
      const lockInoBefore = statSync(lockDir).ino;

      // SIGSTOP 模擬持鎖者暫停 0.6 秒以上（超過舊版 0.3 秒等待）
      process.kill(holderPid, 'SIGSTOP');
      try {
        await new Promise(r => setTimeout(r, 600));
        const rival = fx.runRelease(ver, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
        assert.notEqual(rival.code, 0, '競爭者不得搶走長暫停中的活鎖');
        assert.match(rival.output, /正在被另一個程序/);
        assert.equal(statSync(lockDir).ino, lockInoBefore, '活鎖目錄不得被移走或重建');
        assert.equal(Number(readFileSync(pidFile, 'utf8').trim()), holderPid, '活鎖 pid 不得被覆蓋');

        const cleanRival = sh('bash', ['scripts/release-resume.sh', 'clean', ver], {
          cwd: fx.repo,
          env: fx.makeEnv(),
          allowFail: true,
        });
        assert.notEqual(cleanRival.code, 0, 'clean 不得移走長暫停中的活鎖');
        assert.match(cleanRival.output, /拒絕清理/);
        assert.equal(statSync(lockDir).ino, lockInoBefore, 'clean 不得移走活鎖目錄');
      } finally {
        try { process.kill(holderPid, 'SIGCONT'); } catch {}
        rmSync(path.join(fx.controlDir, 'block-T01'), { force: true });
      }
      const holderCode = await new Promise(r => holder.once('close', r));
      assert.equal(holderCode, 0, '恢復後的持鎖者應順利完成');
      assert.equal(existsSync(lockDir), false, '完成後鎖目錄應已釋放');

      // (2) 手動造只有暫存目錄、尚未 rename 的狀態：競爭者不受干擾且不誤刪該暫存目錄；若已有人持活鎖則另一邊 rename 必失敗
      const verStage = '00.99.61';
      const stagingOnlyDir = path.join(fx.resumeRoot, `.lock-${verStage}.staging.99999.manual`);
      mkdirSync(stagingOnlyDir, { recursive: true, mode: 0o700 });
      writeFileSync(path.join(stagingOnlyDir, 'pid'), `${process.pid}\n`, 'utf8');
      const rStageRival = fx.runRelease(verStage, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(rStageRival.code, 0, rStageRival.output);
      assert.equal(existsSync(stagingOnlyDir), true, '尚未 rename 的外部暫存目錄不得被競爭者誤刪');
      rmSync(stagingOnlyDir, { recursive: true, force: true });

      // 若鎖目錄已存在（即使異常無 pid 檔），兩處均保守拒移（fail-closed，絕不當死鎖刪掉）
      const verEmpty = '00.99.62';
      const emptyLockDir = path.join(fx.resumeRoot, `.lock-${verEmpty}`);
      mkdirSync(emptyLockDir, { recursive: true, mode: 0o700 });
      const rEmptyRel = fx.runRelease(verEmpty, { CODENV_RELEASE_TEST_ONLY: '1' }, { allowFail: true });
      assert.notEqual(rEmptyRel.code, 0, '無 pid 鎖目錄不得被 release.sh 移走');
      assert.match(rEmptyRel.output, /缺少有效 PID|拒絕移走/);
      assert.equal(existsSync(emptyLockDir), true);
      const rEmptyClean = sh('bash', ['scripts/release-resume.sh', 'clean', verEmpty], {
        cwd: fx.repo,
        env: fx.makeEnv(),
        allowFail: true,
      });
      assert.notEqual(rEmptyClean.code, 0, '無 pid 鎖目錄不得被 release-resume.sh 移走');
      assert.equal(existsSync(emptyLockDir), true);
      rmSync(emptyLockDir, { recursive: true, force: true });

      // (3) 死鎖 PID 回收仍可用（release.sh 與 scripts/release-resume.sh clean 皆驗證）
      const deadChild = spawn('/bin/sh', ['-c', 'exit 0']);
      const deadPid = deadChild.pid;
      await new Promise(r => deadChild.once('close', r));

      const verDead = '00.99.63';
      const deadLockDir = path.join(fx.resumeRoot, `.lock-${verDead}`);
      mkdirSync(deadLockDir, { recursive: true, mode: 0o700 });
      writeFileSync(path.join(deadLockDir, 'pid'), `${deadPid}\n`, 'utf8');
      const rDeadRel = fx.runRelease(verDead, { CODENV_RELEASE_TEST_ONLY: '1' });
      assert.equal(rDeadRel.code, 0, `release.sh 應可回收死鎖 PID ${deadPid}：\n${rDeadRel.output}`);
      assert.equal(existsSync(deadLockDir), false, '執行完畢後應釋放新鎖');

      // 再造一次死鎖讓 scripts/release-resume.sh clean 回收並清理存檔
      mkdirSync(deadLockDir, { recursive: true, mode: 0o700 });
      writeFileSync(path.join(deadLockDir, 'pid'), `${deadPid}\n`, 'utf8');
      const rDeadClean = sh('bash', ['scripts/release-resume.sh', 'clean', verDead], {
        cwd: fx.repo,
        env: fx.makeEnv(),
      });
      assert.equal(rDeadClean.code, 0, `release-resume.sh clean 應可回收死鎖 PID ${deadPid}：\n${rDeadClean.output}`);
      assert.equal(existsSync(path.join(fx.resumeRoot, verDead)), false);
      assert.equal(existsSync(deadLockDir), false);
    } finally {
      fx.cleanup();
    }
  });
}

if (MODE === 'C540') {
  await runC540();
} else if (MODE === 'C541') {
  await runC541();
} else if (MODE === 'C542') {
  await runC542();
} else if (MODE === 'C543') {
  await runC543();
} else if (MODE === 'all') {
  await runC540();
  await runC541();
  await runC542();
  await runC543();
} else {
  console.error(`未知案例：${MODE}`);
  process.exit(2);
}

console.log(`release-resume-probe（${MODE}）：通過 ${passedCount}、失敗 ${failedCount}`);
if (failedCount > 0) process.exit(1);
