#!/usr/bin/env node
import { readFileSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(fileURLToPath(new URL('../..', import.meta.url)));
const compareId = (a, b) => {
  const ma = /^([A-Za-z]+)(\d+)$/.exec(a), mb = /^([A-Za-z]+)(\d+)$/.exec(b);
  return ma && mb ? ma[1].localeCompare(mb[1]) || Number(ma[2]) - Number(mb[2]) || a.localeCompare(b) : a.localeCompare(b);
};
function readIdList(file, label, { required = false } = {}) {
  let source;
  try { source = readFileSync(file, 'utf8'); }
  catch (error) {
    if (required) throw new Error(`${label}不存在或無法讀取：${file}`);
    throw error;
  }
  return [...new Set(source.split(/\r?\n/).map(line => line.split('#')[0].trim()).filter(Boolean))];
}
function readIgnoreList(file) {
  try { return new Set(readIdList(file, '忽略清單')); }
  catch (error) { if (error.code === 'ENOENT') return new Set(); throw error; }
}
function git(args) {
  return execFileSync('git', args, { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
}
function escapeGlob(pattern) {
  return pattern.replace(/[\\*?[]/g, '\\$&');
}
function fetchRemoteTags() {
  try {
    const out = execFileSync('git', ['ls-remote', '--tags', 'origin'], {
      cwd: root,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      timeout: 15000,
      env: { ...process.env, GIT_TERMINAL_PROMPT: '0' },
    });
    const remoteTags = new Set();
    for (const line of out.split(/\r?\n/)) {
      const match = /\trefs\/tags\/(.+)$/.exec(line);
      if (!match) continue;
      const name = match[1];
      if (!name.endsWith('^{}')) remoteTags.add(name);
    }
    return { remoteChecked: true, remoteTags };
  } catch {
    return { remoteChecked: false, remoteTags: null };
  }
}
function selectBaseTag({ excludeTag }) {
  const headCommit = git(['rev-parse', 'HEAD']);
  let { remoteChecked, remoteTags } = fetchRemoteTags();
  // 遠端連得上但一個標籤都沒有（新 repo、離線測試用的假 repo）：沒辦法拿遠端當依據，當成「未檢查遠端」降級，不中止。
  if (remoteChecked && remoteTags.size === 0) { remoteChecked = false; remoteTags = null; }
  const describeExcludes = excludeTag ? [excludeTag] : [];
  const seenCandidates = new Set();
  const skippedReasons = [];
  let baseTag = null;
  let headFallback = null;   // 唯一的選擇只剩指向 HEAD 的標籤（例如離線測試的假 repo、第一次出版）：最後才用，並印警告
  while (true) {
    const excludeArgs = describeExcludes.flatMap(tag => ['--exclude', escapeGlob(tag)]);
    let candidate = '';
    try {
      candidate = git(['describe', '--tags', '--abbrev=0', '--match', 'v*', ...excludeArgs, 'HEAD']);
    } catch {
      break;
    }
    if (!candidate || seenCandidates.has(candidate)) break;
    seenCandidates.add(candidate);
    if (excludeTag && candidate === excludeTag) {
      skippedReasons.push(`${candidate}（指定排除）`);
      describeExcludes.push(candidate);
      continue;
    }
    let tagCommit = null;
    try {
      tagCommit = git(['rev-parse', `refs/tags/${candidate}^{commit}`]);
    } catch {
      skippedReasons.push(`${candidate}（無法解析 commit）`);
      describeExcludes.push(candidate);
      continue;
    }
    if (tagCommit === headCommit) {
      skippedReasons.push(`${candidate}（指向 HEAD）`);
      headFallback ??= candidate;
      describeExcludes.push(candidate);
      continue;
    }
    if (remoteChecked && !remoteTags.has(candidate)) {
      skippedReasons.push(`${candidate}（遠端 origin 不存在）`);
      describeExcludes.push(candidate);
      continue;
    }
    baseTag = candidate;
    break;
  }
  let usedHeadFallback = false;
  if (!baseTag && headFallback) { baseTag = headFallback; usedHeadFallback = true; }
  if (!baseTag) {
    const detail = skippedReasons.length ? `；已跳過：${skippedReasons.join('、')}` : '';
    const excludeInfo = excludeTag ? `（已排除 ${excludeTag}）` : '';
    throw new Error(`找不到符合的基準 tag${excludeInfo}${detail}`);
  }
  return { baseTag, headCommit, remoteChecked, usedHeadFallback };
}

try {
  const options = {
    smoke: 'scripts/exam/release-smoke.txt',
    required: 'scripts/exam/release-required.txt',
    ignore: 'scripts/exam/release-select-ignore.txt',
    excludeTag: null,
    idsOutput: null,
    summaryOutput: null,
  };
  const args = process.argv.slice(2);
  const seenOptions = new Set();
  for (let i = 0; i < args.length; i++) {
    const key = args[i];
    if (!['--smoke', '--required', '--ignore', '--exclude-tag', '--ids-output', '--summary-output'].includes(key)) {
      throw new Error(`無效的參數：${key}`);
    }
    if (seenOptions.has(key)) throw new Error(`${key} 不可重複`);
    seenOptions.add(key);
    const value = args[++i];
    if (!value || !value.trim() || value.startsWith('--')) {
      throw new Error(key === '--exclude-tag' ? `${key} 缺少標籤名稱` : `${key} 缺少路徑`);
    }
    const property = ({
      '--smoke': 'smoke',
      '--required': 'required',
      '--ignore': 'ignore',
      '--exclude-tag': 'excludeTag',
      '--ids-output': 'idsOutput',
      '--summary-output': 'summaryOutput',
    })[key];
    options[property] = value;
  }
  if (!options.idsOutput || !options.summaryOutput) throw new Error('--ids-output 與 --summary-output 必填');

  const allCases = ['dev', 'holdout'].flatMap(group => JSON.parse(readFileSync(path.join(root, `scripts/exam/${group}/cases.json`), 'utf8'))
    .map(testCase => ({ ...testCase, group })));
  // run.mjs 另列七個 R 類回歸 runner；它們也可列在 --require／冒煙清單。
  const knownIds = new Set([...allCases.map(testCase => testCase.id), ...['R01', 'R02', 'R03', 'R04', 'R05', 'R06', 'R07']]);
  const requiredIds = readIdList(path.resolve(root, options.required), '必跑清單', { required: true });
  const smokeIds = readIdList(path.resolve(root, options.smoke), '冒煙題清單', { required: true });
  for (const [label, ids] of [['必跑清單', requiredIds], ['冒煙題清單', smokeIds]]) {
    const unknown = ids.filter(id => !knownIds.has(id));
    if (unknown.length) throw new Error(`${label}有未知案例：${unknown.join('、')}`);
  }
  if (!requiredIds.length) throw new Error('必跑清單不可為空');
  if (!smokeIds.length) throw new Error('冒煙題清單不可為空');

  const { baseTag, headCommit, remoteChecked, usedHeadFallback } = selectBaseTag({ excludeTag: options.excludeTag });
  const changedFiles = git(['diff', '--name-only', '-z', `refs/tags/${baseTag}..HEAD`]).split('\0').filter(Boolean);
  const ignored = readIgnoreList(path.resolve(root, options.ignore));
  const consideredChanges = changedFiles.filter(file => !ignored.has(file));
  const affectedCases = allCases.map(testCase => ({
    id: testCase.id,
    name: testCase.name,
    matches: (testCase.files ?? []).filter(file => consideredChanges.includes(file)),
  })).filter(testCase => testCase.matches.length);
  const coveredFiles = new Set(allCases.flatMap(testCase => testCase.files ?? []));
  const uncoveredChangedFiles = changedFiles.filter(file => !coveredFiles.has(file));
  const affectedIds = [...new Set(affectedCases.map(testCase => testCase.id))];
  const releaseIds = [...new Set([...affectedIds, ...smokeIds])].sort(compareId);
  const fastUnion = new Set([...requiredIds, ...affectedIds, ...smokeIds]);
  const devIds = JSON.parse(readFileSync(path.join(root, 'scripts/exam/dev/cases.json'), 'utf8')).map(testCase => testCase.id);
  const fullCount = new Set([...devIds, ...requiredIds]).size;
  const summary = {
    baseTag, head: headCommit, excludedTag: options.excludeTag, remoteChecked, usedHeadFallback, changedFiles,
    ignoredChangedFiles: changedFiles.filter(file => ignored.has(file)),
    affectedCases, affectedCount: affectedIds.length,
    smokeIds, smokeCount: smokeIds.length,
    requiredIds, requiredCount: requiredIds.length,
    fastCount: fastUnion.size, fullCount, selectedIds: [...fastUnion].sort(compareId),
    uncoveredChangedFiles,
  };
  writeFileSync(path.resolve(root, options.idsOutput), releaseIds.join('\n') + '\n', { encoding: 'utf8', mode: 0o600 });
  writeFileSync(path.resolve(root, options.summaryOutput), JSON.stringify(summary, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });

  if (!remoteChecked) console.log('遠端無法連線，未檢查標籤是否已推上遠端（或遠端沒有任何標籤）');
  if (usedHeadFallback) console.log('警告：找不到更早的基準 tag，改用指向 HEAD 的標籤；快速模式只會跑必跑與冒煙題');
  console.log(`基準 tag：${baseTag}；HEAD：${summary.head.slice(0, 12)}`);
  console.log(`改動檔 ${changedFiles.length} 個；忽略用於選題 ${summary.ignoredChangedFiles.length} 個共用檔。`);
  if (!changedFiles.length) console.log('基準 tag 到 HEAD 沒有改動檔：快速模式只會跑必跑與冒煙題');
  console.log(`受影響題 ${affectedCases.length} 題：`);
  for (const testCase of affectedCases) console.log(`  ${testCase.id} ${testCase.name}（${testCase.matches.join('、')}）`);
  console.log(`冒煙題 ${smokeIds.length} 題：${smokeIds.join('、')}`);
  if (uncoveredChangedFiles.length) {
    console.log('未被任何題涵蓋的改動檔：');
    for (const file of uncoveredChangedFiles) console.log(`  ${file}`);
  } else console.log('未被任何題涵蓋的改動檔：無');
  console.log(`快速選題：必跑 ${requiredIds.length}、受影響 ${affectedIds.length}、冒煙 ${smokeIds.length}，去重後 ${fastUnion.size} 題；全套 ${fullCount} 題。`);
} catch (error) {
  console.error(`release-select 錯誤：${error.message}`);
  process.exitCode = 2;
}
