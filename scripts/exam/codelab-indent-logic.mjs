#!/usr/bin/env node
/**
 * C511 純邏輯考卷：CodeLab 縮排兩件（00.08.02）
 * 1. trimAutoWhitespace: false（Enter 自動補的縮排不因移動游標消失）
 * 2. 單獨 `}` 行按 Enter 時，若配對單獨 `{` 上一行是控制標頭且標頭縮排較少，新行對齊標頭
 *
 * 直接以 vm.runInNewContext 載入 Resources/codelab/editor.html 內 <script id="codelab-logic">。
 * 用法：node scripts/exam/codelab-indent-logic.mjs C511 <worktree 根目錄>
 */

import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';

const root = path.resolve(process.argv[3] || process.cwd());
const editorPath = path.join(root, 'Resources/codelab/editor.html');

let total = 0;
let failed = 0;

function check(label, passed, detail = '') {
  total++;
  if (!passed) failed++;
  const prefix = passed ? 'PASS' : 'FAIL';
  console.log(`${prefix}：${label}${detail ? `｜${detail}` : ''}`);
}

function assertEq(label, actual, expected) {
  const ok = actual === expected;
  check(label, ok, ok ? `值=${JSON.stringify(actual)}` : `預期=${JSON.stringify(expected)}，實際=${JSON.stringify(actual)}`);
}

if (!fs.existsSync(editorPath)) {
  check('editor.html 存在', false, editorPath);
  process.exit(1);
}

const html = fs.readFileSync(editorPath, 'utf8');

// ── 一、載入 <script id="codelab-logic">（修前基線無此區塊會直接 FAIL） ──
const logicMatch = html.match(/<script id="codelab-logic">([\s\S]*?)<\/script>/);
check('editor.html 包含 <script id="codelab-logic"> 純邏輯區塊（修前會失敗）', Boolean(logicMatch), logicMatch ? `長度=${logicMatch[1].length}` : '找不到 <script id="codelab-logic">');

let logic = null;
if (logicMatch) {
  const sandbox = {};
  try {
    vm.runInNewContext(logicMatch[1], sandbox, { filename: 'editor.html#codelab-logic' });
    logic = sandbox.__codenvCodelabLogic;
  } catch (err) {
    check('載入 codelab-logic 無語法或執行期錯誤', false, String(err));
  }
}
check('__codenvCodelabLogic 物件已掛載且函式完整', Boolean(
  logic &&
  logic.controlHeaderPattern &&
  typeof logic.controlHeaderPattern.test === 'function' &&
  typeof logic.indentWidth === 'function' &&
  typeof logic.findMatchingOpenBraceLine === 'function' &&
  typeof logic.computeCloseBraceEnterIndent === 'function'
), logic ? `keys=${Object.keys(logic).join(',')}` : 'logic=null');

// ── 二、驗證 editor.html 主編輯器設定與掛接（修前會失敗） ──
const edCreateMatch = html.match(/const\s+ed\s*=\s*monaco\.editor\.create\s*\(\s*document\.getElementById\('editor'\)\s*,\s*\{([\s\S]*?)\}\s*\)/);
check('找到主編輯器 monaco.editor.create(#editor, ...) 區塊', Boolean(edCreateMatch));
const edOpts = edCreateMatch ? edCreateMatch[1] : '';
check('主編輯器明確設定 trimAutoWhitespace: false（修前預設 true 會失敗）', /\btrimAutoWhitespace\s*:\s*false\b/.test(edOpts), edOpts.includes('trimAutoWhitespace') ? '已設定' : '未設定 trimAutoWhitespace');
check('主編輯器保留 tabSize: 4 與 insertSpaces: true', /\btabSize\s*:\s*4\b/.test(edOpts) && /\binsertSpaces\s*:\s*true\b/.test(edOpts));
check('editor.html 內 onDidChangeModelContent 掛接 computeCloseBraceEnterIndent（修前會失敗）',
  /onDidChangeModelContent[\s\S]*?computeCloseBraceEnterIndent/.test(html));
check('editor.html 保留既有 outdentAfterSingleLineBody 與括號 string 限制',
  /outdentAfterSingleLineBody/.test(html) && /notIn/.test(html) && /'string'/.test(html));
