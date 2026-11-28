#!/bin/bash
# swift test 包裝：跑完清掉單測留下的偏好 suite（cfprefsd 會在測試結束後才非同步寫檔，測試內刪不乾淨）。
# 用法：scripts/swift-test.sh [swift test 參數…]；結束碼沿用 swift test。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
START=$(date +%s)
swift test --disable-sandbox "$@"
rc=$?
sleep 2
python3 "$ROOT/scripts/exam/clean-test-defaults.py" --apply --since "$START" || echo "（偏好清理失敗，不影響測試結果）" >&2
exit $rc
