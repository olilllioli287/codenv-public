#!/bin/bash
# 純邏輯隔離測試：驗證 release-select.mjs 的基準 tag 選法（--exclude-tag、跳過 HEAD 與未推遠端標籤、離線降級、空 diff 警告、無基準 tag 報錯）與 release.sh 呼叫契約。
# 用法：bash scripts/exam/release-select-base-test.sh [<案例 ID> <repo 根目錄>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
if [ $# -ge 2 ]; then
    ROOT="$2"
else
    ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
fi

T="$(mktemp -d /private/tmp/codenv-test/relsel-base-test.XXXXXX 2>/dev/null || mktemp -d /private/tmp/relsel-base-test.XXXXXX)"
trap 'rm -rf "$T"' EXIT

export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0

PASS_COUNT=0
FAIL_COUNT=0

pass_msg() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "通過：$1"
}

fail_msg() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo "失敗：$1" >&2
}

assert_contains() {
    local label="$1" file="$2" needle="$3"
    if grep -Fq -- "$needle" "$file"; then
        pass_msg "$label"
    else
        fail_msg "${label}（缺少：${needle}；實際輸出：$(cat "$file")）"
    fi
}

setup_repo() {
    local name="$1"
    local dir="$T/$name"
    local repo="$dir/repo"
    local bare="$dir/origin.git"
    mkdir -p "$repo/scripts/exam/dev" "$repo/scripts/exam/holdout" "$repo/Sources"
    git init -q --bare -b main "$bare"
    git init -q -b main "$repo"
    git -C "$repo" config user.name "test"
    git -C "$repo" config user.email "test@example.invalid"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config tag.gpgsign false
    git -C "$repo" remote add origin "$bare"

    cp "$ROOT/scripts/exam/release-select.mjs" "$repo/scripts/exam/release-select.mjs"
    cat > "$repo/scripts/exam/dev/cases.json" <<'JSON'
[
  {"id": "T01", "name": "App邏輯題", "files": ["Sources/App.swift"]},
  {"id": "T02", "name": "必跑題", "files": ["README.md"]},
  {"id": "T03", "name": "冒煙題", "files": ["Other.swift"]}
]
JSON
    printf '[]\n' > "$repo/scripts/exam/holdout/cases.json"
    printf 'T02\n' > "$repo/scripts/exam/release-required.txt"
    printf 'T03\n' > "$repo/scripts/exam/release-smoke.txt"
    : > "$repo/scripts/exam/release-select-ignore.txt"
    printf '// v0\n' > "$repo/Sources/App.swift"
    printf 'readme\n' > "$repo/README.md"
    printf '// other\n' > "$repo/Other.swift"

    git -C "$repo" add .
    git -C "$repo" commit -qm "initial"
    echo "$repo"
}

run_select() {
    local repo="$1" out="$2" err="$3" ids="$4" summary="$5"
    shift 5
    (cd "$repo" && node scripts/exam/release-select.mjs --ids-output "$ids" --summary-output "$summary" "$@") >"$out" 2>"$err"
}

assert_summary_json() {
    local label="$1" summary="$2" expr="$3"
    if node -e '
        const fs = require("node:fs");
        const s = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const fn = new Function("s", `return (${process.argv[2]});`);
        if (!fn(s)) {
            console.error("實際 summary：", JSON.stringify(s));
            process.exit(1);
        }
    ' "$summary" "$expr"; then
        pass_msg "$label"
    else
        fail_msg "$label"
    fi
}

# 1. 主場景：v00.09.01 在 origin → 改 Sources/App.swift commit → 本機 v00.09.02 指向 HEAD（遠端無）
REPO1="$(setup_repo case1)"
git -C "$REPO1" tag -a v00.09.01 -m "v00.09.01"
git -C "$REPO1" push -q origin main v00.09.01
printf '// v2\n' >> "$REPO1/Sources/App.swift"
git -C "$REPO1" add Sources/App.swift
git -C "$REPO1" commit -qm "change App.swift"
git -C "$REPO1" tag -a v00.09.02 -m "v00.09.02"

