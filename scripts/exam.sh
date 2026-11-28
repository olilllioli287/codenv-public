#!/bin/bash
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "$#" -eq 0 ]; then set -- dev; fi
MODE=""
MODE_GIVEN=0
HAS_ONLY=0
HAS_IDS=0
IDS_FILE=""
REQUIRE_SRC=""
RESUME_DIR=""
EXPECT_ARG=""
for arg in "$@"; do
  if [ -n "$EXPECT_ARG" ]; then
    case "$EXPECT_ARG" in
      ids) IDS_FILE="$arg" ;;
      require) REQUIRE_SRC="$arg" ;;
      resume_dir) RESUME_DIR="$arg" ;;
    esac
    EXPECT_ARG=""
    continue
  fi
  case "$arg" in
    --only)
      HAS_ONLY=1
      EXPECT_ARG="only"
      ;;
    --ids)
      HAS_IDS=1
      EXPECT_ARG="ids"
      ;;
    --require)
      EXPECT_ARG="require"
      ;;
    --resume-dir)
      EXPECT_ARG="resume_dir"
      ;;
    --resume-pmset-file|--resume-plan-out|--resume-version)
      EXPECT_ARG="skip"
      ;;
    all|dev|holdout)
      if [ "$MODE_GIVEN" -eq 0 ]; then
        MODE="$arg"
        MODE_GIVEN=1
      fi
      ;;
  esac
done

