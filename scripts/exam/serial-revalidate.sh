#!/bin/bash
# 重驗 serial 標記：把一組題（預設 release-select 的出版選題）用 EXAM_IGNORE_SERIAL=1 並行連跑 N 輪，
# 每題統計通過次數。用法：
#   EXAM_APP=<測試用 codenv.app> scripts/exam/serial-revalidate.sh <ids檔> [輪數=3] [EXAM_JOBS=4] [輸出資料夾]
# 結果：<輸出資料夾>/round-N.log（每輪完整輸出）、summary.tsv（案例 \t 通過輪數 \t 失敗輪數 \t 略過輪數 \t 目前是否 serial）。
# REVALIDATE_IGNORE_SERIAL=0 時照 cases.json 現行 serial 標記跑（驗收新標記用）。
# 只給重驗用，不是正式考卷；不要外包 heavy-lock（exam.sh 自己會拿）。
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/../.."
IDS="${1:?用法：serial-revalidate.sh <ids檔> [輪數] [EXAM_JOBS] [輸出資料夾]}"
ROUNDS="${2:-3}"; JOBS="${3:-4}"; OUT="${4:-/private/tmp/codenv-test/serial-revalidate}"
: "${EXAM_APP:?要設 EXAM_APP=<測試用 codenv.app>}"
mkdir -p "$OUT"
for r in $(seq 1 "$ROUNDS"); do
  start=$(date +%s)
  EXAM_IGNORE_SERIAL="${REVALIDATE_IGNORE_SERIAL:-1}" EXAM_JOBS="$JOBS" EXAM_HISTORY_FILE="$OUT/history-$r.json" \
    CODENV_TEST_AGY_BIN="${CODENV_TEST_AGY_BIN:-$HERE/fake-agy-noop}" \
    scripts/exam.sh --ids "$IDS" --require scripts/exam/release-required.txt > "$OUT/round-$r.log" 2>&1
  echo "round $r exit=$? seconds=$(( $(date +%s) - start ))" | tee -a "$OUT/rounds.txt"
done
python3 - "$OUT" "$ROUNDS" <<'PY'
import json,re,sys,collections
out,rounds=sys.argv[1],int(sys.argv[2])
cases={c["id"]:c for c in json.load(open("scripts/exam/dev/cases.json"))}
st=collections.defaultdict(lambda:[0,0,0])
for r in range(1,rounds+1):
    for line in open(f"{out}/round-{r}.log",encoding="utf-8",errors="replace"):
        m=re.match(r"^(通過|失敗|略過) ([A-Za-z]+\d+)\b",line)
        if m: st[m.group(2)][{"通過":0,"失敗":1,"略過":2}[m.group(1)]]+=1
with open(f"{out}/summary.tsv","w") as f:
    for cid in sorted(st,key=lambda s:(re.sub(r"\d","",s),int(re.sub(r"\D","",s)))):
        p,fl,sk=st[cid]; f.write(f"{cid}\t{p}\t{fl}\t{sk}\t{'serial' if cases.get(cid,{}).get('serial') else ''}\n")
print(open(f"{out}/summary.tsv").read().count("\n"),"題統計 →",f"{out}/summary.tsv")
PY
