#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$ROOT_DIR/release.sh"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codenv-gate-selftest.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT

cat > "$TEST_DIR/fake-zero.sh" <<'SH'
#!/bin/sh
printf '%s\n' '總結：通過 0、失敗 0、略過 0（dev）'
exit 0
SH
cat > "$TEST_DIR/fake-no-summary.sh" <<'SH'
#!/bin/sh
printf '%s\n' '假考卷輸出，但沒有總結'
exit 0
SH
chmod +x "$TEST_DIR/fake-zero.sh" "$TEST_DIR/fake-no-summary.sh"
"$TEST_DIR/fake-zero.sh" > "$TEST_DIR/zero.log"
"$TEST_DIR/fake-no-summary.sh" > "$TEST_DIR/missing.log"
printf '%s\n' '總結：通過 5、失敗 0' > "$TEST_DIR/pass.log"
printf '%s\n' '總結：通過 3、失敗 1、略過 0（dev）' > "$TEST_DIR/fail.log"
printf '%s\n' '總結：通過 0、失敗 0、略過 0（前一輪）' '總結：通過 7、失敗 0、略過 0（最後一輪）' > "$TEST_DIR/multi-summary.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 2' > "$TEST_DIR/skip-no-suffix.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 2（全套）' > "$TEST_DIR/skip-with-suffix.log"

# E 節續跑判準測試
printf '%s\n' '總結：通過 0、失敗 0、略過 0（dev；必跑 5 題）' '續跑：沿用 0、實跑 0' > "$TEST_DIR/resume-zero.log"
printf '%s\n' '總結：通過 0、失敗 0、略過 0（dev；必跑 5 題）' '續跑：沿用 5、實跑 0' > "$TEST_DIR/resume-all.log"
printf '%s\n' '總結：通過 2、失敗 0、略過 0（dev；必跑 5 題）' '續跑：沿用 1、實跑 2' > "$TEST_DIR/resume-short.log"
printf '%s\n' '總結：通過 3、失敗 0、略過 0（dev；必跑 5 題）' '續跑：沿用 2、實跑 3' > "$TEST_DIR/resume-partial-ok.log"
printf '%s\n' '總結：通過 2、失敗 1、略過 0（dev；必跑 5 題）' '續跑：沿用 2、實跑 3' > "$TEST_DIR/resume-partial-fail.log"
printf '%s\n' '總結：通過 2、失敗 0、略過 0（dev）' '續跑：沿用 3、實跑 9' > "$TEST_DIR/resume-mismatch-ran.log"
printf '%s\n' '總結：通過 2、失敗 0、略過 0（dev）' '續跑：格式壞掉' > "$TEST_DIR/resume-bad-line.log"

check_case() {
    local name="$1" expected="$2" file="$3" expected_sel="${4:-}" expected_kind="${5:-}" actual
    if release_exam_verdict "$file" "$expected_sel"; then actual=0; else actual=$?; fi
    printf 'CASE %s actual=%s kind=%s expected=%s\n' "$name" "$actual" "$RELEASE_EXAM_VERDICT_KIND" "$expected"
    [[ "$actual" -eq "$expected" ]]
    if [[ -n "$expected_kind" ]]; then
        [[ "$RELEASE_EXAM_VERDICT_KIND" == "$expected_kind" ]]
    fi
}

check_case pass5_fail0 0 "$TEST_DIR/pass.log" "" "ok"
check_case zero_tests 1 "$TEST_DIR/zero.log" "" "zero"
check_case missing_summary 1 "$TEST_DIR/missing.log" "" "missing"
check_case pass3_fail1 1 "$TEST_DIR/fail.log" "" "failed"
check_case multi_summary_last_pass 0 "$TEST_DIR/multi-summary.log" "" "ok"
check_case skip_no_suffix 0 "$TEST_DIR/skip-no-suffix.log" "" "ok"
check_case skip_with_suffix 0 "$TEST_DIR/skip-with-suffix.log" "" "ok"
check_case resume_zero_0_0 1 "$TEST_DIR/resume-zero.log" "5" "zero"
check_case resume_all_5_of_5 0 "$TEST_DIR/resume-all.log" "5" "reused_all"
check_case resume_all_5_of_6_short 1 "$TEST_DIR/resume-all.log" "6" "incomplete"
check_case resume_short_3_of_5 1 "$TEST_DIR/resume-short.log" "5" "incomplete"
check_case resume_partial_ok_5_of_5 0 "$TEST_DIR/resume-partial-ok.log" "5" "ok"
check_case resume_partial_fail 1 "$TEST_DIR/resume-partial-fail.log" "5" "failed"
check_case resume_mismatch_ran 1 "$TEST_DIR/resume-mismatch-ran.log" "5" "invalid"
check_case resume_bad_line 1 "$TEST_DIR/resume-bad-line.log" "5" "invalid"

