#!/usr/bin/env node
/**
 * C512 純邏輯檢查模組：CodeLab 對照打字＋標出差異（第 2 版）
 * 直接載入 Resources/codelab/editor.html 的 <script id="codelab-logic"> 驗證：
 * - 1a：尾端未打不標 ＋ 對照組（dropTrailingDeletes: false 要出現標記而失敗）
 * - 1b：第 2 行多插一行 → 只有新第 2 行被標，新第 3～6 行零標記
 * - 1c：行首行尾空白不同零標記；行內少分號標記落在該行該欄；字元改錯落點精確
 * - CRLF：混用 \r\n 與 \n 正確比對
 * - 全空與全空白：lastTypedLine === 0，零標記（對照組會標）
 * - 1d 效能：10 萬字元範本＋使用者文字，三次量測最大值 < 100 ms
 * - editor.html 結構契約（refEd 晚於 ed、不用 createDiffEditor、隱藏游標 CSS、openRef 不重建 ed）
 *
 * 用法：node scripts/exam/codelab-ref-logic.mjs [worktree 根目錄]
 */

import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { performance } from 'node:perf_hooks';

const root = path.resolve(process.argv[2] || process.cwd());
const editorPath = path.join(root, 'Resources/codelab/editor.html');

let total = 0;
let failed = 0;

function check(label, passed, detail = '') {
  total++;
  if (!passed) failed++;
  const prefix = passed ? 'PASS' : 'FAIL';
  console.log(`${prefix}：${label}${detail ? `｜${detail}` : ''}`);
}

if (!fs.existsSync(editorPath)) {
  check('editor.html 存在', false, editorPath);
  process.exit(1);
}

const html = fs.readFileSync(editorPath, 'utf8');

// ── 一、載入 <script id="codelab-logic"> ──
const logicMatch = html.match(/<script id="codelab-logic">([\s\S]*?)<\/script>/);
check('[邏輯] editor.html 包含 <script id="codelab-logic">（修前會失敗）', Boolean(logicMatch));

let logic = null;
if (logicMatch) {
  const sandbox = {};
  try {
    vm.runInNewContext(logicMatch[1], sandbox, { filename: 'editor.html#codelab-logic' });
    logic = sandbox.__codenvCodelabLogic;
  } catch (err) {
    check('[邏輯] 載入 codelab-logic 無錯誤', false, String(err));
  }
}

check('[邏輯] 暴露 findLastTypedLine 與 computeTypingDiff', Boolean(
  logic &&
  typeof logic.findLastTypedLine === 'function' &&
  typeof logic.computeTypingDiff === 'function'
));

