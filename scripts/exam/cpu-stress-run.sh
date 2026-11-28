#!/bin/bash
# 可重跑且隔離的多核 CPU 滿載加壓包裝腳本（規格 §8、待決項目 2；預設 12 個加壓 worker，門檻依核心數 60%）。
# 用法：scripts/exam/cpu-stress-run.sh [--workers 12] [--max-sec 180] [--min-cpu PCT] [--warmup 2] [--window 3] [--] <command...>
# 判定規則（2026-11-26 定案）：
#   1) 暖機後以一段時間窗（預設 3 秒）透過 Mach host_statistics(HOST_CPU_LOAD_INFO) 量整台非閒置 CPU 真實平均
#      （含加壓 worker 與其他程式合計，取代舊版單次 ps %cpu 僅算 worker，門檻 min(12, 核心數) × 60% 不變）；
#   2) 同時量測所有 worker 存活（排除 Z/T 狀態）且每個 worker 在窗內 cputime 皆嚴格增加（防止靠他程式湊數）；
#   3) 被包指令執行後若成功且門檻 > 0，再次確認所有 worker 仍存活且（執行滿 1 秒時）執行期間持續消耗 CPU、整台忙碌度仍達標；
# 安全硬限制：
#   1) 強制 trap（EXIT/INT/TERM/HUP）於結束時全數終止壓力行程並以 ps 確認零殘留；
#   2) 每個工作行程皆內建 kernel SIGALRM（上限 180 秒，不允許超過 180），即使母程序被 kill -9 也會自動過期自殺。
set -euo pipefail

WORKERS=12
MAX_SEC=180
MIN_CPU=""
MIN_CPU_EXPLICIT=0
WARMUP=2
WINDOW=3
HARD_CAP_SEC=180

usage() {
    echo "用法：$0 [--workers N] [--max-sec 1..180] [--min-cpu PCT] [--warmup SEC] [--window 1..30] [--] <command...>" >&2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --workers)
            WORKERS="${2:-}"; shift 2 ;;
        --max-sec)
            MAX_SEC="${2:-}"; shift 2 ;;
        --min-cpu)
            MIN_CPU="${2:-}"; MIN_CPU_EXPLICIT=1; shift 2 ;;
        --warmup)
            WARMUP="${2:-}"; shift 2 ;;
        --window)
            WINDOW="${2:-}"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        --)
            shift; break ;;
        -*)
            echo "錯誤：未知參數 $1" >&2; usage; exit 2 ;;
        *)
            break ;;
    esac
done

if [ $# -eq 0 ]; then
    echo "錯誤：缺少要加壓執行的指令" >&2
    usage
    exit 2
fi

case "$WORKERS" in
    ''|*[!0-9]*) echo "錯誤：--workers 須為正整數：$WORKERS" >&2; exit 2 ;;
esac
if [ "$WORKERS" -lt 1 ] || [ "$WORKERS" -gt 64 ]; then
    echo "錯誤：--workers 範圍 1..64，實際：$WORKERS" >&2
    exit 2
fi

case "$MAX_SEC" in
    ''|*[!0-9]*) echo "錯誤：--max-sec 須為正整數：$MAX_SEC" >&2; exit 2 ;;
esac
if [ "$MAX_SEC" -lt 1 ] || [ "$MAX_SEC" -gt "$HARD_CAP_SEC" ]; then
    echo "錯誤：--max-sec 不可超過硬上限 ${HARD_CAP_SEC} 秒（範圍 1..${HARD_CAP_SEC}），實際：$MAX_SEC" >&2
    exit 2
fi

is_pos_int() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ]
}

NCPU=""
NCPU_SYSCTL="$(sysctl -n hw.ncpu 2>/dev/null || true)"
if is_pos_int "$NCPU_SYSCTL"; then
    NCPU="$NCPU_SYSCTL"
else
    NCPU_GETCONF="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    if is_pos_int "$NCPU_GETCONF"; then
        NCPU="$NCPU_GETCONF"
    fi
fi

