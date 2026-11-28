#!/bin/bash
# 管理出版考卷斷點續跑存檔：
#   scripts/release-resume.sh status <版本號>
#   scripts/release-resume.sh clean <版本號>
# 存檔根目錄預設 ~/Library/Caches/codenv-release-resume（可用 CODENV_RELEASE_RESUME_DIR 覆寫）。
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
USAGE="用法：scripts/release-resume.sh {status|clean} <版本號（例如 00.08.10）>"

if [ "$#" -ne 2 ]; then
    echo "$USAGE" >&2
    exit 2
fi

ACTION="$1"
VER="$2"

if [[ ! "$VER" =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]]; then
    echo "錯誤：版本號格式須為 XX.XX.XX（收到：${VER}）" >&2
    exit 2
fi

BASE="${CODENV_RELEASE_RESUME_DIR:-$HOME/Library/Caches/codenv-release-resume}"
TARGET="$BASE/$VER"
LOCK_DIR="$BASE/.lock-$VER"

case "$ACTION" in
    status)
        node "$ROOT/scripts/exam/resume.mjs" status --resume-dir "$TARGET"
        ;;
    clean)
        if [ ! -e "$TARGET" ] && [ ! -d "$LOCK_DIR" ]; then
            echo "無須清理：找不到版本 ${VER} 的續跑存檔（${TARGET}）"
            exit 0
        fi
        mkdir -p -m 700 "$BASE"
        LOCK_ACQUIRED=0
        cleanup_lock() {
            if [ "$LOCK_ACQUIRED" = 1 ]; then
                python3 -B "$ROOT/scripts/exam/resume-lock.py" release --lock-dir "$LOCK_DIR" --pid "$$" 2>/dev/null || true
            fi
        }
        trap cleanup_lock EXIT

        if ! python3 -B "$ROOT/scripts/exam/resume-lock.py" acquire --lock-dir "$LOCK_DIR" --pid "$$" --version "$VER" --action clean; then
            exit 1
        fi
        LOCK_ACQUIRED=1
        if [ -L "$TARGET" ]; then
            echo "錯誤：目標路徑不可是符號連結：${TARGET}" >&2
            exit 1
        fi
        rm -rf "$TARGET"
        echo "已清理版本 ${VER} 的續跑存檔：${TARGET}"
        ;;
    *)
        echo "錯誤：不支援的子指令 ${ACTION}" >&2
        echo "$USAGE" >&2
        exit 2
        ;;
esac