if ( [[ "$MODE" =~ ^(all|dev|holdout)$ ]] || [ "$HAS_IDS" -eq 1 ] || [ -n "$REQUIRE_SRC" ] ) && [ "$HAS_ONLY" -eq 0 ] && [ -z "${CODENV_HEAVY_HELD:-}" ]; then
  if command -v heavy-lock >/dev/null 2>&1; then
    WORK_SNAP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/codenv-exam-lists.XXXXXX")
    chmod 700 "$WORK_SNAP_DIR"
    HL_PID=""
    cleanup_work_snap() {
      if [ -n "$WORK_SNAP_DIR" ] && [ -d "$WORK_SNAP_DIR" ]; then
        rm -rf "$WORK_SNAP_DIR"
      fi
    }
    forward_hl_signal() {
      local sig="$1" code="$2"
      if [ -n "$HL_PID" ] && kill -0 "$HL_PID" 2>/dev/null; then
        kill -"$sig" "$HL_PID" 2>/dev/null || true
        wait "$HL_PID" 2>/dev/null || true
      fi
      cleanup_work_snap
      exit "$code"
    }
    trap cleanup_work_snap EXIT
    trap 'forward_hl_signal INT 130' INT
    trap 'forward_hl_signal TERM 143' TERM
    trap 'forward_hl_signal HUP 129' HUP

    # 排 heavy-lock 前先將可讀檔案型 --ids／--require 拍成不可變快照，
    # 讓預檢與各階段進鎖後 run.mjs 實際選題共用同一份清單（消除排隊期間改檔 TOCTOU）。
    REWRITTEN_ARGS=()
    EXPECT_RW=""
    SNAP_IDS_DONE=0
    SNAP_REQ_DONE=0
    for arg in "$@"; do
      if [ -n "$EXPECT_RW" ]; then
        if [ "$EXPECT_RW" = "ids" ] && [ "$SNAP_IDS_DONE" -eq 0 ]; then
          if [ -e "$arg" ] && [ ! -f "$arg" ]; then
            echo "錯誤：--ids 必須為一般檔案：$arg" >&2
            cleanup_work_snap
            exit 2
          fi
          if [ -f "$arg" ] && [ -r "$arg" ]; then
            cp -f "$arg" "$WORK_SNAP_DIR/ids.txt"
            SNAP_IDS_DONE=1
            REWRITTEN_ARGS+=("$WORK_SNAP_DIR/ids.txt")
          else
            REWRITTEN_ARGS+=("$arg")
          fi
        elif [ "$EXPECT_RW" = "require" ] && [ "$SNAP_REQ_DONE" -eq 0 ] && [ "$arg" != "all" ]; then
          if [ -e "$arg" ] && [ ! -f "$arg" ]; then
            echo "錯誤：--require 必須為一般檔案或 all：$arg" >&2
            cleanup_work_snap
            exit 2
          fi
          if [ -f "$arg" ] && [ -r "$arg" ]; then
            cp -f "$arg" "$WORK_SNAP_DIR/require.txt"
            SNAP_REQ_DONE=1
            REWRITTEN_ARGS+=("$WORK_SNAP_DIR/require.txt")
          else
            REWRITTEN_ARGS+=("$arg")
          fi
        else
          REWRITTEN_ARGS+=("$arg")
        fi
        EXPECT_RW=""
        continue
      fi
      case "$arg" in
        --ids) EXPECT_RW="ids" ;;
        --require) EXPECT_RW="require" ;;
        --only|--resume-dir|--resume-pmset-file|--resume-plan-out|--resume-version) EXPECT_RW="other" ;;
      esac
      REWRITTEN_ARGS+=("$arg")
    done

    # 以 run.mjs 單一來源選題邏輯預檢：無效參數直接報錯結束，合法則得知是否含 C587 與其他一般題數
    INSPECT_OUT=""
    INSPECT_RC=0
    INSPECT_OUT="$(CODENV_EXAM_INSPECT_SELECTION=1 node "$ROOT/scripts/exam/run.mjs" "${REWRITTEN_ARGS[@]}")" || INSPECT_RC=$?
    if [ "$INSPECT_RC" -ne 0 ]; then
      cleanup_work_snap
      exit "$INSPECT_RC"
    fi
    read -r HAS_C587 OTHER_COUNT _TOTAL_COUNT <<< "$INSPECT_OUT"

    run_under_heavy_lock() {
      "$@" <&0 &
      HL_PID=$!
      local rc=0
      wait "$HL_PID" || rc=$?
      HL_PID=""
      return "$rc"
    }

    if [ "${HAS_C587:-0}" -eq 0 ]; then
      # 不含 C587：整批強制維持 heavy-lock 預設低優先權（含遊戲自動降級）
      HL_RC=0
      run_under_heavy_lock env -u HEAVY_LOCK_PRIORITY heavy-lock --label "exam $* " -- env CODENV_HEAVY_HELD=1 "$ROOT/scripts/exam.sh" "${REWRITTEN_ARGS[@]}" || HL_RC=$?
      cleanup_work_snap
      exit "$HL_RC"
    elif [ "${OTHER_COUNT:-0}" -eq 0 ]; then
      # 僅選到 C587（無其他一般題）：直接用一次正常優先權 heavy-lock 執行
      HL_RC=0
      run_under_heavy_lock env HEAVY_LOCK_PRIORITY=normal heavy-lock --label "exam $* (C587) " -- env CODENV_HEAVY_HELD=1 "$ROOT/scripts/exam.sh" "${REWRITTEN_ARGS[@]}" || HL_RC=$?
      cleanup_work_snap
      exit "$HL_RC"
    else
      # 同時含一般題與 C587：
      #   第一階段：排除 C587 的整批一般題照舊走 heavy-lock 預設低優先權（含遊戲自動降級），結束後釋放鎖；
      #   第二階段：獨立再取一次 heavy-lock（HEAVY_LOCK_PRIORITY=normal）只跑 C587；
      #   最後合併兩階段通過／失敗／略過／續跑與歷史紀錄為單一總結。
      OUTER_RESUME_PRE_OFFSET=0
      if [ -n "$RESUME_DIR" ]; then
        OUTER_RESUME_PRE_OFFSET="$(node "$ROOT/scripts/exam/resume.mjs" offset --resume-dir "$RESUME_DIR" 2>/dev/null || echo 0)"
      fi
      SPLIT_STARTED_AT="$(node -e 'process.stdout.write(new Date().toISOString())')"
      SPLIT_RUN_ID="${SPLIT_STARTED_AT}-$$"
      BATCH_JSON="$WORK_SNAP_DIR/split-batch.json"
      C587_JSON="$WORK_SNAP_DIR/split-c587.json"

      P1_RC=0
      run_under_heavy_lock env -u HEAVY_LOCK_PRIORITY heavy-lock --label "exam $* " -- env \
        CODENV_HEAVY_HELD=1 \
        CODENV_EXAM_SPLIT_ROLE=batch \
        CODENV_EXAM_SPLIT_OUT="$BATCH_JSON" \
        CODENV_EXAM_SPLIT_STARTED_AT="$SPLIT_STARTED_AT" \
        CODENV_EXAM_SPLIT_RUN_ID="$SPLIT_RUN_ID" \
        "$ROOT/scripts/exam.sh" "${REWRITTEN_ARGS[@]}" || P1_RC=$?

      if [ "$P1_RC" -eq 129 ] || [ "$P1_RC" -eq 130 ] || [ "$P1_RC" -eq 143 ]; then
        cleanup_work_snap
        exit "$P1_RC"
      fi
      if [ ! -f "$BATCH_JSON" ]; then
        echo "錯誤：第一階段一般題考卷未產出結果（結束碼 ${P1_RC}），中止合併。" >&2
        cleanup_work_snap
        if [ "$P1_RC" -ne 0 ]; then
          exit "$P1_RC"
        fi
        exit 1
      fi

      P2_RC=0
      run_under_heavy_lock env HEAVY_LOCK_PRIORITY=normal heavy-lock --label "exam $* (C587) " -- env \
        CODENV_HEAVY_HELD=1 \
        CODENV_EXAM_SPLIT_ROLE=c587 \
        CODENV_EXAM_SPLIT_OUT="$C587_JSON" \
        CODENV_EXAM_SPLIT_STARTED_AT="$SPLIT_STARTED_AT" \
        CODENV_EXAM_SPLIT_RUN_ID="$SPLIT_RUN_ID" \
        "$ROOT/scripts/exam.sh" "${REWRITTEN_ARGS[@]}" || P2_RC=$?

      if [ "$P2_RC" -eq 129 ] || [ "$P2_RC" -eq 130 ] || [ "$P2_RC" -eq 143 ]; then
        cleanup_work_snap
        exit "$P2_RC"
      fi

      if [ -f "${BATCH_JSON}.sweep-fail" ] || [ -f "${C587_JSON}.sweep-fail" ]; then
        if [ -n "$RESUME_DIR" ]; then
          set +e
          node "$ROOT/scripts/exam/resume.mjs" rollback --resume-dir "$RESUME_DIR" --offset "$OUTER_RESUME_PRE_OFFSET" --invalidate
          set -e
        fi
      fi

      MERGE_RC=0
      CODENV_EXAM_SPLIT_MERGE=1 node "$ROOT/scripts/exam/run.mjs" "$BATCH_JSON" "$C587_JSON" "$P1_RC" "$P2_RC" || MERGE_RC=$?
      cleanup_work_snap
      exit "$MERGE_RC"
    fi
  fi