if run_select "$REPO1" "$T/c1.out" "$T/c1.err" "$T/c1.ids" "$T/c1.json" --exclude-tag v00.09.02; then
    pass_msg "1. 主場景（--exclude-tag v00.09.02）結束碼為 0"
else
    fail_msg "1. 主場景（--exclude-tag v00.09.02）應成功卻失敗：$(cat "$T/c1.err")"
fi
assert_contains "1. 主場景 stdout 顯示基準 v00.09.01" "$T/c1.out" "基準 tag：v00.09.01"
assert_contains "1. 主場景 stdout 顯示改動檔 1 個" "$T/c1.out" "改動檔 1 個"
assert_contains "1. 主場景 stdout 顯示受影響題 1 題" "$T/c1.out" "受影響題 1 題："
assert_summary_json "1. 主場景 summary 欄位與內容正確" "$T/c1.json" \
    's.baseTag === "v00.09.01" && s.excludedTag === "v00.09.02" && s.remoteChecked === true && Array.isArray(s.changedFiles) && s.changedFiles.length === 1 && s.changedFiles[0] === "Sources/App.swift" && s.affectedCount === 1 && s.smokeCount === 1 && s.requiredCount === 1 && s.fastCount === 3 && s.fullCount === 3 && JSON.stringify(s.selectedIds) === JSON.stringify(["T01","T02","T03"]) && Array.isArray(s.ignoredChangedFiles) && Array.isArray(s.uncoveredChangedFiles) && typeof s.head === "string" && s.head.length === 40'

# 2. 不加 --exclude-tag，但 v00.09.02 指向 HEAD 且遠端沒有 → 規則 (b)+(c) 仍選到 v00.09.01
if run_select "$REPO1" "$T/c2.out" "$T/c2.err" "$T/c2.ids" "$T/c2.json"; then
    pass_msg "2. 無 --exclude-tag 但 v00.09.02 指向 HEAD 且僅在本機 → 結束碼為 0"
else
    fail_msg "2. 無 --exclude-tag 應成功卻失敗：$(cat "$T/c2.err")"
fi
assert_summary_json "2. 規則 (b)+(c) 仍選 v00.09.01 且 excludedTag=null" "$T/c2.json" \
    's.baseTag === "v00.09.01" && s.excludedTag === null && s.remoteChecked === true && s.affectedCount === 1'

# 3. 規則 (a) 獨立驗證：兩個都在 origin 且在 HEAD 之前的 tag（v00.09.00, v00.09.01），排除 v00.09.01 → 選 v00.09.00
REPO3="$(setup_repo case3)"
git -C "$REPO3" tag -a v00.09.00 -m "v00.09.00"
printf '// c1\n' >> "$REPO3/Other.swift"
git -C "$REPO3" add Other.swift
git -C "$REPO3" commit -qm "c1"
git -C "$REPO3" tag -a v00.09.01 -m "v00.09.01"
printf '// c2\n' >> "$REPO3/Sources/App.swift"
git -C "$REPO3" add Sources/App.swift
git -C "$REPO3" commit -qm "c2"
git -C "$REPO3" push -q origin main v00.09.00 v00.09.01
if run_select "$REPO3" "$T/c3.out" "$T/c3.err" "$T/c3.ids" "$T/c3.json" --exclude-tag v00.09.01; then
    pass_msg "3. 規則 (a) 排除 v00.09.01 結束碼為 0"
else
    fail_msg "3. 規則 (a) 應成功卻失敗：$(cat "$T/c3.err")"
fi
assert_summary_json "3. 規則 (a) 跳過遠端可達的 v00.09.01 選到 v00.09.00" "$T/c3.json" \
    's.baseTag === "v00.09.00" && s.excludedTag === "v00.09.01" && s.remoteChecked === true && s.changedFiles.includes("Sources/App.swift") && s.changedFiles.includes("Other.swift")'

