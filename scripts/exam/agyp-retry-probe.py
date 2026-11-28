#!/usr/bin/env python3
"""C588：agyp 暫時性錯誤自動重試與 scripts/handoff-prep 隔離整合考卷（純邏輯 CLI，不開 App）。

驗證項目（全在 /private/tmp 暫存目錄隔離執行，絕不碰正式 ~/.local/state/agyp 或正式對話索引檔）：
1. handoff-prep 遇 1 次可證明零副作用之假暫時錯誤（方案 A：agy-swap exit 3 鎖逾時，agy 尚未啟動）→
   agyp 自動重試成功，handoff-prep 結束碼 0、寫出有效交接檔、retry.log.jsonl 記 1 筆 action=retry。
   （舊版未修改 agyp 遇 exit 3 直接回非 0 令 handoff-prep 失敗 → 必紅）
2. handoff-prep 遇不可觀測格式（純文字無 stream-json）之 503 且假 agy 寫入 cwd 外外部副作用檔 →
   方案 A 嚴格 fail-closed 停用重試：假 agy 呼叫次數嚴格 == 1、外部副作用檔僅 1 行、
   retry.log.jsonl 含 action=abort_unobservable_format。
3. 顯式 --output-format stream-json 零工具 503（含終止事件 result，第 1 次失敗、第 2 次成功）→
   agyp 自動恢復成功（exit 0、呼叫次數 == 2、輸出僅含第 2 次、retry.log.jsonl 含 1 筆 retry）。
   （舊版未修改 agyp 不重試 → 必紅）
4. 顯式 --output-format stream-json 輸出合法前綴（init / step_update）但缺終止事件（result/error）並回 503 →
   無法正面證明未執行工具，嚴格 fail-closed 不重試（呼叫次數 == 1、外部副作用檔僅 1 行、
   retry.log.jsonl 含 action=abort_incomplete_stream）。
5. 隔離驗證：全部情境清除 AGYP_CONV_FILE 與所有 AGYP_* 寫檔／設定變數，以暫存哨兵檔模擬外層
   AGYP_CONV_FILE，驗證測試後該暫存模擬索引檔之 stat（st_ino/st_size/st_mtime_ns）與內容完全不變
   （絕不 stat 正式檔）。

用法：agyp-retry-probe.py C588 <repo 根目錄>
可設環境變數 AGYP_BIN 覆寫受測 agyp 路徑（用於驗證舊版紅燈）。
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

# 由 grep _task/toolchain-agyp/agyp 與 agyp_retry.py 取得之所有 AGYP_* 環境變數，
# 凡涉及寫檔路徑（AGYP_CONV_FILE / AGYP_STATE_DIR / AGYP_TEST_DIR）或執行／重試設定者一律先清除再按情境重設。
AGYP_ENV_VARS_TO_CLEAR = (
    "AGYP_ACCOUNT",
    "AGYP_AGY_BIN",
    "AGYP_BIN",
    "AGYP_CONV_FILE",
    "AGYP_MAX_RETRIES",
    "AGYP_RETRY_AFTER_SCALE",
    "AGYP_RETRY_BASE_DELAY",
    "AGYP_RETRY_PY",
    "AGYP_REVIEW",
    "AGYP_SCRIPT_DIR",
    "AGYP_STATE_DIR",
    "AGYP_TEST_AGY_SWAP",
    "AGYP_TEST_DIR",
    "AGYP_USAGE_TIMEOUT",
)

CODENV_ENV_VARS_TO_CLEAR = (
    "CODENV_CODEX_BIN",
    "CODENV_HANDOFF_TITLE",
    "CODENV_STATE_DIR",
    "CODENV_TEST_AGY_BIN",
    "CODENV_TEST_CODEX_BIN",
)

WRAPPER_UNSET_LINE = "unset " + " ".join(AGYP_ENV_VARS_TO_CLEAR)


FAKE_SWAP = r"""#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path

def opt(args, name):
    if name in args:
        i = args.index(name)
        if i + 1 < len(args):
            return args[i + 1]
    return None