// ── 二、editor.html 結構契約（第 2 版定案） ──
const edIdx = html.indexOf("monaco.editor.create(document.getElementById('editor')");
const refEdIdx = html.indexOf("monaco.editor.create(document.getElementById('ref-editor')");
check('[契約] 主編輯器 ed 早於唯讀 refEd 建立（確保 getEditors()[0] 永遠是 ed）', edIdx > 0 && refEdIdx > edIdx, `edIdx=${edIdx}, refEdIdx=${refEdIdx}`);
check('[契約] 不使用 createDiffEditor', !/createDiffEditor/.test(html));
check('[契約] 左右分割容器 #ref-pane / #splitter / #editor 存在且左邊隱藏游標',
  html.includes('id="ref-pane"') &&
  html.includes('id="splitter"') &&
  html.includes('id="editor"') &&
  /#ref-editor\s+\.monaco-editor\s+\.cursors-layer\s+\.cursor[\s\S]*?display:\s*none/.test(html));
check('[契約] window.cl 暴露 openRef / closeRef / refreshDiff / focusRef / refState',
  /openRef\s*\(/.test(html) &&
  /closeRef\s*\(/.test(html) &&
  /refreshDiff\s*\(/.test(html) &&
  /focusRef\s*\(/.test(html) &&
  /refState\s*\(/.test(html));

if (!logic) {
  console.log(`摘要：C512 純邏輯共 ${total} 項斷言，失敗 ${failed} 項`);
  process.exit(1);
}

// ── 三、1a 尾端未打不標 ＋ 對照組（dropTrailingDeletes: false 要失敗） ──
const ref10 = [
  '#include <iostream>',
  'using namespace std;',
  'int main() {',
  '    int n = 5;',
  '    int sum = 0;',
  '    for (int i = 1; i <= n; i++) {',
  '        sum += i;',
  '    }',
  '    cout << sum << endl;',
  '    return 0;',
  '}',
].slice(0, 10).join('\n');

const user5 = [
  '#include <iostream>',
  'using namespace std;',
  'int main() {',
  '    int n = 5;',
  '    int sum = 0;',
  '',
].join('\n');

const res1a = logic.computeTypingDiff(ref10, user5);
check('[1a] 10 行範本只打前 5 行＋第 6 行為空行 → lastTypedLine === 5', res1a.lastTypedLine === 5, `actual=${res1a.lastTypedLine}`);
check('[1a] 第 6 行以後零標記（lineMarks 與 charMarks 皆空）', res1a.lineMarks.length === 0 && res1a.charMarks.length === 0, `lineMarks=${JSON.stringify(res1a.lineMarks)}, charMarks=${JSON.stringify(res1a.charMarks)}`);
check('[1a] trailingDeletesDropped === 5', res1a.trailingDeletesDropped === 5, `actual=${res1a.trailingDeletesDropped}`);

const res1aCtrl = logic.computeTypingDiff(ref10, user5, { dropTrailingDeletes: false });
check('[1a 對照組] dropTrailingDeletes=false 時出現標記（證明拿掉尾端丟棄邏輯會讓 1a 失敗）',
  res1aCtrl.trailingDeletesDropped === 0 &&
  res1aCtrl.trailingDeletes.length === 5 &&
  res1aCtrl.lineMarks.length > 0,
  `dropped=${res1aCtrl.trailingDeletesDropped}, trailing=${JSON.stringify(res1aCtrl.trailingDeletes)}, lineMarks=${JSON.stringify(res1aCtrl.lineMarks)}`);

// ── 四、1b 使用者在第 2 行多插一行 → 只有新第 2 行被標，新第 3～6 行零標記 ──
const userInsert = [
  '#include <iostream>',
  '// extra line inserted by user',
  'using namespace std;',
  'int main() {',
  '    int n = 5;',
  '    int sum = 0;',
].join('\n');
const res1b = logic.computeTypingDiff(ref10, userInsert);
check('[1b] 第 2 行多插一行 → 只有新第 2 行被標為 extra，新第 3～6 行零標記',
  res1b.lineMarks.length === 1 &&
  res1b.lineMarks[0].line === 2 &&
  res1b.lineMarks[0].kind === 'extra' &&
  res1b.charMarks.length === 0,
  `lineMarks=${JSON.stringify(res1b.lineMarks)}, charMarks=${JSON.stringify(res1b.charMarks)}`);

// ── 五、1c 行首行尾空白不同零標記；行內少分號落點精確 ──
const userTrimDiff = [
  '   #include <iostream>   ',
  '\tusing namespace std;\t ',
  '  int main() {   ',
  'int n = 5;    ',
  '\t\tint sum = 0;',
].join('\n');
const res1cTrim = logic.computeTypingDiff(ref10, userTrimDiff);
check('[1c] 行首行尾空白不同 → 零標記',
  res1cTrim.lineMarks.length === 0 && res1cTrim.charMarks.length === 0,
  `lineMarks=${JSON.stringify(res1cTrim.lineMarks)}, charMarks=${JSON.stringify(res1cTrim.charMarks)}`);

const userMissingSemi = [
  '#include <iostream>',
  'using namespace std;',
  'int main() {',
  '    int n = 5',
  '    int sum = 0;',
].join('\n');
const res1cSemi = logic.computeTypingDiff(ref10, userMissingSemi);
// 第 4 行 "    int n = 5" 長度 13，缺分號在 column 14（1-based）
check('[1c] 第 4 行少一個分號 → lineMarks 標第 4 行 changed',
  res1cSemi.lineMarks.length === 1 &&
  res1cSemi.lineMarks[0].line === 4 &&
  res1cSemi.lineMarks[0].kind === 'changed',
  `lineMarks=${JSON.stringify(res1cSemi.lineMarks)}`);
check('[1c] 第 4 行少一個分號 → charMarks 落在第 4 行第 14 欄（missing）',
  res1cSemi.charMarks.length === 1 &&
  res1cSemi.charMarks[0].line === 4 &&
  res1cSemi.charMarks[0].startCol === 14 &&
  res1cSemi.charMarks[0].endCol === 14 &&
  res1cSemi.charMarks[0].kind === 'missing',
  `charMarks=${JSON.stringify(res1cSemi.charMarks)}`);

const userTypo = [
  '#include <iostream>',
  'using namespace std;',
  'int main() {',
  '    int m = 5;',
  '    int sum = 0;',
].join('\n');
const res1cTypo = logic.computeTypingDiff(ref10, userTypo);
// 第 4 行 "    int m = 5;"：4 格空白 + "int " (4) = 8，m 在第 9 欄（startCol=9, endCol=10）
check('[1c] 第 4 行 n 打成 m → charMarks 精確落在第 4 行第 9 欄（changed）',
  res1cTypo.charMarks.length === 1 &&
  res1cTypo.charMarks[0].line === 4 &&
  res1cTypo.charMarks[0].startCol === 9 &&
  res1cTypo.charMarks[0].endCol === 10 &&
  res1cTypo.charMarks[0].kind === 'changed',
  `charMarks=${JSON.stringify(res1cTypo.charMarks)}`);

// ── 六、CRLF 處理 ──
const refCRLF = ref10.replace(/\n/g, '\r\n');
const userCRLF = user5.replace(/\n/g, '\r\n');
const resCRLF1 = logic.computeTypingDiff(refCRLF, user5);
const resCRLF2 = logic.computeTypingDiff(ref10, userCRLF);
const resCRLF3 = logic.computeTypingDiff(refCRLF, userMissingSemi.replace(/\n/g, '\r\n'));
check('[CRLF] 範本 CRLF 對使用者 LF → 零標記',
  resCRLF1.lastTypedLine === 5 && resCRLF1.lineMarks.length === 0 && resCRLF1.charMarks.length === 0,
  `lastTypedLine=${resCRLF1.lastTypedLine}, lineMarks=${JSON.stringify(resCRLF1.lineMarks)}`);
check('[CRLF] 範本 LF 對使用者 CRLF → 零標記',
  resCRLF2.lastTypedLine === 5 && resCRLF2.lineMarks.length === 0 && resCRLF2.charMarks.length === 0,
  `lastTypedLine=${resCRLF2.lastTypedLine}, lineMarks=${JSON.stringify(resCRLF2.lineMarks)}`);
check('[CRLF] 兩邊皆 CRLF 且第 4 行少分號 → 落點仍為第 4 行第 14 欄',
  resCRLF3.charMarks.length === 1 && resCRLF3.charMarks[0].line === 4 && resCRLF3.charMarks[0].startCol === 14,
  `charMarks=${JSON.stringify(resCRLF3.charMarks)}`);

// ── 七、全空與全空白 ──
const resEmpty = logic.computeTypingDiff(ref10, '');
const resBlank = logic.computeTypingDiff(ref10, '   \n\t\n  \r\n');
const resEmptyCtrl = logic.computeTypingDiff(ref10, '', { dropTrailingDeletes: false });
check('[全空] 空字串 → lastTypedLine === 0 且零標記',
  resEmpty.lastTypedLine === 0 && resEmpty.lineMarks.length === 0 && resEmpty.charMarks.length === 0,
  `res=${JSON.stringify(resEmpty)}`);
check('[全空] 全空白多行 → lastTypedLine === 0 且零標記',
  resBlank.lastTypedLine === 0 && resBlank.lineMarks.length === 0 && resBlank.charMarks.length === 0,
  `res=${JSON.stringify(resBlank)}`);
check('[全空對照組] dropTrailingDeletes=false 時空字串會出現標記',
  resEmptyCtrl.lineMarks.length > 0 && resEmptyCtrl.trailingDeletes.length === 10,
  `lineMarks=${JSON.stringify(resEmptyCtrl.lineMarks)}, trailingLen=${resEmptyCtrl.trailingDeletes.length}`);

// ── 八、中間漏行不連坐後面 ──
const userSkipMid = [
  '#include <iostream>',
  'using namespace std;',
  // 跳過第 3 行 int main() {
  '    int n = 5;',
  '    int sum = 0;',
].join('\n');
const resSkip = logic.computeTypingDiff(ref10, userSkipMid);
check('[中間漏行] 跳過第 3 行後第 4～5 行仍對齊，僅標一個 missing-after',
  resSkip.lineMarks.length === 1 && resSkip.lineMarks[0].kind === 'missing-after' && resSkip.charMarks.length === 0,
  `lineMarks=${JSON.stringify(resSkip.lineMarks)}`);

// ── 九、1d 效能：10 萬字元範本＋使用者文字，三次取最大 < 100 ms ──
const perfRefLines = [];
for (let i = 0; i < 2400; i++) {
  perfRefLines.push(`    value_${String(i).padStart(4, '0')} = compute_insertion_sort_step(arr, ${i}, n);`);
}
const perfUserLines = perfRefLines.slice(0, 1800);
perfUserLines[100] = perfUserLines[100].replace(';', '');
perfUserLines[500] = '    // inserted extra line for perf diff test';
perfUserLines.splice(501, 0, perfRefLines[500]);
perfUserLines[1200] = perfUserLines[1200].replace('compute', 'Compute');

const perfRefText = perfRefLines.join('\n');
const perfUserText = perfUserLines.join('\n');
const totalChars = perfRefText.length + perfUserText.length;

check('[1d 效能] 測資總字元數 >= 100,000（範本本身亦 >= 100,000）',
  perfRefText.length >= 100000 && totalChars >= 200000,
  `refChars=${perfRefText.length}, userChars=${perfUserText.length}`);

const timings = [];
let perfRes = null;
for (let r = 0; r < 3; r++) {
  const t0 = performance.now();
  perfRes = logic.computeTypingDiff(perfRefText, perfUserText);
  timings.push(Number((performance.now() - t0).toFixed(2)));
}
const maxMs = Math.max(...timings);
check('[1d 效能] 10 萬字元單次比對三次取最大 < 100 ms',
  maxMs < 100 && perfRes.trailingDeletesDropped === 600 && perfRes.lineMarks.length > 0,
  `timings=[${timings.join(', ')}] ms, max=${maxMs} ms, dropped=${perfRes.trailingDeletesDropped}, marks=${perfRes.lineMarks.length}`);

console.log(`摘要：C512 純邏輯共 ${total} 項斷言，通過 ${total - failed} 項，失敗 ${failed} 項`);
process.exit(failed ? 1 : 0);