# 4. 規則 (b) 獨立驗證：v00.09.02 已推上 origin，但仍指向 HEAD，且不傳 --exclude-tag → 跳過 v00.09.02 選 v00.09.01
git -C "$REPO1" push -q origin v00.09.02
if run_select "$REPO1" "$T/c4.out" "$T/c4.err" "$T/c4.ids" "$T/c4.json"; then
    pass_msg "4. 規則 (b) 遠端已有同 HEAD 標籤仍跳過 → 結束碼為 0"
else
    fail_msg "4. 規則 (b) 應成功卻失敗：$(cat "$T/c4.err")"
fi
assert_summary_json "4. 規則 (b) 跳過指向 HEAD 的遠端標籤 v00.09.02 選到 v00.09.01" "$T/c4.json" \
    's.baseTag === "v00.09.01" && s.remoteChecked === true && s.affectedCount === 1'

# 5. 規則 (c) 獨立驗證：有不在 HEAD 的本機標籤 v00.09.02-local（遠端無）→ 跳過它選到遠端有的 v00.09.01
REPO5="$(setup_repo case5)"
git -C "$REPO5" tag -a v00.09.01 -m "v00.09.01"
git -C "$REPO5" push -q origin main v00.09.01
printf '// c1\n' >> "$REPO5/Other.swift"
git -C "$REPO5" add Other.swift
git -C "$REPO5" commit -qm "c1"
git -C "$REPO5" tag -a v00.09.02-local -m "local only"
printf '// c2\n' >> "$REPO5/Sources/App.swift"
git -C "$REPO5" add Sources/App.swift
git -C "$REPO5" commit -qm "c2"
if run_select "$REPO5" "$T/c5.out" "$T/c5.err" "$T/c5.ids" "$T/c5.json"; then
    pass_msg "5. 規則 (c) 跳過僅存在本機的標籤 → 結束碼為 0"
else
    fail_msg "5. 規則 (c) 應成功卻失敗：$(cat "$T/c5.err")"
fi
assert_summary_json "5. 規則 (c) 跳過 v00.09.02-local 選到 v00.09.01" "$T/c5.json" \
    's.baseTag === "v00.09.01" && s.remoteChecked === true && s.changedFiles.includes("Sources/App.swift") && s.changedFiles.includes("Other.swift")'

# 6. 離線情境：origin 指向不存在路徑 → 不中止、remoteChecked=false、印提醒、仍套用 (a)/(b)
git -C "$REPO5" tag -a v00.09.03-head -m "head tag"
git -C "$REPO5" remote set-url origin "/private/tmp/nonexistent-origin-$$"
if run_select "$REPO5" "$T/c6.out" "$T/c6.err" "$T/c6.ids" "$T/c6.json"; then
    pass_msg "6. 離線（origin 無法連線）不中止，結束碼為 0"
else
    fail_msg "6. 離線應不中止卻失敗：$(cat "$T/c6.err")"
fi
assert_contains "6. 離線 stdout 印出提醒" "$T/c6.out" "遠端無法連線，未檢查標籤是否已推上遠端"
assert_summary_json "6. 離線 remoteChecked=false 且仍跳過 HEAD 標籤選到 v00.09.02-local" "$T/c6.json" \
    's.remoteChecked === false && s.baseTag === "v00.09.02-local"'

# 7. 空 diff 警告：基準 tag 到 HEAD 沒有改動檔（empty commit）→ 不中止、印警告
REPO7="$(setup_repo case7)"
git -C "$REPO7" tag -a v00.09.01 -m "v00.09.01"
git -C "$REPO7" push -q origin main v00.09.01
git -C "$REPO7" commit --allow-empty -qm "empty commit"
if run_select "$REPO7" "$T/c7.out" "$T/c7.err" "$T/c7.ids" "$T/c7.json"; then
    pass_msg "7. 空 diff 不中止，結束碼為 0"