def main():
    argv = sys.argv[1:]
    sub = argv[0] if argv else ""
    test_dir = Path(opt(argv, "--test-dir"))
    st_path = test_dir / "swap-state.json"
    st = json.loads(st_path.read_text(encoding="utf-8"))
    if sub == "status":
        print(json.dumps({"accounts": st["accounts"], "active": st["active"], "gen": st["gen"]}))
        return 0
    if sub == "need":
        print("ok")
        return 0
    if sub == "run":
        st["run_count"] = st.get("run_count", 0) + 1
        st_path.write_text(json.dumps(st), encoding="utf-8")
        if st["run_count"] in st.get("lock_fail_runs", []):
            sys.stderr.write("agy-swap: timed out waiting for lock\n")
            return 3
        an = opt(argv, "--an-file")
        if an:
            Path(an).write_text(f"{st['active']} {st['gen']}\n", encoding="utf-8")
        agy_bin = opt(argv, "--agy-bin")
        sep = argv.index("--")
        return subprocess.run([agy_bin] + argv[sep + 1:]).returncode
    return 2

if __name__ == "__main__":
    raise SystemExit(main())
"""

FAKE_AGY = r"""#!/usr/bin/env python3
import fcntl, json, os, sys
from pathlib import Path

def main():
    cfg_path = Path(os.environ["PROBE_FAKE_CFG"])
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    cnt_path = Path(os.environ["PROBE_FAKE_CNT"])
    with open(cnt_path, "a+", encoding="utf-8") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX)
        f.seek(0)
        n = int((f.read() or "0").strip()) + 1
        f.seek(0); f.truncate(); f.write(str(n)); f.flush()
        fcntl.flock(f.fileno(), fcntl.LOCK_UN)

    steps = cfg["steps"]
    step = steps[min(n - 1, len(steps) - 1)]
    ext = step.get("ext")
    if ext:
        p = Path(ext)
        p.parent.mkdir(parents=True, exist_ok=True)
        with open(p, "a", encoding="utf-8") as f:
            f.write(f"effect-{n}\n")
    if step.get("stdout"):
        sys.stdout.write(step["stdout"])
        sys.stdout.flush()
    if step.get("stderr"):
        sys.stderr.write(step["stderr"])
        sys.stderr.flush()
    return int(step.get("rc", 0))

if __name__ == "__main__":
    raise SystemExit(main())