fi

EXAM_START_EPOCH=$(date +%s)
PREF_SWEEP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/codenv-exam-prefs-sweep.XXXXXX")
PREF_SWEEP_BEGUN=0
EXAM_CHILD_PID=""
CLEANUP_DONE=0
SWEEP_STATUS=0
RESUME_PRE_OFFSET=0

if [ -n "$RESUME_DIR" ]; then
  RESUME_PRE_OFFSET="$(node "$ROOT/scripts/exam/resume.mjs" offset --resume-dir "$RESUME_DIR" 2>/dev/null || echo 0)"
fi

cleanup_exam_defaults() {
  if [ "$CLEANUP_DONE" -eq 1 ]; then
    return
  fi
  CLEANUP_DONE=1

  if [ -n "$EXAM_CHILD_PID" ] && kill -0 "$EXAM_CHILD_PID" 2>/dev/null; then
    wait "$EXAM_CHILD_PID" 2>/dev/null || true
  fi

  if [ "$PREF_SWEEP_BEGUN" -eq 1 ]; then
    if ! python3 -B "$ROOT/scripts/exam/clean-test-defaults.py" --apply --since "$EXAM_START_EPOCH"; then
      echo "警告：clean-test-defaults.py 清理未完成（詳見上方輸出）。" >&2
    fi

    if [ -d "$PREF_SWEEP_DIR" ]; then
      set +e
      "$ROOT/scripts/exam/prefs-sweep" end "$PREF_SWEEP_DIR"
      SWEEP_STATUS=$?
      set -e
    fi
  fi

  # 規格 A.1：prefs-sweep 失敗時，撤銷本輪新增的 results 行並作廢整份存檔（含 --only 重跑與 0 題實跑）
  if [ "$SWEEP_STATUS" -ne 0 ]; then
    if [ -n "${CODENV_EXAM_SPLIT_OUT:-}" ]; then
      printf '1\n' > "${CODENV_EXAM_SPLIT_OUT}.sweep-fail" 2>/dev/null || true
    fi
    if [ -n "$RESUME_DIR" ]; then
      set +e
      node "$ROOT/scripts/exam/resume.mjs" rollback --resume-dir "$RESUME_DIR" --offset "$RESUME_PRE_OFFSET" --invalidate
      echo "錯誤：prefs-sweep 失敗，已撤銷本輪寫入的續跑紀錄並作廢存檔。" >&2
      set -e
    else
      echo "錯誤：prefs-sweep 失敗（退出碼 ${SWEEP_STATUS}）。" >&2
    fi
  fi

  if [ -d "$PREF_SWEEP_DIR" ]; then
    rm -rf "$PREF_SWEEP_DIR"
  fi
}

handle_exam_signal() {
  local sig="$1"
  if [ -n "$EXAM_CHILD_PID" ] && kill -0 "$EXAM_CHILD_PID" 2>/dev/null; then
    kill -"$sig" "$EXAM_CHILD_PID" 2>/dev/null || true
    wait "$EXAM_CHILD_PID" 2>/dev/null || true
  fi
  cleanup_exam_defaults
  if [ "$sig" = "INT" ]; then
    exit 130
  else
    exit 143
  fi
}

trap cleanup_exam_defaults EXIT
trap 'handle_exam_signal INT' INT
trap 'handle_exam_signal TERM' TERM

"$ROOT/scripts/exam/prefs-sweep" begin "$PREF_SWEEP_DIR"
PREF_SWEEP_BEGUN=1

EXAM_STATUS=0
node "$ROOT/scripts/exam/run.mjs" "$@" &
EXAM_CHILD_PID=$!
set +e
wait "$EXAM_CHILD_PID"
EXAM_STATUS=$?
set -e
EXAM_CHILD_PID=""

cleanup_exam_defaults

if [ "$EXAM_STATUS" -ne 0 ]; then
  exit "$EXAM_STATUS"
fi
exit "$SWEEP_STATUS"