if [ "$MIN_CPU_EXPLICIT" -eq 0 ]; then
    if [ -z "$NCPU" ]; then
        echo "錯誤：無法探測有效 CPU 核心數（sysctl -n hw.ncpu 與 getconf _NPROCESSORS_ONLN 皆失敗或非正整數）；請檢查環境或明確傳入 --min-cpu" >&2
        exit 1
    fi
    EFF_CORES="$NCPU"
    if [ "$WORKERS" -lt "$EFF_CORES" ]; then
        EFF_CORES="$WORKERS"
    fi
    MIN_CPU=$(( EFF_CORES * 60 ))
fi
case "$MIN_CPU" in
    ''|*[!0-9]*) echo "錯誤：--min-cpu 須為非負整數：$MIN_CPU" >&2; exit 2 ;;
esac

case "$WARMUP" in
    ''|*[!0-9]*) echo "錯誤：--warmup 須為非負整數：$WARMUP" >&2; exit 2 ;;
esac

case "$WINDOW" in
    ''|*[!0-9]*) echo "錯誤：--window 須為正整數：$WINDOW" >&2; exit 2 ;;
esac
if [ "$WINDOW" -lt 1 ] || [ "$WINDOW" -gt 30 ]; then
    echo "錯誤：--window 範圍 1..30，實際：$WINDOW" >&2
    exit 2
fi
if [ $(( WARMUP + WINDOW )) -ge "$MAX_SEC" ]; then
    echo "錯誤：--warmup (${WARMUP}s) + --window (${WINDOW}s) 必須小於 --max-sec (${MAX_SEC}s)" >&2
    exit 2
fi

PIDS=()
CLEANED=0
SNAP_FILE=""