# 第 2 輪新增：has_resume==1 時 expected_selected 必填；單一來源「應跑：N」對帳與 FULL 略過
check_case resume_missing_expected 1 "$TEST_DIR/resume-all.log" "" "invalid"
check_case resume_zero_missing_expected 1 "$TEST_DIR/resume-zero.log" "" "invalid"
check_case resume_bad_expected_zero 1 "$TEST_DIR/resume-all.log" "0" "invalid"
check_case resume_bad_expected_alpha 1 "$TEST_DIR/resume-all.log" "abc" "invalid"
check_case no_resume_bad_expected_zero 1 "$TEST_DIR/pass.log" "0" "invalid"

printf '%s\n' '總結：通過 5、失敗 0、略過 9（dev；必跑 2 題）' '應跑：5' '續跑：沿用 0、實跑 5' > "$TEST_DIR/full-skip9-ok.log"
printf '%s\n' '總結：通過 0、失敗 0、略過 9（dev；必跑 2 題）' '應跑：5' '續跑：沿用 5、實跑 0' > "$TEST_DIR/full-skip9-reused.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 0（dev；必跑 2 題）' '續跑：沿用 0、實跑 5' > "$TEST_DIR/extract-missing-runnable.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 0（dev；必跑 2 題）' '應跑：0' '續跑：沿用 0、實跑 5' > "$TEST_DIR/extract-runnable-zero.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 0（dev；必跑 2 題）' '應跑：abc' '續跑：沿用 0、實跑 5' > "$TEST_DIR/extract-runnable-alpha.log"
printf '%s\n' '總結：通過 5、失敗 0、略過 0（dev；必跑 2 題）' '應跑：6' '續跑：沿用 0、實跑 5' > "$TEST_DIR/extract-runnable-gt.log"
printf '%s\n' '總結：通過 1、失敗 0、略過 4（dev；必跑 2 題）' '應跑：1' '續跑：沿用 0、實跑 1' > "$TEST_DIR/extract-runnable-lt-req.log"
printf '%s\n' '總結：通過 3、失敗 0、略過 0（dev；必跑 2 題）' '應跑：3' '續跑：沿用 0、實跑 3' > "$TEST_DIR/extract-runnable-sum-mismatch.log"
printf '%s\n' '總結：通過 1、失敗 0、略過 0（替身）' > "$TEST_DIR/legacy-stub.log"

check_extract_and_verdict() {
    local name="$1" expected="$2" file="$3" selected_total="$4" required_total="$5" require_line="$6" expected_kind="$7" actual
    RELEASE_EXAM_VERDICT_KIND=""
    if release_exam_extract_expected "$file" "$selected_total" "$required_total" "$require_line"; then
        if release_exam_verdict "$file" "$RELEASE_EXAM_EXPECTED_RUNNABLE"; then actual=0; else actual=$?; fi
    else
        actual=1
    fi
    printf 'CASE %s actual=%s kind=%s expected=%s\n' "$name" "$actual" "$RELEASE_EXAM_VERDICT_KIND" "$expected"
    [[ "$actual" -eq "$expected" ]]
    [[ "$RELEASE_EXAM_VERDICT_KIND" == "$expected_kind" ]]
}

check_extract_and_verdict full_skip9_ok 0 "$TEST_DIR/full-skip9-ok.log" "14" "2" "1" "ok"
check_extract_and_verdict full_skip9_reused_all 0 "$TEST_DIR/full-skip9-reused.log" "14" "2" "1" "reused_all"
check_extract_and_verdict extract_missing_runnable_resume 1 "$TEST_DIR/extract-missing-runnable.log" "5" "2" "1" "invalid"
check_extract_and_verdict extract_runnable_zero 1 "$TEST_DIR/extract-runnable-zero.log" "5" "2" "1" "invalid"
check_extract_and_verdict extract_runnable_alpha 1 "$TEST_DIR/extract-runnable-alpha.log" "5" "2" "1" "invalid"
check_extract_and_verdict extract_runnable_gt_selected 1 "$TEST_DIR/extract-runnable-gt.log" "5" "2" "1" "invalid"
check_extract_and_verdict extract_runnable_lt_required 1 "$TEST_DIR/extract-runnable-lt-req.log" "5" "2" "1" "invalid"
check_extract_and_verdict extract_runnable_sum_mismatch 1 "$TEST_DIR/extract-runnable-sum-mismatch.log" "5" "2" "1" "invalid"
check_extract_and_verdict legacy_stub_no_resume_ok 0 "$TEST_DIR/legacy-stub.log" "50" "12" "0" "ok"