check('__codenvCodelabParenProbe 暴露 lineContent / position / setPosition / move / option 掛鉤',
  /lineContent\s*\(/.test(html) &&
  /position\s*\(/.test(html) &&
  /setPosition\s*\(/.test(html) &&
  /move\s*\(/.test(html) &&
  /option\s*\(/.test(html));

if (!logic) {
  console.log(`摘要：C511 共 ${total} 項斷言，失敗 ${failed} 項`);
  process.exit(1);
}

// ── 三、indentWidth 寬度計算 ──
assertEq('indentWidth 空字串為 0', logic.indentWidth('', 4), 0);
assertEq('indentWidth 4 空格為 4', logic.indentWidth('    ', 4), 4);
assertEq('indentWidth 1 tab (tabSize=4) 為 4', logic.indentWidth('\t', 4), 4);
assertEq('indentWidth 混用 tab 與空格', logic.indentWidth('\t  ', 4), 6);

// ── 四、單獨 } 按 Enter 對齊控制標頭（規格完成標準 2、3；修前無此邏輯會失敗） ──
assertEq(
  'for(...) / 4格{ / 8格x++; / 4格} → 對齊 for（0 格）',
  logic.computeCloseBraceEnterIndent([
    'for(int i=0;i<n;i++)',
    '    {',
    '        x++;',
    '    }',
  ], 3, 4),
  ''
);

assertEq(
  '函式內巢狀 for（for 在 4 格、{ 與 } 在 8 格）→ 對齊 for（4 格）',
  logic.computeCloseBraceEnterIndent([
    'int main()',
    '{',
    '    for(int i=0;i<n;i++)',
    '        {',
    '            x++;',
    '        }',
    '}',
  ], 5, 4),
  '    '
);

assertEq(
  'Tab 縮排：for 在 1 tab、{ 與 } 在 2 tab → 對齊 for（1 tab）',
  logic.computeCloseBraceEnterIndent([
    '\tfor (int i = 0; i < n; i++)',
    '\t\t{',
    '\t\t\tx++;',
    '\t\t}',
  ], 3, 4),
  '\t'
);

assertEq(
  'if(x) / 4格{ / 4格} → 對齊 if（0 格，後續打 else 與 if 對齊）',
  logic.computeCloseBraceEnterIndent([
    'if(x)',
    '    {',
    '    }',
  ], 2, 4),
  ''
);

assertEq(
  'while(ready) / 4格{ / 4格} → 對齊 while（0 格）',
  logic.computeCloseBraceEnterIndent([
    'while(ready)',
    '    {',
    '        step();',
    '    }',
  ], 3, 4),
  ''
);

assertEq(
  'else / 4格{ / 4格} → 對齊 else（0 格）',
  logic.computeCloseBraceEnterIndent([
    'if (a) b();',
    'else',
    '    {',
    '        c();',
    '    }',
  ], 4, 4),
  ''
);

assertEq(
  '控制標頭後含行註解 if (x) // note → 仍對齊 if',
  logic.computeCloseBraceEnterIndent([
    '    if (x) // note',
    '        {',
    '            go();',
    '        }',
  ], 3, 4),
  '    '
);

// 巢狀控制區塊：內層與外層各自對齊自己的標頭
const nestedLines = [
  'for (int i = 0; i < n; i++)',
  '    {',
  '        if (i > 0)',
  '            {',
  '                work();',
  '            }',
  '    }',
];
assertEq('巢狀內層 if 的 } → 對齊內層 if（8 格）', logic.computeCloseBraceEnterIndent(nestedLines, 5, 4), '        ');
assertEq('巢狀外層 for 的 } → 對齊外層 for（0 格）', logic.computeCloseBraceEnterIndent(nestedLines, 6, 4), '');

// 字串、字元常數、單行／區塊註解內的 { } 不干擾配對
const noisyLines = [
  'for (int i = 0; i < n; i++)',
  '    {',
  '        const char *s = "{";',
  "        char c = '}';",
  '        // { fake open',
  '        /* { block',
  '           } comment */',
  '    }',
];
assertEq('findMatchingOpenBraceLine 略過字串與註解內大括號', logic.findMatchingOpenBraceLine(noisyLines, 7), 1);
assertEq('含字串與註解干擾時 } 仍正確對齊 for', logic.computeCloseBraceEnterIndent(noisyLines, 7, 4), '');

// ── 五、不變案例（規格完成標準 4：皆應回傳 null，不介入） ──
assertEq(
  '不變：for(...) { 同行寫法 → null',
  logic.computeCloseBraceEnterIndent([
    'for (int i = 0; i < n; i++) {',
    '    x++;',
    '}',
  ], 2, 4),
  null
);

assertEq(
  '不變：函式 int main() / { / } → null',
  logic.computeCloseBraceEnterIndent([
    'int main()',
    '{',
    '    return 0;',
    '}',
  ], 3, 4),
  null
);

assertEq(
  '不變：函式 int main() / 4格{ / 4格}（非控制標頭）→ null',
  logic.computeCloseBraceEnterIndent([
    'int main()',
    '    {',
    '        return 0;',
    '    }',
  ], 3, 4),
  null
);

assertEq(
  '不變：class Foo / 4格{ / 4格} → null',
  logic.computeCloseBraceEnterIndent([
    'class Foo',
    '    {',
    '    }',
  ], 2, 4),
  null
);

assertEq(
  '不變：for(...) 與 { 同縮排（未內縮）→ null',
  logic.computeCloseBraceEnterIndent([
    'for (int i = 0; i < n; i++)',
    '{',
    '    x++;',
    '}',
  ], 3, 4),
  null
);

assertEq(
  '不變：} 不是單獨一行（後面還有程式碼）→ null',
  logic.computeCloseBraceEnterIndent([
    'for (int i = 0; i < n; i++)',
    '    {',
    '        x++;',
    '    } y++;',
  ], 3, 4),
  null
);

assertEq(
  '找不到配對 { 時 findMatchingOpenBraceLine 回傳 -1',
  logic.findMatchingOpenBraceLine(['    }'], 0),
  -1
);
assertEq(
  '找不到配對 { 時 computeCloseBraceEnterIndent 回傳 null',
  logic.computeCloseBraceEnterIndent(['    }'], 0, 4),
  null
);

// ── 六、既有 controlHeaderPattern 正反回歸 ──
check('controlHeaderPattern 接受合法控制標頭',
  logic.controlHeaderPattern.test('for (int i = 0; i < 3; ++i)') &&
  logic.controlHeaderPattern.test('if (ready && check(value))') &&
  logic.controlHeaderPattern.test('while (ready)') &&
  logic.controlHeaderPattern.test('else'));

check('controlHeaderPattern 拒絕非控制標頭／同行本體／同行大括號',
  !logic.controlHeaderPattern.test('for (x) {') &&
  !logic.controlHeaderPattern.test('for (x) x++;') &&
  !logic.controlHeaderPattern.test('int main()') &&
  !logic.controlHeaderPattern.test('while (x);') &&
  !logic.controlHeaderPattern.test('do { } while (x);'));

console.log(`摘要：C511 共 ${total} 項斷言，通過 ${total - failed} 項，失敗 ${failed} 項`);
process.exit(failed ? 1 : 0);