cleanup() {
    if [ "$CLEANED" -eq 1 ]; then
        return
    fi
    CLEANED=1
    if [ -n "$SNAP_FILE" ] && [ -f "$SNAP_FILE" ]; then
        rm -f "$SNAP_FILE" 2>/dev/null || true
    fi
    if [ ${#PIDS[@]} -eq 0 ]; then
        return
    fi
    for p in "${PIDS[@]}"; do
        kill -TERM "$p" 2>/dev/null || true
    done
    local i alive_csv remaining
    for i in 1 2 3 4 5 6 7 8 9 10; do
        alive_csv=""
        for p in "${PIDS[@]}"; do
            if kill -0 "$p" 2>/dev/null; then
                alive_csv="${alive_csv:+$alive_csv,}$p"
            fi
        done
        [ -z "$alive_csv" ] && break
        sleep 0.1
    done
    for p in "${PIDS[@]}"; do
        if kill -0 "$p" 2>/dev/null; then
            kill -KILL "$p" 2>/dev/null || true
        fi
    done
    for p in "${PIDS[@]}"; do
        wait "$p" 2>/dev/null || true
    done
    local still_alive=""
    for p in "${PIDS[@]}"; do
        if kill -0 "$p" 2>/dev/null; then
            still_alive="${still_alive:+$still_alive,}$p"
        fi
    done
    local csv ps_out ps_rc=0
    csv="$(IFS=,; echo "${PIDS[*]}")"
    ps_out="$(ps -o pid= -p "$csv" 2>/dev/null)" || ps_rc=$?
    if [ "$ps_rc" -eq 0 ]; then
        remaining="$(printf '%s' "$ps_out" | tr -d '[:space:]')"
    else
        remaining=""
    fi
    if [ -n "$still_alive" ] || [ -n "$remaining" ]; then
        echo "警告：壓力行程清理後仍有殘留 PID：kill0=${still_alive:-none} ps=${remaining:-none}" >&2
    fi
}

trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

SNAP_FILE="$(mktemp "${TMPDIR:-/tmp}/cpu-stress-snap.XXXXXX")"

for _ in $(seq 1 "$WORKERS"); do
    python3 -c 'import signal, sys
signal.alarm(int(sys.argv[1]))
while True:
    pass
' "$MAX_SEC" &
    PIDS+=("$!")
done

if [ "$WARMUP" -gt 0 ]; then
    sleep "$WARMUP"
fi

CSV="$(IFS=,; echo "${PIDS[*]}")"

python3 - "$CSV" "$WORKERS" "$MAX_SEC" "$WINDOW" "$MIN_CPU" "$NCPU" "$MIN_CPU_EXPLICIT" "$SNAP_FILE" <<'PYSTRESSPRE'
import ctypes
import json
import math
import os
import subprocess
import sys
import time

pids = [int(x) for x in sys.argv[1].split(",") if x]
workers = int(sys.argv[2])
max_sec = int(sys.argv[3])
window = int(sys.argv[4])
min_cpu = int(sys.argv[5])
ncpu_raw = sys.argv[6].strip()
min_cpu_explicit = int(sys.argv[7])
snap_file = sys.argv[8]

ncpu = int(ncpu_raw) if ncpu_raw.isdigit() and int(ncpu_raw) >= 1 else None
if ncpu is None and min_cpu_explicit == 1:
    c = os.cpu_count()
    if isinstance(c, int) and c >= 1:
        ncpu = c

if ncpu is None and min_cpu > 0:
    print("錯誤：無法取得有效 CPU 核心數以計算整台 CPU 忙碌度", file=sys.stderr)
    raise SystemExit(1)

ni = os.getpriority(os.PRIO_PROCESS, 0)
pri = None
try:
    p_pri = subprocess.run(
        ["/bin/ps", "-o", "pri=", "-p", str(os.getpid())],
        capture_output=True, text=True, timeout=5,
        env={**os.environ, "LC_ALL": "C"},
    )
    if p_pri.returncode == 0 and p_pri.stdout.strip().lstrip("-").isdigit():
        pri = int(p_pri.stdout.strip())
except (OSError, subprocess.TimeoutExpired):
    pri = None
pri_str = str(pri) if pri is not None else "?"

def parse_cputime(text: str) -> float:
    s = text.strip()
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        if not d_part.isdigit():
            raise ValueError(f"無法解析 cputime：{text!r}")
        days = int(d_part)
    parts = s.split(":")
    if len(parts) == 2 and days == 0:
        if not parts[0].isdigit():
            raise ValueError(f"無法解析 cputime：{text!r}")
        hours, mins, secs = 0, int(parts[0]), float(parts[1])
    elif len(parts) == 3:
        if not (parts[0].isdigit() and parts[1].isdigit()):
            raise ValueError(f"無法解析 cputime：{text!r}")
        hours, mins, secs = int(parts[0]), int(parts[1]), float(parts[2])
    else:
        raise ValueError(f"無法解析 cputime：{text!r}")
    if not (math.isfinite(secs) and secs >= 0.0):
        raise ValueError(f"無法解析 cputime：{text!r}")
    return days * 86400.0 + hours * 3600.0 + mins * 60.0 + secs

def read_workers_ps(pid_list):
    csv_arg = ",".join(str(p) for p in pid_list)
    res = subprocess.run(
        ["/bin/ps", "-o", "pid=,state=,cputime=", "-p", csv_arg],
        capture_output=True, text=True, timeout=10,
        env={**os.environ, "LC_ALL": "C"},
    )
    if res.returncode != 0:
        if res.stderr.strip():
            raise RuntimeError(f"/bin/ps 失敗（rc={res.returncode}）：{res.stderr.strip()}")
        return {}
    out = {}
    for line in res.stdout.splitlines():
        parts = line.split()
        if not parts:
            continue
        if len(parts) != 3 or not parts[0].isdigit():
            raise RuntimeError(f"/bin/ps 輸出格式異常：{line!r}")
        out[int(parts[0])] = (parts[1], parse_cputime(parts[2]))
    return out

def is_alive_entry(entry) -> bool:
    if entry is None:
        return False
    state = entry[0]
    return bool(state) and state[0] not in ("Z", "T", "X")

lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
lib.mach_host_self.restype = ctypes.c_uint
lib.host_statistics.argtypes = [
    ctypes.c_uint,
    ctypes.c_int,
    ctypes.POINTER(ctypes.c_uint),
    ctypes.POINTER(ctypes.c_uint),
]
lib.host_statistics.restype = ctypes.c_int
host = lib.mach_host_self()
HOST_CPU_LOAD_INFO = 3
HOST_CPU_LOAD_INFO_COUNT = 4

def read_mach_ticks():
    info = (ctypes.c_uint * HOST_CPU_LOAD_INFO_COUNT)()
    cnt = ctypes.c_uint(HOST_CPU_LOAD_INFO_COUNT)
    kr = lib.host_statistics(host, HOST_CPU_LOAD_INFO, info, ctypes.byref(cnt))
    if kr != 0 or cnt.value < HOST_CPU_LOAD_INFO_COUNT:
        raise RuntimeError(f"Mach host_statistics(HOST_CPU_LOAD_INFO) 失敗：kr={kr} cnt={cnt.value}")
    return [int(info[i]) for i in range(HOST_CPU_LOAD_INFO_COUNT)]

def clock_now() -> float:
    clk = getattr(time, "CLOCK_UPTIME_RAW", time.CLOCK_MONOTONIC)
    return float(time.clock_gettime(clk))

try:
    w0 = read_workers_ps(pids)
    tk0 = read_mach_ticks()
    mono0 = clock_now()

    deadline = mono0 + float(window)
    while True:
        rem = deadline - clock_now()
        if rem <= 0.0:
            break
        time.sleep(min(rem, 0.5))

    w1 = read_workers_ps(pids)
    tk1 = read_mach_ticks()
    mono1 = clock_now()
except Exception as exc:
    print(f"錯誤：量測 CPU 時間窗失敗：{exc}", file=sys.stderr)
    raise SystemExit(1)

dt = mono1 - mono0
if not (math.isfinite(dt) and dt > 0.0):
    print(f"錯誤：量測時間窗無效（dt={dt}）", file=sys.stderr)
    raise SystemExit(1)

alive_pids = [p for p in pids if is_alive_entry(w0.get(p)) and is_alive_entry(w1.get(p))]
alive_count = len(alive_pids)
stalled = []
deltas = {}
for p in alive_pids:
    d = w1[p][1] - w0[p][1]
    deltas[p] = d
    if d <= 0.0:
        stalled.append((p, w0[p][1], w1[p][1]))
active_count = alive_count - len(stalled)

worker_cpu = (sum(max(0.0, deltas[p]) for p in alive_pids) / dt) * 100.0

d_user = (tk1[0] - tk0[0]) & 0xFFFFFFFF
d_sys = (tk1[1] - tk0[1]) & 0xFFFFFFFF
d_idle = (tk1[2] - tk0[2]) & 0xFFFFFFFF
d_nice = (tk1[3] - tk0[3]) & 0xFFFFFFFF
d_total = d_user + d_sys + d_idle + d_nice
d_busy = d_user + d_sys + d_nice

total_cpu = None
other_cpu = None
if d_total > 0 and ncpu is not None:
    total_cpu = (d_busy / d_total) * 100.0 * ncpu
    other_cpu = max(0.0, total_cpu - worker_cpu)

total_str = f"{total_cpu:.1f}%" if total_cpu is not None else "n/a"
other_str = f"{other_cpu:.1f}%" if other_cpu is not None else "n/a"

print(
    f"[cpu-stress-run] workers={workers} alive={alive_count} active={active_count} "
    f"max_sec={max_sec} window={window}s pri={pri_str} ni={ni} "
    f"worker_cpu={worker_cpu:.1f}% other_cpu={other_str} total_cpu={total_str} min_cpu={min_cpu}%",
    flush=True,
)

if min_cpu > 0 and ((isinstance(pri, int) and pri <= 20) or ni > 0):
    print(
        f"警告：目前行程處於低優先權（pri={pri_str}, ni={ni}，可能被 heavy-lock 預設 taskpolicy -c utility 限制在節能核心）；"
        "請以 HEAVY_LOCK_PRIORITY=normal 或直接透過 scripts/exam.sh 執行",
        file=sys.stderr,
    )

if alive_count < workers:
    print(f"錯誤：壓力行程未全數存活（{alive_count}/{workers}）", file=sys.stderr)
    raise SystemExit(1)

if active_count < workers:
    detail = ", ".join(f"pid={p}({c0:.2f}s->{c1:.2f}s)" for p, c0, c1 in stalled[:5])
    print(
        f"錯誤：部分壓力行程在 {window}s 量測窗內 cputime 未增加（active={active_count}/{workers}，停滯：{detail}）",
        file=sys.stderr,
    )
    raise SystemExit(1)

if min_cpu > 0:
    if total_cpu is None:
        print(f"錯誤：無法計算整台 CPU 忙碌度（d_total={d_total}, ncpu={ncpu}）", file=sys.stderr)
        raise SystemExit(1)
    if total_cpu < float(min_cpu):
        print(
            f"錯誤：整台 CPU 忙碌度 {total_cpu:.1f}%（worker={worker_cpu:.1f}%、other={other_cpu:.1f}%）低於門檻 {min_cpu}%",
            file=sys.stderr,
        )
        raise SystemExit(1)

with open(snap_file, "w", encoding="utf-8") as sf:
    json.dump(
        {
            "mono1": mono1,
            "tk1": tk1,
            "w1": {str(p): w1[p][1] for p in alive_pids},
            "ncpu": ncpu,
        },
        sf,
    )
PYSTRESSPRE

set +e
"$@"
CMD_RC=$?
set -e

if [ "$CMD_RC" -eq 0 ] && [ "$MIN_CPU" -gt 0 ]; then
    python3 - "$CSV" "$WORKERS" "$MIN_CPU" "$SNAP_FILE" <<'PYSTRESSPOST'
import ctypes
import json
import math
import os
import subprocess
import sys
import time

pids = [int(x) for x in sys.argv[1].split(",") if x]
workers = int(sys.argv[2])
min_cpu = int(sys.argv[3])
snap_file = sys.argv[4]

with open(snap_file, encoding="utf-8") as sf:
    snap = json.load(sf)

mono1 = float(snap["mono1"])
tk1 = [int(x) for x in snap["tk1"]]
w1 = {int(k): float(v) for k, v in snap["w1"].items()}
ncpu = int(snap["ncpu"])

def parse_cputime(text: str) -> float:
    s = text.strip()
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        if not d_part.isdigit():
            raise ValueError(f"無法解析 cputime：{text!r}")
        days = int(d_part)
    parts = s.split(":")
    if len(parts) == 2 and days == 0:
        if not parts[0].isdigit():
            raise ValueError(f"無法解析 cputime：{text!r}")
        hours, mins, secs = 0, int(parts[0]), float(parts[1])
    elif len(parts) == 3:
        if not (parts[0].isdigit() and parts[1].isdigit()):
            raise ValueError(f"無法解析 cputime：{text!r}")
        hours, mins, secs = int(parts[0]), int(parts[1]), float(parts[2])
    else:
        raise ValueError(f"無法解析 cputime：{text!r}")
    if not (math.isfinite(secs) and secs >= 0.0):
        raise ValueError(f"無法解析 cputime：{text!r}")
    return days * 86400.0 + hours * 3600.0 + mins * 60.0 + secs

def read_workers_ps(pid_list):
    csv_arg = ",".join(str(p) for p in pid_list)
    res = subprocess.run(
        ["/bin/ps", "-o", "pid=,state=,cputime=", "-p", csv_arg],
        capture_output=True, text=True, timeout=10,
        env={**os.environ, "LC_ALL": "C"},
    )
    if res.returncode != 0:
        if res.stderr.strip():
            raise RuntimeError(f"/bin/ps 失敗（rc={res.returncode}）：{res.stderr.strip()}")
        return {}
    out = {}
    for line in res.stdout.splitlines():
        parts = line.split()
        if not parts:
            continue
        if len(parts) != 3 or not parts[0].isdigit():
            raise RuntimeError(f"/bin/ps 輸出格式異常：{line!r}")
        out[int(parts[0])] = (parts[1], parse_cputime(parts[2]))
    return out

def is_alive_entry(entry) -> bool:
    if entry is None:
        return False
    state = entry[0]
    return bool(state) and state[0] not in ("Z", "T", "X")

lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
lib.mach_host_self.restype = ctypes.c_uint
lib.host_statistics.argtypes = [
    ctypes.c_uint,
    ctypes.c_int,
    ctypes.POINTER(ctypes.c_uint),
    ctypes.POINTER(ctypes.c_uint),
]
lib.host_statistics.restype = ctypes.c_int
host = lib.mach_host_self()
HOST_CPU_LOAD_INFO = 3
HOST_CPU_LOAD_INFO_COUNT = 4

def read_mach_ticks():
    info = (ctypes.c_uint * HOST_CPU_LOAD_INFO_COUNT)()
    cnt = ctypes.c_uint(HOST_CPU_LOAD_INFO_COUNT)
    kr = lib.host_statistics(host, HOST_CPU_LOAD_INFO, info, ctypes.byref(cnt))
    if kr != 0 or cnt.value < HOST_CPU_LOAD_INFO_COUNT:
        raise RuntimeError(f"Mach host_statistics(HOST_CPU_LOAD_INFO) 失敗：kr={kr} cnt={cnt.value}")
    return [int(info[i]) for i in range(HOST_CPU_LOAD_INFO_COUNT)]

def clock_now() -> float:
    clk = getattr(time, "CLOCK_UPTIME_RAW", time.CLOCK_MONOTONIC)
    return float(time.clock_gettime(clk))

try:
    w2 = read_workers_ps(pids)
    tk2 = read_mach_ticks()
    mono2 = clock_now()
except Exception as exc:
    print(f"錯誤：被包指令結束後複驗壓力行程失敗：{exc}", file=sys.stderr)
    raise SystemExit(1)

post_alive = [p for p in pids if is_alive_entry(w2.get(p))]
if len(post_alive) < workers:
    print(f"錯誤：被包指令執行期間有壓力行程提前結束或停滯（alive={len(post_alive)}/{workers}）", file=sys.stderr)
    raise SystemExit(1)

dt2 = mono2 - mono1
if not (math.isfinite(dt2) and dt2 >= 0.0):
    print(f"錯誤：被包指令結束後單調時鐘異常（dt2={dt2}）", file=sys.stderr)
    raise SystemExit(1)
if dt2 >= 1.0:
    stalled = []
    deltas = {}
    for p in post_alive:
        d = w2[p][1] - w1[p]
        deltas[p] = d
        if d <= 0.0:
            stalled.append((p, w1[p], w2[p][1]))
    during_active = len(post_alive) - len(stalled)
    during_worker_cpu = (sum(max(0.0, deltas[p]) for p in post_alive) / dt2) * 100.0

    d_user = (tk2[0] - tk1[0]) & 0xFFFFFFFF
    d_sys = (tk2[1] - tk1[1]) & 0xFFFFFFFF
    d_idle = (tk2[2] - tk1[2]) & 0xFFFFFFFF
    d_nice = (tk2[3] - tk1[3]) & 0xFFFFFFFF
    d_total = d_user + d_sys + d_idle + d_nice
    d_busy = d_user + d_sys + d_nice
    if d_total <= 0:
        print(f"錯誤：被包指令期間無法計算整台 CPU 忙碌度（d_total={d_total}）", file=sys.stderr)
        raise SystemExit(1)
    during_total_cpu = (d_busy / d_total) * 100.0 * ncpu
    during_other_cpu = max(0.0, during_total_cpu - during_worker_cpu)

    print(
        f"[cpu-stress-run] during_cmd dt={dt2:.1f}s workers={workers} alive={len(post_alive)} active={during_active} "
        f"worker_cpu={during_worker_cpu:.1f}% other_cpu={during_other_cpu:.1f}% "
        f"total_cpu={during_total_cpu:.1f}% min_cpu={min_cpu}%",
        flush=True,
    )
    if during_active < workers:
        detail = ", ".join(f"pid={p}({c0:.2f}s->{c1:.2f}s)" for p, c0, c1 in stalled[:5])
        print(
            f"錯誤：被包指令執行期間部分壓力行程 cputime 未增加（active={during_active}/{workers}，停滯：{detail}）",
            file=sys.stderr,
        )
        raise SystemExit(1)
    if during_total_cpu < float(min_cpu):
        print(
            f"錯誤：被包指令執行期間整台 CPU 忙碌度 {during_total_cpu:.1f}%（worker={during_worker_cpu:.1f}%、other={during_other_cpu:.1f}%）低於門檻 {min_cpu}%",
            file=sys.stderr,
        )
        raise SystemExit(1)
PYSTRESSPOST
fi

exit "$CMD_RC"