"""


def resolve_agyp(repo_root: pathlib.Path) -> pathlib.Path:
    override = os.environ.get("AGYP_BIN")
    if override:
        return pathlib.Path(override)
    candidates = [
        repo_root / "_task" / "toolchain-agyp" / "agyp",
        repo_root.parent / "toolchain" / "pipeline" / "agyp",
        pathlib.Path.home() / ".local" / "bin" / "agyp",
    ]
    for p in candidates:
        if p.exists() and os.access(p, os.X_OK):
            return p
    return candidates[0]


def read_jsonl(path: pathlib.Path):
    if not path.exists():
        return []
    return [
        json.loads(line)
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]


def build_isolated_env(source_env: dict[str, str], overrides: dict[str, str]) -> dict[str, str]:
    """從來源環境建立隔離環境：清除所有 AGYP_* 與可能干擾測試的 CODENV_* 變數，再套用暫存路徑覆寫。"""
    env = dict(source_env)
    for k in AGYP_ENV_VARS_TO_CLEAR:
        env.pop(k, None)
    for k in list(env):
        if k.startswith("AGYP_"):
            env.pop(k, None)
    for k in CODENV_ENV_VARS_TO_CLEAR:
        env.pop(k, None)
    env.update(overrides)
    return env


def run_c588(repo_root: pathlib.Path) -> int:
    agyp_bin = resolve_agyp(repo_root)
    handoff_bin = repo_root / "scripts" / "handoff-prep"
    temp = pathlib.Path(tempfile.mkdtemp(prefix="codenv-exam-c588.", dir="/private/tmp"))
    failures = 0

    def check(label: str, actual, expected):
        nonlocal failures
        ok = actual == expected
        print(f"  {'通過' if ok else '失敗'}：{label}（預期 {expected!r}，實際 {actual!r}）")
        if not ok:
            failures += 1

    try:
        print(f"C588 受測 agyp：{agyp_bin}")
        check("agyp 可執行", agyp_bin.exists() and os.access(agyp_bin, os.X_OK), True)
        if failures:
            return 1

        # 暫存哨兵檔：模擬外層繼承的正式對話索引路徑（僅 stat 此暫存檔，絕不 stat 任何正式檔）
        sentinel_conv = temp / "sentinel-formal-conv.txt"
        sentinel_before_text = "conversation=00000000-0000-0000-0000-000000000000 account=formal\n"
        sentinel_conv.write_text(sentinel_before_text, encoding="utf-8")
        st_before = sentinel_conv.stat()
        sentinel_before_stat = (st_before.st_ino, st_before.st_size, st_before.st_mtime_ns)
        # 刻意模擬父行程帶有 AGYP_CONV_FILE 與其他 AGYP_* 變數，確保所有情境皆正確隔離清除
        poisoned_parent_env = dict(os.environ)
        poisoned_parent_env["AGYP_CONV_FILE"] = str(sentinel_conv)
        poisoned_parent_env["AGYP_REVIEW"] = "1"
        poisoned_parent_env["AGYP_MAX_RETRIES"] = "0"

        # 準備測試對話紀錄（供 handoff-prep 讀取）
        transcript = temp / "transcript.jsonl"
        rows = [
            {"type": "user", "message": {"role": "user", "content": "請幫我整理這間聊天室的工作進度。"}},
            {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "好的，已完成重試模組設計與測試。"}]}},
        ]
        transcript.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n", encoding="utf-8")

        fake_agy = temp / "fake-agy"
        fake_agy.write_text(FAKE_AGY, encoding="utf-8")
        fake_agy.chmod(0o755)

        handoff_md = "# 工作交接紀錄\n\n" + "### 負責事項\n- 測試用交接內容，長度足夠通過兩百字門檻檢查。\n" * 10

        # ── 情境 1：handoff-prep 遇 1 次 agy-swap exit 3 鎖競爭（啟動前保證零副作用）自動恢復 ──
        s1_dir = temp / "s1-swap"
        s1_state = s1_dir / "agyp-state"
        s1_codenv_state = temp / "s1-codenv-state"
        s1_cwd = temp / "s1-work"
        for d in (s1_state, s1_codenv_state, s1_cwd):
            d.mkdir(parents=True)
        fake_swap = s1_dir / "fake-agy-swap"
        fake_swap.write_text(FAKE_SWAP, encoding="utf-8")
        fake_swap.chmod(0o755)
        (s1_dir / "swap-state.json").write_text(
            json.dumps({"accounts": ["alpha", "beta"], "active": "alpha", "gen": 1, "lock_fail_runs": [1]}),
            encoding="utf-8",
        )
        s1_cfg = s1_dir / "fake-cfg.json"
        s1_cnt = s1_dir / "fake-cnt"
        s1_cfg.write_text(json.dumps({"steps": [{"stdout": handoff_md, "stderr": "", "rc": 0}]}), encoding="utf-8")

        # 包裝器：供 handoff-prep 以 CODENV_TEST_AGY_BIN 呼叫隔離 agyp（雙重防護先 unset 全部 AGYP_*）
        s1_wrap = s1_dir / "agyp-wrap"
        s1_wrap.write_text(
            f"""#!/bin/bash
{WRAPPER_UNSET_LINE}
export AGYP_TEST_DIR="{s1_dir}"
export AGYP_STATE_DIR="{s1_state}"
export AGYP_TEST_AGY_SWAP="{fake_swap}"
export AGYP_AGY_BIN="{fake_agy}"
export AGYP_RETRY_BASE_DELAY="0.01"
export PROBE_FAKE_CFG="{s1_cfg}"
export PROBE_FAKE_CNT="{s1_cnt}"
exec "{agyp_bin}" "$@"
""",
            encoding="utf-8",
        )
        s1_wrap.chmod(0o755)

        env1 = build_isolated_env(
            poisoned_parent_env,
            {
                "CODENV_STATE_DIR": str(s1_codenv_state),
                "CODENV_TEST_AGY_BIN": str(s1_wrap),
            },
        )
        r1 = subprocess.run(
            [str(handoff_bin), "--transcript", str(transcript), "--engine", "claude", "--summary-engine", "legacy", "11111111-2222-3333-4444-555555555555"],
            cwd=str(s1_cwd),
            env=env1,
            capture_output=True,
            text=True,
            timeout=30,
        )
        check("情境 1：handoff-prep 遇 1 次鎖逾時自動恢復成功（rc=0）", r1.returncode, 0)
        handoff_files = list((s1_codenv_state / "handoff").glob("*.md")) if (s1_codenv_state / "handoff").exists() else []
        check("情境 1：產生交接 Markdown 檔", len(handoff_files), 1)
        st1 = json.loads((s1_dir / "swap-state.json").read_text(encoding="utf-8"))
        check("情境 1：agy-swap run 呼叫恰 2 次（第 1 次 exit 3、第 2 次成功）", st1.get("run_count"), 2)
        logs1 = read_jsonl(s1_state / "retry.log.jsonl")
        check("情境 1：retry.log.jsonl 記 1 筆 swap_lock_timeout retry", [(r["category"], r["action"]) for r in logs1], [("swap_lock_timeout", "retry")])

        # ── 情境 2：handoff-prep 純文字（不可觀測格式）503＋外部副作用 → 嚴格 fail-closed 不重試 ──
        s2_dir = temp / "s2-v2"
        s2_state = s2_dir / "agyp-state"
        s2_codenv_state = temp / "s2-codenv-state"
        s2_cwd = temp / "s2-work"
        for d in (s2_state, s2_codenv_state, s2_cwd):
            d.mkdir(parents=True)
        (s2_state / "no-swap").write_text("1\n", encoding="utf-8")
        ext_log = s2_dir / "external-effect.log"
        s2_cfg = s2_dir / "fake-cfg.json"
        s2_cnt = s2_dir / "fake-cnt"
        s2_cfg.write_text(
            json.dumps(
                {
                    "steps": [
                        {"stdout": "", "stderr": "HTTP 503 Service Unavailable", "rc": 1, "ext": str(ext_log)},
                        {"stdout": handoff_md, "stderr": "", "rc": 0},
                    ]
                }
            ),
            encoding="utf-8",
        )
        s2_wrap = s2_dir / "agyp-wrap"
        s2_wrap.write_text(
            f"""#!/bin/bash
{WRAPPER_UNSET_LINE}
export AGYP_STATE_DIR="{s2_state}"
export AGYP_AGY_BIN="{fake_agy}"
export AGYP_RETRY_BASE_DELAY="0.01"
export PROBE_FAKE_CFG="{s2_cfg}"
export PROBE_FAKE_CNT="{s2_cnt}"
exec "{agyp_bin}" "$@"
""",
            encoding="utf-8",
        )
        s2_wrap.chmod(0o755)
        env2 = build_isolated_env(
            poisoned_parent_env,
            {
                "CODENV_STATE_DIR": str(s2_codenv_state),
                "CODENV_TEST_AGY_BIN": str(s2_wrap),
            },
        )
        r2 = subprocess.run(
            [str(handoff_bin), "--transcript", str(transcript), "--engine", "claude", "--summary-engine", "legacy", "22222222-2222-3333-4444-555555555555"],
            cwd=str(s2_cwd),
            env=env2,
            capture_output=True,
            text=True,
            timeout=30,
        )
        check("情境 2：不可觀測純文字 503 不重試（handoff-prep 回非 0）", r2.returncode != 0, True)
        check("情境 2：假 agy 呼叫次數嚴格 == 1", int(s2_cnt.read_text(encoding="utf-8").strip()), 1)
        check("情境 2：外部副作用檔嚴格 == 1 行", len(ext_log.read_text(encoding="utf-8").splitlines()), 1)
        logs2 = read_jsonl(s2_state / "retry.log.jsonl")
        check("情境 2：retry.log.jsonl 記 abort_unobservable_format", [r["action"] for r in logs2], ["abort_unobservable_format"])

        # ── 情境 3：顯式 stream-json 零工具 503（具終止事件）自動恢復成功 ──
        s3_dir = temp / "s3-stream"
        s3_state = s3_dir / "agyp-state"
        s3_cwd = temp / "s3-work"
        s3_state.mkdir(parents=True)
        s3_cwd.mkdir(parents=True)
        s3_cfg = s3_dir / "fake-cfg.json"
        s3_cnt = s3_dir / "fake-cnt"
        sj_init = json.dumps({"event": "init", "conversation_id": "33333333-2222-3333-4444-555555555555"})
        sj_err = sj_init + "\n" + json.dumps({"event": "result", "result": {"status": "ERROR", "error": "HTTP 503"}}) + "\n"
        sj_ok = (
            sj_init
            + "\n"
            + json.dumps({"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "state": "DONE", "text_delta": "STREAM_RECOVERED"}})
            + "\n"
            + json.dumps({"event": "result", "result": {"status": "SUCCESS"}})
            + "\n"
        )
        s3_cfg.write_text(
            json.dumps({"steps": [{"stdout": sj_err, "stderr": "HTTP 503", "rc": 1}, {"stdout": sj_ok, "stderr": "", "rc": 0}]}),
            encoding="utf-8",
        )
        env3 = build_isolated_env(
            poisoned_parent_env,
            {
                "AGYP_STATE_DIR": str(s3_state),
                "AGYP_AGY_BIN": str(fake_agy),
                "AGYP_RETRY_BASE_DELAY": "0.01",
                "PROBE_FAKE_CFG": str(s3_cfg),
                "PROBE_FAKE_CNT": str(s3_cnt),
            },
        )
        r3 = subprocess.run(
            [str(agyp_bin), "--output-format", "stream-json", "-p=test"],
            cwd=str(s3_cwd),
            env=env3,
            capture_output=True,
            text=True,
            timeout=30,
        )
        check("情境 3：stream-json 零工具 503 自動恢復（rc=0）", r3.returncode, 0)
        check("情境 3：假 agy 呼叫恰 2 次", int(s3_cnt.read_text(encoding="utf-8").strip()), 2)
        check("情境 3：輸出僅含第 2 次結果", ("STREAM_RECOVERED" in r3.stdout) and ("ERROR" not in r3.stdout), True)
        logs3 = read_jsonl(s3_state / "retry.log.jsonl")
        check("情境 3：retry.log.jsonl 記 1 筆 retry", [r["action"] for r in logs3], ["retry"])

        # ── 情境 4：顯式 stream-json 合法前綴但缺終止事件（result/error）→ fail-closed 不重試 ──
        s4_dir = temp / "s4-incomplete-stream"
        s4_state = s4_dir / "agyp-state"
        s4_cwd = temp / "s4-work"
        s4_state.mkdir(parents=True)
        s4_cwd.mkdir(parents=True)
        s4_ext_log = s4_dir / "external-effect.log"
        s4_cfg = s4_dir / "fake-cfg.json"
        s4_cnt = s4_dir / "fake-cnt"
        sj_prefix_only = (
            sj_init
            + "\n"
            + json.dumps({"event": "step_update", "step_update": {"step_index": 0, "step_type": "user_input", "state": "DONE"}})
            + "\n"
        )
        s4_cfg.write_text(
            json.dumps(
                {
                    "steps": [
                        {"stdout": sj_prefix_only, "stderr": "HTTP 503 Service Unavailable", "rc": 1, "ext": str(s4_ext_log)},
                        {"stdout": sj_ok, "stderr": "", "rc": 0},
                    ]
                }
            ),
            encoding="utf-8",
        )
        env4 = build_isolated_env(
            poisoned_parent_env,
            {
                "AGYP_STATE_DIR": str(s4_state),
                "AGYP_AGY_BIN": str(fake_agy),
                "AGYP_RETRY_BASE_DELAY": "0.01",
                "PROBE_FAKE_CFG": str(s4_cfg),
                "PROBE_FAKE_CNT": str(s4_cnt),
            },
        )
        r4 = subprocess.run(
            [str(agyp_bin), "--output-format", "stream-json", "-p=test"],
            cwd=str(s4_cwd),
            env=env4,
            capture_output=True,
            text=True,
            timeout=30,
        )
        check("情境 4：合法前綴缺終止事件不重試（rc!=0）", r4.returncode != 0, True)
        check("情境 4：假 agy 呼叫次數嚴格 == 1", int(s4_cnt.read_text(encoding="utf-8").strip()), 1)
        check("情境 4：外部副作用檔嚴格 == 1 行", len(s4_ext_log.read_text(encoding="utf-8").splitlines()), 1)
        logs4 = read_jsonl(s4_state / "retry.log.jsonl")
        check("情境 4：retry.log.jsonl 記 abort_incomplete_stream", [r["action"] for r in logs4], ["abort_incomplete_stream"])

        # ── 隔離驗證：全部情境皆未繼承 AGYP_CONV_FILE，且暫存模擬索引檔 stat 與內容完全不變（不 stat 正式檔） ──
        check(
            "隔離驗證：四情境環境皆已清除 AGYP_CONV_FILE",
            all("AGYP_CONV_FILE" not in e for e in (env1, env2, env3, env4)),
            True,
        )
        st_after = sentinel_conv.stat()
        sentinel_after_stat = (st_after.st_ino, st_after.st_size, st_after.st_mtime_ns)
        check("隔離驗證：測試後暫存模擬索引檔 stat 不變", sentinel_after_stat, sentinel_before_stat)
        check(
            "隔離驗證：測試後暫存模擬索引檔內容不變",
            sentinel_conv.read_text(encoding="utf-8"),
            sentinel_before_text,
        )

        print(f"C588 斷言失敗數：{failures}")
        return 1 if failures else 0
    finally:
        shutil.rmtree(temp, ignore_errors=True)


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] != "C588":
        print("用法：agyp-retry-probe.py C588 <repo 根目錄>", file=sys.stderr)
        return 2
    return run_c588(pathlib.Path(sys.argv[2]).resolve())


if __name__ == "__main__":
    raise SystemExit(main())