else
    fail_msg "7. 空 diff 應不中止卻失敗：$(cat "$T/c7.err")"
fi
assert_contains "7. 空 diff 印出警告" "$T/c7.out" "基準 tag 到 HEAD 沒有改動檔：快速模式只會跑必跑與冒煙題"
assert_summary_json "7. 空 diff summary 正確" "$T/c7.json" \
    's.baseTag === "v00.09.01" && s.changedFiles.length === 0 && s.affectedCount === 0'

# 8a. 只有指向 HEAD 的標籤 → 降級：改用該標籤並印警告，不中止（離線測試的假 repo、第一次出版）
REPO8A="$(setup_repo case8a)"
git -C "$REPO8A" tag -a v00.09.01 -m "head only"
git -C "$REPO8A" push -q origin main v00.09.01
if run_select "$REPO8A" "$T/c8a.out" "$T/c8a.err" "$T/c8a.ids" "$T/c8a.json"; then
    pass_msg "8a. 只有指向 HEAD 的標籤 → 降級不中止"
else
    fail_msg "8a. 只有指向 HEAD 的標籤應降級卻失敗：$(cat "$T/c8a.err")"
fi
assert_contains "8a. 印出降級警告" "$T/c8a.out" "改用指向 HEAD 的標籤"
assert_summary_json "8a. summary 標示 usedHeadFallback" "$T/c8a.json" 's.baseTag === "v00.09.01" && s.usedHeadFallback === true'

# 8b. 完全沒有 v* 標籤 → 非零碼
REPO8B="$(setup_repo case8b)"
git -C "$REPO8B" push -q origin main
rc8b=0
run_select "$REPO8B" "$T/c8b.out" "$T/c8b.err" "$T/c8b.ids" "$T/c8b.json" || rc8b=$?
if [ "$rc8b" -ne 0 ]; then
    pass_msg "8b. 完全沒有 v* 標籤 → 非零結束碼（${rc8b}）"
else
    fail_msg "8b. 完全沒有 v* 標籤應報錯卻成功"
fi
assert_contains "8b. 報錯訊息明確" "$T/c8b.err" "release-select 錯誤："

# 8c. 只有本機歷史標籤且 origin 沒有任何標籤 → 當成未檢查遠端，降級不中止
REPO8C="$(setup_repo case8c)"
git -C "$REPO8C" tag -a v00.09.01 -m "local only"
printf '// c1\n' >> "$REPO8C/Sources/App.swift"
git -C "$REPO8C" add Sources/App.swift
git -C "$REPO8C" commit -qm "after local tag"
git -C "$REPO8C" push -q origin main
if run_select "$REPO8C" "$T/c8c.out" "$T/c8c.err" "$T/c8c.ids" "$T/c8c.json"; then
    pass_msg "8c. origin 無任何標籤 → 降級不中止"
else
    fail_msg "8c. origin 無任何標籤應降級卻失敗：$(cat "$T/c8c.err")"
fi
assert_summary_json "8c. 選到本機 v00.09.01 且 remoteChecked=false" "$T/c8c.json" 's.baseTag === "v00.09.01" && s.remoteChecked === false'

# 9. release.sh 靜態契約檢查
if bash -n "$ROOT/release.sh"; then
    pass_msg "9. release.sh 語法檢查通過"
else
    fail_msg "9. release.sh 語法檢查失敗"
fi
if grep -Fq -- 'node scripts/exam/release-select.mjs --exclude-tag "$TAG"' "$ROOT/release.sh"; then
    pass_msg "9. release.sh 呼叫 release-select.mjs 已帶 --exclude-tag \"\$TAG\""
else
    fail_msg "9. release.sh 呼叫 release-select.mjs 未帶 --exclude-tag \"\$TAG\""
fi

echo "總計：通過 ${PASS_COUNT} 項，失敗 ${FAIL_COUNT} 項"
[ "$FAIL_COUNT" -eq 0 ]
