#!/usr/bin/env python3
"""C589：release.sh 結果檔契約、heavy-lock 內層合併 trap 與 INT/TERM/HUP 寫檔驗證（純邏輯）。

全程在 /private/tmp 暫存隔離 fixture repo 與假 HOME 內執行（假 heavy-lock、假 build/exam/gh/hdiutil/pmset、
暫存 bare origin，不含任何真考卷或 C589 案例），絕不碰真實 $HOME/.local/state/codenv-release、
不開 App、不跑任何真考卷、不真發 Release／push／tag。

用法：python3 scripts/exam/release-result-probe.py C589 [repoRoot]
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import psread  # noqa: E402

DEFAULT_SAFE_PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

ENV_STRIP_PREFIXES = ("CODENV_", "EXAM_", "AGYP_", "AGY_")
ENV_STRIP_EXACT = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GH_TOKEN",
    "INSTALL",
)

SECRET_SENTINELS = (
    "ghp_fakeReleaseResultSentinel9876543210",
    "sk-ant-fakeReleaseResultSentinel12345",
)

FAKE_HEAVY_LOCK = r'''#!/bin/bash
echo "heavy-lock $*" >> "${PROBE_LOG_DIR:?}/heavy-lock.log"
if [[ -n "${FAKE_HEAVY_LOCK_READY_FILE:-}" ]]; then
    printf '%s\n' "$$" > "$FAKE_HEAVY_LOCK_READY_FILE"
fi
if [[ -n "${FAKE_HEAVY_LOCK_NAIVE_SLEEP:-}" ]]; then
    sleep "$FAKE_HEAVY_LOCK_NAIVE_SLEEP" </dev/null >/dev/null 2>&1
elif [[ -n "${FAKE_HEAVY_LOCK_SLEEP:-}" ]]; then
    sleep "$FAKE_HEAVY_LOCK_SLEEP" </dev/null >/dev/null 2>&1 &
    _hl_sp=$!
    trap '[ -n "${_hl_sp:-}" ] && kill -TERM "$_hl_sp" 2>/dev/null; exit 130' INT
    trap '[ -n "${_hl_sp:-}" ] && kill -TERM "$_hl_sp" 2>/dev/null; exit 143' TERM
    trap '[ -n "${_hl_sp:-}" ] && kill -TERM "$_hl_sp" 2>/dev/null; exit 129' HUP
    wait "$_hl_sp"
    trap - INT TERM HUP
fi
if [[ -n "${FAKE_HEAVY_LOCK_RC:-}" ]]; then
    exit "$FAKE_HEAVY_LOCK_RC"
fi
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--" ]]; then
        shift
        break
    fi
    shift
done
exec "$@"
'''

STUB_BUILD = r'''#!/bin/bash
echo "build APP=${APP:-}" >> "${PROBE_LOG_DIR:?}/build.log"
if [[ -n "${STUB_BUILD_READY_FILE:-}" ]]; then
    printf '%s\n' "$$" > "$STUB_BUILD_READY_FILE"
fi
if [[ -n "${STUB_BUILD_SLEEP:-}" ]]; then
    sleep "$STUB_BUILD_SLEEP"
fi
rc=0
[[ -f "${PROBE_LOG_DIR}/build-rc" ]] && rc="$(cat "${PROBE_LOG_DIR}/build-rc")"
if [[ "$rc" -eq 0 && -n "${APP:-}" ]]; then
    mkdir -p "$APP/Contents/MacOS"
    if [[ -f "Info.plist" ]]; then
        cp "Info.plist" "$APP/Contents/Info.plist"
    fi
fi
exit "$rc"
'''

STUB_EXAM = r'''#!/bin/bash
set -u
echo "exam $*" >> "${PROBE_LOG_DIR:?}/exam.log"
rc=0
[[ -f "${PROBE_LOG_DIR}/exam-rc" ]] && rc="$(cat "${PROBE_LOG_DIR}/exam-rc")"
if [[ -f "${PROBE_LOG_DIR}/exam-stdout" ]]; then
    cat "${PROBE_LOG_DIR}/exam-stdout"
    exit "$rc"
fi
python3 -B - "$rc" "$@" <<'PY'
import json, os, pathlib, sys

rc = int(sys.argv[1])
args = sys.argv[2:]
ids_file = None
req_file = None
only_id = None
resume_dir = None
plan_out = None
i = 0
while i < len(args):
    a = args[i]
    if a == "--ids" and i + 1 < len(args):
        ids_file = args[i + 1]
        i += 2
    elif a == "--require" and i + 1 < len(args):
        req_file = args[i + 1]
        i += 2
    elif a == "--only" and i + 1 < len(args):
        only_id = args[i + 1]
        i += 2
    elif a == "--resume-dir" and i + 1 < len(args):
        resume_dir = args[i + 1]
        i += 2
    elif a == "--resume-plan-out" and i + 1 < len(args):
        plan_out = args[i + 1]
        i += 2
    elif a in ("--resume-version", "--resume-pmset-file") and i + 1 < len(args):
        i += 2
    else:
        i += 1


def read_ids(p):
    if not p or p == "all":
        return []
    fp = pathlib.Path(p)
    if not fp.is_file():
        return []
    out = []
    for line in fp.read_text(encoding="utf-8").splitlines():
        item = line.split("#", 1)[0].strip()
        if item:
            out.append(item)
    return out


selected = []
if only_id:
    selected = [only_id]
else:
    seen = set()
    sources = []
    if ids_file:
        sources.extend(read_ids(ids_file))
    else:
        dev_cases = pathlib.Path("scripts/exam/dev/cases.json")
        if dev_cases.is_file():
            sources.extend(
                c["id"]
                for c in json.loads(dev_cases.read_text(encoding="utf-8"))
                if isinstance(c, dict) and c.get("id")
            )
    if req_file:
        sources.extend(read_ids(req_file))
    for cid in sources:
        if cid not in seen:
            seen.add(cid)
            selected.append(cid)
if not selected:
    selected = ["C110", "C120"]

total = len(selected)
mode = "full" if os.environ.get("CODENV_RELEASE_FULL") == "1" else "fast"
if rc == 0:
    passed, failed = total, 0
    print(f"總結：通過 {passed}、失敗 {failed}、略過 0（替身）")
    print(f"應跑：{total}")
    if resume_dir:
        print(f"續跑：沿用 0、實跑 {passed}")
    rerun_entries = [{"id": cid, "reason": "本輪實跑（替身）"} for cid in selected]
else:
    failed = 2
    passed = max(0, total - failed)
    print("失敗 C110 假必跑題一")
    print("失敗 C120 假必跑題二")
    print(f"總結：通過 {passed}、失敗 {failed}、略過 0（替身）")
    print(f"應跑：{total}")
    if resume_dir:
        print(f"續跑：沿用 0、實跑 {passed + failed}")
    rerun_entries = [{"id": cid, "reason": "失敗"} for cid in selected]

if plan_out:
    p = pathlib.Path(plan_out)
    p.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "mode": mode,
        "headerSha": "",
        "canWrite": bool(resume_dir),
        "selectedCount": total,
        "runnableSelectedCount": total,
        "reusedCount": 0,
        "ranCount": passed + failed,
        "passed": passed,
        "failed": failed,
        "skippedCount": 0,
        "allReused": False,
        "reusedEntries": [],
        "rerunEntries": rerun_entries,
        "compareDetails": None,
        "invalidatedReason": "",
        "pmsetDisabledReason": "",
    }
    p.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(p, 0o600)
PY
exit "$rc"
'''

GUARD_RUN_MJS = """#!/usr/bin/env node
console.error('FORBIDDEN: real scripts/exam/run.mjs must never be executed by C589');
process.exit(99);
"""

FAKE_PMSET = r'''#!/bin/bash
if [[ -n "${PROBE_PMSET_FILE:-}" && -r "${PROBE_PMSET_FILE}" ]]; then
    cat "${PROBE_PMSET_FILE}"
    exit 0
fi
echo "Error - fake pmset missing PROBE_PMSET_FILE" >&2
exit 1
'''

FAKE_GH = r'''#!/bin/bash
echo "gh $*" >> "${PROBE_LOG_DIR:?}/gh.log"
if [[ "$1" == "release" && "$2" == "view" ]]; then
    exit 1
fi
if [[ -f "${PROBE_LOG_DIR}/gh-fail" ]]; then
    exit 1
fi
exit 0
'''

FAKE_HDIUTIL = r'''#!/bin/bash
echo "hdiutil $*" >> "${PROBE_LOG_DIR:?}/hdiutil.log"
for last; do :; done
mkdir -p "$(dirname "$last")"
printf 'fake dmg\n' > "$last"
exit 0
'''


def strip_inherited_env(raw: dict[str, str] | None = None) -> dict[str, str]:
    src = os.environ if raw is None else raw
    out: dict[str, str] = {}
    for k, v in src.items():
        if k.startswith(ENV_STRIP_PREFIXES) or k in ENV_STRIP_EXACT:
            continue
        out[k] = v
    if not out.get("PATH"):
        out["PATH"] = DEFAULT_SAFE_PATH
    out["PYTHONDONTWRITEBYTECODE"] = "1"
    return out


def make_awake_pmset_log(now_epoch: int | None = None) -> str:
    now = int(time.time()) if now_epoch is None else int(now_epoch)

    def fmt(ep: int) -> str:
        return dt.datetime.fromtimestamp(ep, tz=dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S +0000")

    return (
        f"{fmt(now - 7200)} Sleep Entering Sleep state due to 'Idle Sleep'\n"
        f"{fmt(now - 7100)} Wake Wake from Deep Idle [CDNVA]\n"
        f"{fmt(now - 3600)} Summary- [System: No Assertions] Using AC\n"
    )


def _reset_signals_for_child() -> None:
    """確保測試子行程不繼承父層（如 nohup／背景工具）的 SIG_IGN，避免非互動 bash 無法 trap SIGHUP/SIGINT。"""
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
        signal.signal(sig, signal.SIG_DFL)


def sh(args: list[str], cwd: pathlib.Path | None = None, env: dict[str, str] | None = None, check: bool = False):
    return subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True, check=check)


def find_release_pids_via_ps(token: str, fallback_pid: int | None = None) -> tuple[list[int], str]:
    """優先透過共用的 psread（/bin/ps -axo pid=,command=，不用 pgrep -f）找 release.sh PID；
    在禁用 setuid /bin/ps 的沙盒中退回驗證由 exec heavy-lock 延續的行程 PID。"""
    rows = psread.pid_command()
    if rows:
        pids = [
            pid for pid, cmd in rows
            if token in cmd and "release.sh" in cmd and "heavy-lock" not in cmd
        ]
        return pids, "ps"
    if fallback_pid is not None:
        try:
            os.kill(fallback_pid, 0)
            return [fallback_pid], "proc.pid(ps受限)"
        except ProcessLookupError:
            return [], "proc.pid(已結束)"
    return [], "ps空"


class Runner:
    def __init__(self, repo_root: pathlib.Path, tmp_dir: pathlib.Path):
        self.root = repo_root.resolve()
        self.tmp = tmp_dir.resolve()
        self.failures = 0
        self.total = 0
        self.written_results: list[pathlib.Path] = []
        self._template_clone: pathlib.Path | None = None
        self._template_bare: pathlib.Path | None = None

    def _git_env(self, home_dir: pathlib.Path) -> dict[str, str]:
        e = strip_inherited_env()
        e["HOME"] = str(home_dir)
        e["GIT_CONFIG_NOSYSTEM"] = "1"
        e["GIT_CONFIG_GLOBAL"] = "/dev/null"
        e["GIT_TERMINAL_PROMPT"] = "0"
        return e

    def _ensure_fixture_template(self) -> tuple[pathlib.Path, pathlib.Path]:
        """建立輕量、完全離線的暫存 fixture git repo 樣板（只含 release.sh 所需腳本與 2 題假案例 C110/C120，
        絕不含真考卷與 C589，亦將 scripts/exam/run.mjs 換成防誤觸守衛）。"""
        if self._template_clone is not None and self._template_bare is not None:
            return self._template_clone, self._template_bare
        tpl_base = self.tmp / "_fixture_template"
        tpl_clone = tpl_base / "clone"
        tpl_bare = tpl_base / "origin.git"
        tpl_home = tpl_base / "home"
        for d in (tpl_clone, tpl_home):
            d.mkdir(parents=True, exist_ok=True)
        genv = self._git_env(tpl_home)
        sh(["git", "init", "-q", "--bare", "-b", "main", str(tpl_bare)], env=genv, check=True)
        sh(["git", "init", "-q", "-b", "main", str(tpl_clone)], env=genv, check=True)
        sh(["git", "remote", "add", "origin", str(tpl_bare)], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "config", "user.name", "exam"], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "config", "user.email", "exam@example.invalid"], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "config", "commit.gpgsign", "false"], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "config", "tag.gpgsign", "false"], cwd=tpl_clone, env=genv, check=True)

        copy_files = (
            "release.sh",
            "Info.plist",
            "scripts/release-sleep.py",
            "scripts/exam/resume.mjs",
            "scripts/exam/resume-lock.py",
            "scripts/exam/release-select.mjs",
            "scripts/codenv-todo",
            "scripts/codenv-browser",
            "scripts/memory-check",
            "scripts/compact-guard.py",
        )
        for rel_path in copy_files:
            src = self.root / rel_path
            dst = tpl_clone / rel_path
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)
            dst.chmod(stat.S_IMODE(src.stat().st_mode))

        (tpl_clone / "release.sh").chmod(0o755)
        (tpl_clone / "build.sh").write_text(STUB_BUILD, encoding="utf-8")
        (tpl_clone / "build.sh").chmod(0o755)
        (tpl_clone / "scripts" / "exam.sh").write_text(STUB_EXAM, encoding="utf-8")
        (tpl_clone / "scripts" / "exam.sh").chmod(0o755)
        (tpl_clone / "scripts" / "exam" / "run.mjs").write_text(GUARD_RUN_MJS, encoding="utf-8")
        (tpl_clone / "scripts" / "exam" / "run.mjs").chmod(0o755)

        (tpl_clone / "scripts" / "exam" / "dev").mkdir(parents=True, exist_ok=True)
        (tpl_clone / "scripts" / "exam" / "holdout").mkdir(parents=True, exist_ok=True)
        fake_cases = [
            {"id": "C110", "name": "假必跑題一", "files": ["release.sh"]},
            {"id": "C120", "name": "假必跑題二", "files": ["release.sh"]},
        ]
        (tpl_clone / "scripts" / "exam" / "dev" / "cases.json").write_text(
            json.dumps(fake_cases, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        (tpl_clone / "scripts" / "exam" / "holdout" / "cases.json").write_text("[]\n", encoding="utf-8")
        (tpl_clone / "scripts" / "exam" / "release-required.txt").write_text("C110\nC120\n", encoding="utf-8")
        (tpl_clone / "scripts" / "exam" / "release-smoke.txt").write_text("C110\n", encoding="utf-8")
        (tpl_clone / "scripts" / "exam" / "release-flaky.txt").write_text("C120\n", encoding="utf-8")
        (tpl_clone / "scripts" / "exam" / "release-select-ignore.txt").write_text("", encoding="utf-8")

        sh(["git", "add", "."], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "commit", "-q", "-m", "測試替身與當前 release.sh"], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "tag", "-a", "v00.00.00", "-m", "fixture base"], cwd=tpl_clone, env=genv, check=True)
        sh(["git", "push", "-q", "origin", "main", "v00.00.00"], cwd=tpl_clone, env=genv, check=True)
        self._template_clone = tpl_clone
        self._template_bare = tpl_bare
        return tpl_clone, tpl_bare

    def check(self, label: str, cond: bool, detail: str = "") -> bool:
        self.total += 1
        status = "通過" if cond else "失敗"
        print(f"{status}：{label}" + (f"；{detail}" if detail else ""), flush=True)
        if not cond:
            self.failures += 1
        return cond

    def assert_result_file(self, path: pathlib.Path, label: str) -> list[str]:
        exists = path.is_file() and not path.is_symlink()
        self.check(f"{label}：結果檔存在且非 symlink", exists, str(path))
        if not exists:
            return []
        self.written_results.append(path)
        mode = stat.S_IMODE(path.stat().st_mode)
        self.check(f"{label}：結果檔權限為 0600", mode == 0o600, f"實際 {oct(mode)}")
        text = path.read_text(encoding="utf-8")
        for s in SECRET_SENTINELS:
            self.check(f"{label}：結果檔不含機密哨兵（{s[:10]}...）", s not in text)
        lines = text.splitlines()
        self.check(f"{label}：結果檔包含階段／結束碼／開始時間／結束時間／log 細節",
                   any(l.startswith("階段：") for l in lines)
                   and any(l.startswith("結束碼：") for l in lines)
                   and any(l.startswith("開始時間：") for l in lines)
                   and any(l.startswith("結束時間：") for l in lines)
                   and any(l.startswith("log：") for l in lines),
                   text)
        return lines

    def make_clone(self, name: str) -> dict[str, pathlib.Path]:
        tpl_clone, tpl_bare = self._ensure_fixture_template()
        base = self.tmp / name
        clone = base / "clone"
        bare = base / "origin.git"
        logs = base / "logs"
        fake_bin = base / "bin"
        fake_home = base / "home"
        resume_dir = base / "resume"
        tmp_sub = base / "tmp"
        for d in (logs, fake_bin, fake_home, resume_dir, tmp_sub):
            d.mkdir(parents=True, exist_ok=True)
        shutil.copytree(tpl_clone, clone, symlinks=True)
        shutil.copytree(tpl_bare, bare, symlinks=True)
        genv = self._git_env(fake_home)
        sh(["git", "remote", "set-url", "origin", str(bare)], cwd=clone, env=genv, check=True)
        url = sh(["git", "remote", "get-url", "origin"], cwd=clone, env=genv).stdout.strip()
        assert url == str(bare) and str(bare).startswith("/private/tmp/"), f"不安全 origin：{url}"
        for tool_name, body in (
            ("heavy-lock", FAKE_HEAVY_LOCK),
            ("gh", FAKE_GH),
            ("hdiutil", FAKE_HDIUTIL),
            ("pmset", FAKE_PMSET),
        ):
            p = fake_bin / tool_name
            p.write_text(body, encoding="utf-8")
            p.chmod(0o755)
        fake_agy = base / "fake-agy-noop"
        fake_agy.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_agy.chmod(0o755)
        pmset_log = base / "pmset-awake.log"
        pmset_log.write_text(make_awake_pmset_log(), encoding="utf-8")
        return {
            "base": base,
            "clone": clone,
            "bare": bare,
            "logs": logs,
            "bin": fake_bin,
            "home": fake_home,
            "resume": resume_dir,
            "tmp": tmp_sub,
            "fake_agy": fake_agy,
            "pmset": pmset_log,
            "history": base / "exam-history.jsonl",
        }

    def base_env(self, c: dict[str, pathlib.Path], **extra: str) -> dict[str, str]:
        e = strip_inherited_env()
        e["HOME"] = str(c["home"])
        e["TMPDIR"] = str(c["tmp"])
        e["PATH"] = f"{c['bin']}:{e['PATH']}"
        e["PROBE_LOG_DIR"] = str(c["logs"])
        e["PROBE_PMSET_FILE"] = str(c["pmset"])
        e["CODENV_TEST_AGY_BIN"] = str(c["fake_agy"])
        e["EXAM_HISTORY_FILE"] = str(c["history"])
        e["CODENV_RELEASE_RESUME_DIR"] = str(c["resume"])
        e["CODENV_RELEASE_PMSET_LOG"] = str(c["pmset"])
        e["CODENV_RELEASE_REPO"] = "exam/none"
        e["INSTALL"] = "0"
        e["GITHUB_TOKEN"] = SECRET_SENTINELS[0]
        e["ANTHROPIC_API_KEY"] = SECRET_SENTINELS[1]
        e["GIT_CONFIG_NOSYSTEM"] = "1"
        e["GIT_CONFIG_GLOBAL"] = "/dev/null"
        e["GIT_TERMINAL_PROMPT"] = "0"
        e.update(extra)
        return e

    # ---------- 1. 靜態與語法檢查 ----------
    def test_static(self):
        rel = self.root / "release.sh"
        r = sh(["/bin/bash", "-n", str(rel)])
        self.check("靜態：bash -n release.sh 語法通過", r.returncode == 0, r.stderr.strip())
        src = rel.read_text(encoding="utf-8")
        self.check("靜態：註冊 EXIT/INT/TERM/HUP trap",
                   all(x in src for x in ("trap release_on_exit EXIT", "INT", "TERM", "HUP", "release_on_signal")))
        self.check("靜態：release_on_exit 合併 cleanup_release_runtime 與 write_release_result",
                   "cleanup_release_runtime" in src.split("release_on_exit()", 1)[1].split("\n}\n", 1)[0]
                   and "write_release_result" in src.split("release_on_exit()", 1)[1].split("\n}\n", 1)[0])
        non_comment = [l for l in src.splitlines() if not l.lstrip().startswith("#")]
        self.check("靜態：無會覆蓋結果 trap 的獨立 trap cleanup_release_runtime EXIT",
                   not any(re.search(r"\btrap\s+cleanup_release_runtime\s+EXIT\b", l) for l in non_comment))
        self.check("靜態：外層不 exec heavy-lock（改以子行程等待並保留外層 trap）",
                   not any(re.search(r"\bexec\s+heavy-lock\b", l) for l in non_comment)
                   and "RELEASE_OUTER_WRAPPER=1" in src
                   and "release_result_written_for_this_run" in src)
        self.check("靜態：具備統一淨化函式 release_sanitize_result_text",
                   "release_sanitize_result_text()" in src)
        self.check("靜態：預設路徑為 ${CODENV_RELEASE_RESULT_FILE:-${HOME}/.local/state/codenv-release/result-...}",
                   "CODENV_RELEASE_RESULT_FILE:-" in src and ".local/state/codenv-release/result-" in src)
        self.check("靜態：原子寫入使用 mktemp + chmod 0600 + mv",
                   "mktemp" in src and "chmod 0600" in src and 'mv -f "$tmp_file" "$result_file"' in src)
        ok_lines = [i + 1 for i, l in enumerate(src.splitlines()) if not l.lstrip().startswith("#") and "RELEASE_PUBLISHED_OK=1" in l]
        gh_lines = [i + 1 for i, l in enumerate(src.splitlines()) if not l.lstrip().startswith("#") and "gh release create" in l]
        install_lines = [i + 1 for i, l in enumerate(src.splitlines()) if not l.lstrip().startswith("#") and "codesign --verify" in l]
        self.check("靜態：RELEASE_PUBLISHED_OK=1 僅出現一次且在 gh release 與安裝驗證之後",
                   len(ok_lines) == 1 and bool(gh_lines) and bool(install_lines)
                   and ok_lines[0] > max(gh_lines) and ok_lines[0] > max(install_lines),
                   f"ok={ok_lines} gh={gh_lines} install={install_lines}")

        # source release.sh 相容性（不註冊 trap、不寫結果檔）
        src_res = self.tmp / "source-should-not-exist.txt"
        src_env = strip_inherited_env()
        src_env["CODENV_RELEASE_RESULT_FILE"] = str(src_res)
        r_src = sh(
            ["/bin/bash", "-c", f'source "{rel}" && trap -p EXIT INT TERM HUP'],
            env=src_env,
        )
        self.check("靜態：source release.sh 不註冊 trap 且不寫結果檔",
                   r_src.returncode == 0 and r_src.stdout.strip() == "" and not src_res.exists(),
                   f"rc={r_src.returncode} traps={r_src.stdout.strip()!r}")

    # ---------- 2. 參數／前置檢查與預設路徑 ----------
    def test_early_failures_and_defaults(self):
        c = self.make_clone("early")

        # --help 不寫結果檔
        help_res = c["base"] / "help-result.txt"
        r_help = sh(["/bin/bash", "./release.sh", "--help"], cwd=c["clone"],
                    env=self.base_env(c, CODENV_RELEASE_RESULT_FILE=str(help_res)))
        self.check("參數：--help 結束碼 0 且不寫結果檔", r_help.returncode == 0 and not help_res.exists())

        # 不合法版本號 + 預設路徑（不設 CODENV_RELEASE_RESULT_FILE，自動建 fakeHome/.local/state/codenv-release）
        r_bad = sh(["/bin/bash", "./release.sh", "bad-ver", "測試說明"], cwd=c["clone"], env=self.base_env(c))
        self.check("參數：不合法版本號結束碼 1", r_bad.returncode == 1, f"rc={r_bad.returncode}")
        default_dir = c["home"] / ".local" / "state" / "codenv-release"
        default_file = default_dir / "result-bad-ver.txt"
        self.check("預設路徑：目錄自動建立且權限 0700",
                   default_dir.is_dir() and stat.S_IMODE(default_dir.stat().st_mode) == 0o700)
        lines = self.assert_result_file(default_file, "不合法版本號預設路徑")
        if lines:
            self.check("格式：不合法版本號第一行符合 `<版本> 出版失敗：<原因>`",
                       lines[0].startswith("bad-ver 出版失敗：") and "版本號" in lines[0], lines[0])

        # 路徑穿越與疑似 token 版本號
        token_ver = "ghp_1234567890abcdef1234567890abcd"
        r_tok = sh(["/bin/bash", "./release.sh", token_ver, "測試"], cwd=c["clone"], env=self.base_env(c))
        self.check("安全：token 樣式版本號結束碼 1", r_tok.returncode == 1)
        inv_file = default_dir / "result-invalid.txt"
        lines_tok = self.assert_result_file(inv_file, "token 樣式版本號")
        if lines_tok:
            self.check("安全：結果檔不含疑似 token 版本字串",
                       token_ver not in "\n".join(lines_tok) and lines_tok[0].startswith("(無效版本) 出版失敗："),
                       lines_tok[0])
        r_trav = sh(["/bin/bash", "./release.sh", "../escape", "測試"], cwd=c["clone"], env=self.base_env(c))
        self.check("安全：路徑穿越版本號不會在父目錄建檔",
                   r_trav.returncode == 1 and not (default_dir.parent / "result-escape.txt").exists())

        # 缺更新說明
        no_notes_res = c["base"] / "no-notes.txt"
        r_notes = sh(["/bin/bash", "./release.sh", "99.88.00", "   "], cwd=c["clone"],
                     env=self.base_env(c, CODENV_RELEASE_RESULT_FILE=str(no_notes_res)))
        self.check("參數：缺更新說明結束碼 1", r_notes.returncode == 1)
        lines_n = self.assert_result_file(no_notes_res, "缺更新說明")
        if lines_n:
            self.check("格式：缺更新說明第一行具體指明原因",
                       lines_n[0].startswith("99.88.00 出版失敗：") and "更新說明" in lines_n[0], lines_n[0])

        # 前置檢查失敗
        pre_res = c["base"] / "preflight.txt"
        bad_env = self.base_env(c, CODENV_RELEASE_RESULT_FILE=str(pre_res))
        bad_env["CODENV_TEST_AGY_BIN"] = "/nonexistent/fake-agy"
        bad_env["EXAM_HISTORY_FILE"] = "/not-tmp/history.jsonl"
        r_pre = sh(["/bin/bash", "./release.sh", "99.88.00", "測試"], cwd=c["clone"], env=bad_env)
        self.check("前置檢查：失敗結束碼 2", r_pre.returncode == 2)
        lines_p = self.assert_result_file(pre_res, "前置檢查失敗")
        if lines_p:
            self.check("格式：前置檢查失敗具體列出項目",
                       lines_p[0].startswith("99.88.00 出版失敗：")
                       and "CODENV_TEST_AGY_BIN" in lines_p[0]
                       and "EXAM_HISTORY_FILE" in lines_p[0],
                       lines_p[0])

    # ---------- 3. 經過 heavy-lock 內層的失敗／非正式模式／成功 ----------
    def test_heavy_lock_and_lifecycle(self):
        # (a) 考卷失敗：具體列出失敗題號 + 確認過了 heavy-lock 內層 + 清理目錄鎖
        c_exam = self.make_clone("exam-fail")
        (c_exam["logs"] / "exam-rc").write_text("1", encoding="utf-8")
        res_exam = c_exam["base"] / "exam-fail.txt"
        r = sh(["/bin/bash", "./release.sh", "99.88.10", "測試考卷失敗"], cwd=c_exam["clone"],
               env=self.base_env(c_exam, CODENV_RELEASE_RESULT_FILE=str(res_exam)))
        self.check("考卷失敗：結束碼非 0 且經過 heavy-lock",
                   r.returncode != 0 and (c_exam["logs"] / "heavy-lock.log").exists(),
                   f"rc={r.returncode}")
        lines = self.assert_result_file(res_exam, "考卷失敗")
        if lines:
            self.check("考卷失敗：第一行具體列出失敗題號 C110 與 C120",
                       lines[0].startswith("99.88.10 出版失敗：") and "C110" in lines[0] and "C120" in lines[0],
                       lines[0])
        self.check("考卷失敗：cleanup_release_runtime 已釋放續跑目錄鎖",
                   not (c_exam["resume"] / ".lock-99.88.10").exists())

        # (b) 編譯失敗
        c_bld = self.make_clone("build-fail")
        (c_bld["logs"] / "build-rc").write_text("1", encoding="utf-8")
        res_bld = c_bld["base"] / "build-fail.txt"
        r_b = sh(["/bin/bash", "./release.sh", "99.88.11", "測試編譯失敗"], cwd=c_bld["clone"],
                 env=self.base_env(c_bld, CODENV_RELEASE_RESULT_FILE=str(res_bld)))
        self.check("編譯失敗：結束碼非 0", r_b.returncode != 0)
        lines_b = self.assert_result_file(res_bld, "編譯失敗")
        if lines_b:
            self.check("編譯失敗：第一行指出編譯失敗",
                       lines_b[0].startswith("99.88.11 出版失敗：") and "編譯" in lines_b[0], lines_b[0])

        # (c) 離線驗證通過（SKIP_BUILD=1）絕不可寫出版成功
        c_skip = self.make_clone("skip-build")
        res_skip = c_skip["base"] / "skip-build.txt"
        r_s = sh(["/bin/bash", "./release.sh", "99.88.12", "離線驗證"], cwd=c_skip["clone"],
                 env=self.base_env(c_skip, CODENV_RELEASE_SKIP_BUILD="1", CODENV_RELEASE_RESULT_FILE=str(res_skip)))
        self.check("離線驗證：結束碼 0", r_s.returncode == 0, (r_s.stdout + r_s.stderr)[-200:])
        self.check("離線驗證：全程使用假 exam.sh／假 build／假 heavy-lock 且未觸發真考卷",
                   (c_skip["logs"] / "heavy-lock.log").exists()
                   and (c_skip["logs"] / "build.log").exists()
                   and (c_skip["logs"] / "exam.log").exists()
                   and "C589" not in (c_skip["clone"] / "scripts" / "exam" / "dev" / "cases.json").read_text(encoding="utf-8")
                   and "FORBIDDEN" not in (r_s.stdout + r_s.stderr))
        lines_s = self.assert_result_file(res_skip, "離線驗證通過")
        if lines_s:
            self.check("離線驗證：未建立 Release 絕不寫出版成功",
                       "出版成功" not in lines_s[0] and lines_s[0].startswith("99.88.12 出版失敗："),
                       lines_s[0])

        # (d) CHECK_ONLY 通過絕不可寫出版成功
        res_chk = c_skip["base"] / "check-only.txt"
        r_chk = sh(["/bin/bash", "./release.sh", "99.88.12", "只檢查"], cwd=c_skip["clone"],
                   env=self.base_env(c_skip, CODENV_RELEASE_CHECK_ONLY="1", CODENV_RELEASE_RESULT_FILE=str(res_chk)))
        self.check("CHECK_ONLY：結束碼 0", r_chk.returncode == 0)
        lines_chk = self.assert_result_file(res_chk, "CHECK_ONLY 通過")
        if lines_chk:
            self.check("CHECK_ONLY：未建立 Release 絕不寫出版成功",
                       "出版成功" not in lines_chk[0] and lines_chk[0].startswith("99.88.12 出版失敗："),
                       lines_chk[0])

        # (e) gh release create 中途失敗
        c_gh = self.make_clone("gh-fail")
        (c_gh["logs"] / "gh-fail").write_text("1", encoding="utf-8")
        res_gh = c_gh["base"] / "gh-fail.txt"
        r_gh = sh(["/bin/bash", "./release.sh", "99.88.13", "測試 gh 失敗"], cwd=c_gh["clone"],
                  env=self.base_env(c_gh, CODENV_RELEASE_RESULT_FILE=str(res_gh)))
        self.check("Release 失敗：結束碼非 0", r_gh.returncode != 0)
        lines_gh = self.assert_result_file(res_gh, "gh release 失敗")
        if lines_gh:
            self.check("Release 失敗：第一行指出 GitHub Release 階段且不寫成功",
                       lines_gh[0].startswith("99.88.13 出版失敗：") and "GitHub Release" in lines_gh[0],
                       lines_gh[0])

        # (e2) Release 已建立，但本機安裝階段 codesign 失敗（絕不可寫出版成功）
        c_inst = self.make_clone("install-fail")
        fake_codesign = c_inst["bin"] / "codesign"
        fake_codesign.write_text("#!/bin/bash\nexit 1\n", encoding="utf-8")
        fake_codesign.chmod(0o755)
        (c_inst["home"] / "Applications").mkdir(parents=True, exist_ok=True)
        res_inst = c_inst["base"] / "install-fail.txt"
        r_inst = sh(["/bin/bash", "./release.sh", "99.88.16", "測試安裝失敗"], cwd=c_inst["clone"],
                    env=self.base_env(c_inst, INSTALL="1", CODENV_RELEASE_RESULT_FILE=str(res_inst)))
        self.check("安裝失敗：結束碼非 0", r_inst.returncode != 0)
        lines_inst = self.assert_result_file(res_inst, "安裝階段失敗")
        if lines_inst:
            self.check("安裝失敗：Release 建好但安裝失敗絕不寫出版成功，且指出安裝本機 App",
                       "出版成功" not in lines_inst[0]
                       and lines_inst[0].startswith("99.88.16 出版失敗：")
                       and "安裝本機 App" in lines_inst[0],
                       lines_inst[0])
            self.check("安裝失敗：不得標示安裝完成", not any(l.startswith("安裝：") for l in lines_inst))

        # (f) 完整成功路徑（INSTALL=0，經過 heavy-lock 內層 + 假 gh + 自訂 log 路徑）
        c_ok = self.make_clone("full-ok")
        res_ok = c_ok["base"] / "full-ok.txt"
        custom_log = "/private/tmp/sample-release.log"
        r_ok = sh(["/bin/bash", "./release.sh", "99.88.14", "完整成功測試"], cwd=c_ok["clone"],
                  env=self.base_env(c_ok, CODENV_RELEASE_RESULT_FILE=str(res_ok), CODENV_RELEASE_LOG_FILE=custom_log))
        self.check("完整成功：結束碼 0 且經過 heavy-lock",
                   r_ok.returncode == 0 and (c_ok["logs"] / "heavy-lock.log").exists(),
                   (r_ok.stdout + r_ok.stderr)[-300:])
        lines_ok = self.assert_result_file(res_ok, "完整成功")
        if lines_ok:
            self.check("完整成功：第一行精確為 `<版本> 出版成功`", lines_ok[0] == "99.88.14 出版成功", lines_ok[0])
            self.check("完整成功（INSTALL=0）：第二行起標示 `安裝：略過（INSTALL=0）`",
                       len(lines_ok) >= 2 and lines_ok[1] == "安裝：略過（INSTALL=0）",
                       "\n".join(lines_ok[:3]))
            self.check("完整成功：附記指定正常 log 路徑且未被破壞", any(l == f"log：{custom_log}" for l in lines_ok))

        # (f2) 完整成功路徑（INSTALL=1，假 codesign 與假 lsregister，絕不碰真實 ~/Applications 或 LaunchServices）
        c_inst_ok = self.make_clone("install-ok")
        real_lsreg = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        rel_copy = c_inst_ok["clone"] / "release.sh"
        rel_text = rel_copy.read_text(encoding="utf-8")
        self.check("安裝成功準備：release.sh 仍呼叫系統 lsregister", f'{real_lsreg} -f "$DEST"' in rel_text)
        rel_copy.write_text(rel_text.replace(real_lsreg, "lsregister"), encoding="utf-8")
        inst_genv = self._git_env(c_inst_ok["home"])
        sh(["git", "add", "release.sh"], cwd=c_inst_ok["clone"], env=inst_genv, check=True)
        sh(["git", "commit", "-q", "-m", "測試隔離 lsregister"], cwd=c_inst_ok["clone"], env=inst_genv, check=True)
        sh(["git", "push", "-q", "origin", "main"], cwd=c_inst_ok["clone"], env=inst_genv, check=True)
        fake_cs_ok = c_inst_ok["bin"] / "codesign"
        fake_cs_ok.write_text(
            '#!/bin/bash\necho "codesign $*" >> "${PROBE_LOG_DIR:?}/codesign.log"\n'
            '[[ -f "$2/Contents/Info.plist" ]]\n',
            encoding="utf-8",
        )
        fake_cs_ok.chmod(0o755)
        fake_ls_ok = c_inst_ok["bin"] / "lsregister"
        fake_ls_ok.write_text(
            '#!/bin/bash\necho "lsregister $*" >> "${PROBE_LOG_DIR:?}/lsregister.log"\nexit 0\n',
            encoding="utf-8",
        )
        fake_ls_ok.chmod(0o755)
        (c_inst_ok["home"] / "Applications").mkdir(parents=True, exist_ok=True)
        res_inst_ok = c_inst_ok["base"] / "install-ok.txt"
        r_inst_ok = sh(["/bin/bash", "./release.sh", "99.88.17", "測試安裝成功"], cwd=c_inst_ok["clone"],
                       env=self.base_env(c_inst_ok, INSTALL="1", CODENV_RELEASE_RESULT_FILE=str(res_inst_ok)))
        self.check("安裝成功（INSTALL=1）：結束碼 0 且實際執行 codesign 與 lsregister",
                   r_inst_ok.returncode == 0
                   and (c_inst_ok["logs"] / "codesign.log").exists()
                   and (c_inst_ok["logs"] / "lsregister.log").exists(),
                   (r_inst_ok.stdout + r_inst_ok.stderr)[-300:])
        lines_inst_ok = self.assert_result_file(res_inst_ok, "安裝成功（INSTALL=1）")
        if lines_inst_ok:
            self.check("安裝成功（INSTALL=1）：第一行精確為 `<版本> 出版成功`",
                       lines_inst_ok[0] == "99.88.17 出版成功", lines_inst_ok[0])
            self.check("安裝成功（INSTALL=1）：第二行起標示 `安裝：完成`",
                       len(lines_inst_ok) >= 2 and lines_inst_ok[1] == "安裝：完成",
                       "\n".join(lines_inst_ok[:3]))

        # (h) log 路徑與失敗原因淨化（遮罩各類 token／密碼、移除控制字元、截斷至 300 字）
        res_san_log = c_ok["base"] / "sanitize-log.txt"
        dirty_tokens = [
            "ghp_LogLeakSentinel99887766",
            "github_pat_11FAKEPAT_LogLeak8899",
            "sk-ant-LogLeakSecret445566",
            "BearerSecretValue332211",
            "PwdLeakValue776655",
            "TokLeakValue665544",
            "urluser:UrlPassLeak554433",
        ]
        dirty_log = (
            "/tmp/\x1b[31mghp_LogLeakSentinel99887766\x1b[0m/"
            "github_pat_11FAKEPAT_LogLeak8899/"
            "sk-ant-LogLeakSecret445566/"
            "Bearer BearerSecretValue332211 "
            "password=PwdLeakValue776655&token=TokLeakValue665544/"
            "https://urluser:UrlPassLeak554433@example.invalid/a\x07\nb"
        )
        r_san = sh(["/bin/bash", "./release.sh", "99.88.14", "淨化 log 測試"], cwd=c_ok["clone"],
                   env=self.base_env(c_ok, CODENV_RELEASE_CHECK_ONLY="1",
                                     CODENV_RELEASE_RESULT_FILE=str(res_san_log),
                                     CODENV_RELEASE_LOG_FILE=dirty_log))
        self.check("淨化 log：執行結束且寫入結果檔", r_san.returncode == 0)
        lines_san = self.assert_result_file(res_san_log, "淨化 log 路徑")
        if lines_san:
            full_san_text = "\n".join(lines_san)
            for leak in dirty_tokens:
                self.check(f"淨化 log：結果檔不含原機密字串（{leak[:14]}...）", leak not in full_san_text, full_san_text)
            log_entries = [l[len("log："):] for l in lines_san if l.startswith("log：")]
            self.check("淨化 log：log 欄位已遮罩、無控制字元且長度 <= 300",
                       len(log_entries) == 1
                       and log_entries[0].count("[REDACTED]") >= 7
                       and "\x1b" not in log_entries[0]
                       and "\x07" not in log_entries[0]
                       and len(log_entries[0]) <= 300
                       and all(ch.isprintable() for ch in log_entries[0]),
                       repr(log_entries))

        # 過長 log（> 300 字）截斷至 300 字，且邊界處 token 仍須遮罩
        res_long_log = c_ok["base"] / "sanitize-long-log.txt"
        long_log = "/private/tmp/" + ("a" * 292) + "/ghp_TailBoundaryLeak123456/end.log"
        sh(["/bin/bash", "./release.sh", "99.88.14", "過長 log 截斷測試"], cwd=c_ok["clone"],
           env=self.base_env(c_ok, CODENV_RELEASE_CHECK_ONLY="1",
                             CODENV_RELEASE_RESULT_FILE=str(res_long_log),
                             CODENV_RELEASE_LOG_FILE=long_log))
        lines_long = self.assert_result_file(res_long_log, "過長 log 截斷")
        if lines_long:
            log_entries = [l[len("log："):] for l in lines_long if l.startswith("log：")]
            self.check("淨化 log：超過 300 字會截斷且不含邊界 token",
                       len(log_entries) == 1
                       and len(log_entries[0]) <= 300
                       and "ghp_TailBoundaryLeak123456" not in "\n".join(lines_long),
                       f"len={len(log_entries[0]) if log_entries else -1}")

        # (g) 結果檔寫入失敗不改變原本結束碼（0 維持 0；2 維持 2）
        blocker = c_ok["base"] / "not-a-dir"
        blocker.write_text("blocker\n", encoding="utf-8")
        unwritable = blocker / "result.txt"
        r_unw0 = sh(["/bin/bash", "./release.sh", "99.88.14", "重跑成功但結果檔不可寫"], cwd=c_ok["clone"],
                    env=self.base_env(c_ok, CODENV_RELEASE_RESULT_FILE=str(unwritable)))
        self.check("寫檔容錯：成功流程遇不可寫結果檔仍回結束碼 0", r_unw0.returncode == 0,
                   f"rc={r_unw0.returncode} err={r_unw0.stderr.strip()[-150:]}")
        bad_env = self.base_env(c_ok, CODENV_RELEASE_RESULT_FILE=str(unwritable))
        bad_env["CODENV_TEST_AGY_BIN"] = "/nonexistent/agy"
        r_unw2 = sh(["/bin/bash", "./release.sh", "99.88.15", "前置失敗且結果檔不可寫"], cwd=c_ok["clone"], env=bad_env)
        self.check("寫檔容錯：前置失敗流程遇不可寫結果檔仍回結束碼 2", r_unw2.returncode == 2,
                   f"rc={r_unw2.returncode}")

        # 不可寫結果檔路徑夾帶假 token：stderr 不得洩漏原字串、結束碼維持不變
        unw_secret_tokens = [
            "ghp_UnwritablePathLeak987654",
            "AKIAIOSFODNN7UNWRITE",
            "xoxb-112233-unwritable-leak",
            "sk-ant-UnwritableSecret123",
            "UnwPwdLeak9988",
        ]
        unwritable_secret = (
            blocker
            / "ghp_UnwritablePathLeak987654"
            / "AKIAIOSFODNN7UNWRITE"
            / "xoxb-112233-unwritable-leak"
            / "sk-ant-UnwritableSecret123"
            / "password=UnwPwdLeak9988"
            / "result.txt"
        )
        r_unw_tok0 = sh(
            ["/bin/bash", "./release.sh", "99.88.14", "不可寫路徑含假 token（成功）"],
            cwd=c_ok["clone"],
            env=self.base_env(c_ok, CODENV_RELEASE_CHECK_ONLY="1", CODENV_RELEASE_RESULT_FILE=str(unwritable_secret)),
        )
        self.check("寫檔容錯（含假 token 路徑）：結束碼維持 0 且輸出警告",
                   r_unw_tok0.returncode == 0 and "無法寫入出版結果檔" in r_unw_tok0.stderr,
                   f"rc={r_unw_tok0.returncode} err={r_unw_tok0.stderr.strip()[-180:]}")
        for tok in unw_secret_tokens:
            self.check(f"寫檔容錯（含假 token 路徑，rc=0）：stderr 不含原字串（{tok[:12]}...）",
                       tok not in r_unw_tok0.stderr, r_unw_tok0.stderr.strip())
        bad_env_tok = self.base_env(c_ok, CODENV_RELEASE_RESULT_FILE=str(unwritable_secret))
        bad_env_tok["CODENV_TEST_AGY_BIN"] = "/nonexistent/agy"
        r_unw_tok2 = sh(["/bin/bash", "./release.sh", "99.88.15", "不可寫路徑含假 token（前置失敗）"],
                        cwd=c_ok["clone"], env=bad_env_tok)
        self.check("寫檔容錯（含假 token 路徑）：前置失敗結束碼維持 2 且輸出警告",
                   r_unw_tok2.returncode == 2 and "無法寫入出版結果檔" in r_unw_tok2.stderr,
                   f"rc={r_unw_tok2.returncode} err={r_unw_tok2.stderr.strip()[-180:]}")
        for tok in unw_secret_tokens:
            self.check(f"寫檔容錯（含假 token 路徑，rc=2）：stderr 不含原字串（{tok[:12]}...）",
                       tok not in r_unw_tok2.stderr, r_unw_tok2.stderr.strip())

        # (h2) 失敗原因淨化（分支名稱夾帶假 token、密碼且超長 > 300 字）
        dirty_branch = (
            "fix/ghp_BranchLeak987654/password=BranchSecret777/"
            + ("x" * 100) + "/" + ("y" * 100) + "/" + ("z" * 100)
        )
        sh(["git", "checkout", "-q", "-b", dirty_branch], cwd=c_ok["clone"], env=self._git_env(c_ok["home"]), check=True)
        res_br = c_ok["base"] / "dirty-branch.txt"
        r_br = sh(["/bin/bash", "./release.sh", "99.88.18", "分支含機密測試"], cwd=c_ok["clone"],
                  env=self.base_env(c_ok, CODENV_RELEASE_RESULT_FILE=str(res_br)))
        self.check("淨化失敗原因：非 main 分支結束碼 1", r_br.returncode == 1)
        lines_br = self.assert_result_file(res_br, "淨化失敗原因（分支）")
        if lines_br:
            reason_part = lines_br[0].split("出版失敗：", 1)[-1]
            self.check("淨化失敗原因：不含原分支假 token 與密碼、已遮罩且原因 <= 300 字",
                       "ghp_BranchLeak987654" not in lines_br[0]
                       and "BranchSecret777" not in lines_br[0]
                       and lines_br[0].count("[REDACTED]") >= 2
                       and len(reason_part) <= 300,
                       lines_br[0])

        # (h3) python3 不可用時（PATH 隔離只含必要工具）fallback 淨化：須與主路徑同組規則
        nopy_bin = c_ok["base"] / "nopy-bin"
        nopy_bin.mkdir(parents=True, exist_ok=True)
        required_tools = ("date", "tr", "sed", "awk", "dirname", "mkdir", "mktemp", "chmod", "mv", "rm")
        for tool in required_tools:
            src_tool = shutil.which(tool)
            if src_tool:
                dst_tool = nopy_bin / tool
                if not dst_tool.exists():
                    dst_tool.symlink_to(src_tool)
        fake_node = nopy_bin / "node"
        if not fake_node.exists():
            fake_node.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_node.chmod(0o755)
        self.check("無 python3 fallback：假 PATH 必備工具就緒",
                   all((nopy_bin / t).exists() for t in required_tools))
        nopy_leaks = [
            "AKIAIOSFODNN7EXAMPLE",
            "xoxb-123456-789012-SlackFake",
            "xoxp-998877-665544-UserFake",
            "ghp_NoPyLeakSentinel12345",
            "github_pat_11NoPyPat67890",
            "sk-ant-NoPySecret12345",
            "AIzaSyNoPyFakeKey1234567890",
            "NoPyBearerTok123",
            "NoPyPwd456",
            "NoPyTok789",
            "NoPySec012",
            "NoPyApiKey345",
            "nopyuser:NoPyUrlPass678",
        ]
        nopy_dirty_log = (
            "/tmp/\x1b[31mAKIAIOSFODNN7EXAMPLE\x1b[0m/"
            "xoxb-123456-789012-SlackFake/"
            "xoxp-998877-665544-UserFake/"
            "ghp_NoPyLeakSentinel12345/"
            "github_pat_11NoPyPat67890/"
            "sk-ant-NoPySecret12345/"
            "AIzaSyNoPyFakeKey1234567890/"
            "Bearer NoPyBearerTok123 "
            'password="NoPyPwd456"&token=NoPyTok789&'
            "secret='NoPySec012'&api_key=NoPyApiKey345/"
            "https://nopyuser:NoPyUrlPass678@example.invalid/end.log"
        )
        res_nopy = c_ok["base"] / "nopy-sanitize.txt"
        nopy_env = self.base_env(
            c_ok,
            CODENV_RELEASE_RESULT_FILE=str(res_nopy),
            CODENV_RELEASE_LOG_FILE=nopy_dirty_log,
        )
        nopy_env["PATH"] = str(nopy_bin)
        r_has_py = sh(["/bin/bash", "-c", "command -v python3"], env=nopy_env)
        self.check("無 python3 fallback：假 PATH 內確認找不到 python3", r_has_py.returncode != 0, r_has_py.stdout.strip())
        r_nopy = sh(["/bin/bash", "./release.sh", "99.88.19", "無 python3 fallback 淨化測試"],
                    cwd=c_ok["clone"], env=nopy_env)
        self.check("無 python3 fallback：因缺 python3 結束碼 2 且寫出結果檔", r_nopy.returncode == 2,
                   f"rc={r_nopy.returncode} err={r_nopy.stderr.strip()[-150:]}")
        lines_nopy = self.assert_result_file(res_nopy, "無 python3 fallback 淨化")
        if lines_nopy:
            full_nopy_text = "\n".join(lines_nopy)
            self.check("無 python3 fallback：第一行指明找不到 python3",
                       "找不到 python3" in lines_nopy[0], lines_nopy[0])
            for leak in nopy_leaks:
                self.check(f"無 python3 fallback：結果檔不含原機密字串（{leak[:14]}...）",
                           leak not in full_nopy_text, full_nopy_text)
            log_entries = [l[len("log："):] for l in lines_nopy if l.startswith("log：")]
            self.check("無 python3 fallback：log 已完整遮罩且無控制字元、長度 <= 300",
                       len(log_entries) == 1
                       and log_entries[0].count("[REDACTED]") >= len(nopy_leaks)
                       and log_entries[0].endswith("/end.log")
                       and "\x1b" not in log_entries[0]
                       and len(log_entries[0]) <= 300
                       and all(ch.isprintable() for ch in log_entries[0]),
                       repr(log_entries))
        nopy_unw_env = dict(nopy_env)
        nopy_unw_env["CODENV_RELEASE_RESULT_FILE"] = str(unwritable_secret)
        r_nopy_unw = sh(["/bin/bash", "./release.sh", "99.88.19", "無 python3 不可寫路徑測試"],
                        cwd=c_ok["clone"], env=nopy_unw_env)
        self.check("無 python3 fallback：不可寫含假 token 路徑結束碼維持 2 且 stderr 不含原字串",
                   r_nopy_unw.returncode == 2
                   and "無法寫入出版結果檔" in r_nopy_unw.stderr
                   and all(tok not in r_nopy_unw.stderr for tok in unw_secret_tokens),
                   f"rc={r_nopy_unw.returncode} err={r_nopy_unw.stderr.strip()[-180:]}")

    # ---------- 4. 訊號中斷（單 PID TERM、整組 INT / HUP） ----------
    def test_signals(self):
        # 4a. 單 PID SIGTERM（經假 heavy-lock 進入內層，用 ps 找內層 release.sh PID 送 TERM）
        c_term = self.make_clone("sigterm-pid")
        ready_file = c_term["base"] / "build-ready"
        res_term = c_term["base"] / "sigterm-result.txt"
        unique_note = f"sigterm-probe-{os.getpid()}"
        env_term = self.base_env(
            c_term,
            CODENV_RELEASE_SKIP_BUILD="1",
            CODENV_RELEASE_RESULT_FILE=str(res_term),
            STUB_BUILD_READY_FILE=str(ready_file),
            STUB_BUILD_SLEEP="1.5",
        )
        proc = subprocess.Popen(
            ["/bin/bash", "./release.sh", "99.88.21", unique_note],
            cwd=c_term["clone"],
            env=env_term,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
            preexec_fn=_reset_signals_for_child,
        )
        try:
            deadline = time.monotonic() + 10.0
            while not ready_file.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.check("SIGTERM：假 build 就緒檔出現", ready_file.exists())
            pids, pid_src = find_release_pids_via_ps(unique_note, fallback_pid=proc.pid)
            self.check("SIGTERM：找到內層 release.sh PID", len(pids) >= 1, f"source={pid_src} pids={pids}")
            for pid in pids:
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
            out, err = proc.communicate(timeout=10)
        except Exception:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            raise
        self.check("SIGTERM：結束碼為 143", proc.returncode == 143, f"rc={proc.returncode}")
        self.check("SIGTERM：經過 heavy-lock 內層且未跑後續考卷",
                   (c_term["logs"] / "heavy-lock.log").exists() and not (c_term["logs"] / "exam.log").exists())
        lines_t = self.assert_result_file(res_term, "SIGTERM 中斷")
        if lines_t:
            self.check("SIGTERM：第一行標記被訊號 SIGTERM 中斷",
                       lines_t[0].startswith("99.88.21 出版失敗：被訊號 SIGTERM 中斷"), lines_t[0])
            self.check("SIGTERM：細節含訊號：SIGTERM", any(l == "訊號：SIGTERM" for l in lines_t))
            self.check("SIGTERM：外層未覆蓋內層結果（階段保留編譯測試版 App）",
                       any(l == "階段：編譯測試版 App" for l in lines_t), "\n".join(lines_t))
        self.check("SIGTERM：cleanup_release_runtime 已釋放續跑目錄鎖",
                   not (c_term["resume"] / ".lock-99.88.21").exists())

        # 4b. 整組 SIGINT（Ctrl-C）與 SIGHUP（長 sleep 30 秒，送訊號後必須立刻中斷）
        for sig_name, sig_num, expected_rc, ver in (
            ("SIGINT", signal.SIGINT, 130, "99.88.22"),
            ("SIGHUP", signal.SIGHUP, 129, "99.88.23"),
        ):
            c_sig = self.make_clone(f"sig-{sig_name.lower()}")
            ready = c_sig["base"] / "build-ready"
            res_sig = c_sig["base"] / f"{sig_name.lower()}-result.txt"
            env_sig = self.base_env(
                c_sig,
                CODENV_RELEASE_SKIP_BUILD="1",
                CODENV_RELEASE_RESULT_FILE=str(res_sig),
                STUB_BUILD_READY_FILE=str(ready),
                STUB_BUILD_SLEEP="30",
            )
            p = subprocess.Popen(
                ["/bin/bash", "./release.sh", ver, f"signal-probe-{sig_name}"],
                cwd=c_sig["clone"],
                env=env_sig,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
                preexec_fn=_reset_signals_for_child,
            )
            try:
                deadline = time.monotonic() + 10.0
                while not ready.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.check(f"{sig_name}：假 build 就緒檔出現", ready.exists())
                t0 = time.monotonic()
                os.killpg(p.pid, sig_num)
                p.communicate(timeout=10)
                dt = time.monotonic() - t0
            except Exception:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                raise
            self.check(f"{sig_name}：迅速中斷且結束碼為 {expected_rc}",
                       p.returncode == expected_rc and dt < 8.0, f"rc={p.returncode} dt={dt:.2f}s")
            lines_sig = self.assert_result_file(res_sig, f"{sig_name} 中斷")
            if lines_sig:
                self.check(f"{sig_name}：第一行標記被訊號 {sig_name} 中斷",
                           lines_sig[0].startswith(f"{ver} 出版失敗：被訊號 {sig_name} 中斷"), lines_sig[0])
                self.check(f"{sig_name}：細節含訊號：{sig_name}", any(l == f"訊號：{sig_name}" for l in lines_sig))
            self.check(f"{sig_name}：cleanup_release_runtime 已釋放續跑目錄鎖",
                       not (c_sig["resume"] / f".lock-{ver}").exists())
            if lines_sig:
                self.check(f"{sig_name}：外層未覆蓋內層結果（階段保留編譯測試版 App）",
                           any(l == "階段：編譯測試版 App" for l in lines_sig), "\n".join(lines_sig))

        # 4c. heavy-lock 排隊期間（先 sleep 再 exec，內層尚未啟動）收到 TERM／INT，外層必須補寫結果檔並覆蓋舊輪檔案
        c_q = self.make_clone("queue-hl")
        queue_cases = (
            ("SIGTERM", signal.SIGTERM, 143, "99.88.24", "single", "FAKE_HEAVY_LOCK_NAIVE_SLEEP"),
            ("SIGINT", signal.SIGINT, 130, "99.88.25", "pg", "FAKE_HEAVY_LOCK_NAIVE_SLEEP"),
            ("SIGINT(單PID)", signal.SIGINT, 130, "99.88.26", "single", "FAKE_HEAVY_LOCK_SLEEP"),
        )
        for label, sig_num, expected_rc, ver, target_mode, sleep_var in queue_cases:
            for log_name in ("heavy-lock.log", "build.log", "exam.log"):
                (c_q["logs"] / log_name).unlink(missing_ok=True)
            hl_ready = c_q["base"] / f"hl-ready-{ver}"
            hl_ready.unlink(missing_ok=True)
            res_q = c_q["base"] / f"queue-result-{ver}.txt"
            # 預先放一份「舊輪成功結果檔」，驗證外層能辨識非本輪並覆蓋補寫失敗
            res_q.write_text(
                f"{ver} 出版成功\n安裝：完成\n階段：完成\n結束碼：0\n"
                "開始時間：2020-01-01 00:00:00 +0800\n結束時間：2020-01-01 00:00:01 +0800\n"
                "執行編號：stale-prev-run\nlog：未指定\n",
                encoding="utf-8",
            )
            os.chmod(res_q, 0o600)
            env_q = self.base_env(
                c_q,
                CODENV_RELEASE_SKIP_BUILD="1",
                CODENV_RELEASE_RESULT_FILE=str(res_q),
                FAKE_HEAVY_LOCK_READY_FILE=str(hl_ready),
                **{sleep_var: "30"},
            )
            p_q = subprocess.Popen(
                ["/bin/bash", "./release.sh", ver, f"queue-interrupt-{label}"],
                cwd=c_q["clone"],
                env=env_q,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
                preexec_fn=_reset_signals_for_child,
            )
            try:
                deadline = time.monotonic() + 10.0
                while not hl_ready.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.check(f"排隊中斷 {label}：假 heavy-lock 進入排隊 sleep", hl_ready.exists())
                t0 = time.monotonic()
                if target_mode == "pg":
                    os.killpg(p_q.pid, sig_num)
                else:
                    os.kill(p_q.pid, sig_num)
                p_q.communicate(timeout=10)
                dt = time.monotonic() - t0
            finally:
                try:
                    os.killpg(p_q.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            sig_base = "SIGTERM" if sig_num == signal.SIGTERM else "SIGINT"
            self.check(f"排隊中斷 {label}：迅速中斷且結束碼為 {expected_rc}",
                       p_q.returncode == expected_rc and dt < 8.0, f"rc={p_q.returncode} dt={dt:.2f}s")
            self.check(f"排隊中斷 {label}：內層尚未啟動（無 build／exam 紀錄）",
                       (c_q["logs"] / "heavy-lock.log").exists()
                       and not (c_q["logs"] / "build.log").exists()
                       and not (c_q["logs"] / "exam.log").exists())
            lines_q = self.assert_result_file(res_q, f"排隊中斷 {label}")
            if lines_q:
                self.check(f"排隊中斷 {label}：覆蓋舊結果檔並標記排隊中被訊號 {sig_base} 中斷",
                           "出版成功" not in lines_q[0]
                           and lines_q[0].startswith(f"{ver} 出版失敗：")
                           and sig_base in lines_q[0]
                           and "heavy-lock 排隊中" in lines_q[0],
                           lines_q[0])
                self.check(f"排隊中斷 {label}：細節含階段等待 heavy-lock、結束碼 {expected_rc}、訊號 {sig_base}",
                           any(l == "階段：等待 heavy-lock" for l in lines_q)
                           and any(l == f"結束碼：{expected_rc}" for l in lines_q)
                           and any(l == f"訊號：{sig_base}" for l in lines_q)
                           and not any(l == "執行編號：stale-prev-run" for l in lines_q),
                           "\n".join(lines_q))

        # 4d. heavy-lock 本身失敗退出（例如排隊逾時結束碼 75），內層未啟動，外層原樣傳回 75 並補寫失敗結果檔
        res_hlfail = c_q["base"] / "queue-fail-75.txt"
        res_hlfail.write_text(
            "99.88.27 出版成功\n執行編號：stale-old-75\n", encoding="utf-8"
        )
        r_hl75 = sh(
            ["/bin/bash", "./release.sh", "99.88.27", "測試 heavy-lock 逾時"],
            cwd=c_q["clone"],
            env=self.base_env(
                c_q,
                CODENV_RELEASE_SKIP_BUILD="1",
                CODENV_RELEASE_RESULT_FILE=str(res_hlfail),
                FAKE_HEAVY_LOCK_RC="75",
            ),
        )
        self.check("heavy-lock 失敗：原樣傳回結束碼 75", r_hl75.returncode == 75, f"rc={r_hl75.returncode}")
        lines_75 = self.assert_result_file(res_hlfail, "heavy-lock 失敗 75")
        if lines_75:
            self.check("heavy-lock 失敗：外層補寫失敗且含 heavy-lock 與 75",
                       lines_75[0].startswith("99.88.27 出版失敗：")
                       and "heavy-lock" in lines_75[0]
                       and "75" in lines_75[0],
                       lines_75[0])
            self.check("heavy-lock 失敗：結束碼欄位為 75", any(l == "結束碼：75" for l in lines_75))

    def run_all(self) -> int:
        self.test_static()
        self.test_early_failures_and_defaults()
        self.test_heavy_lock_and_lifecycle()
        self.test_signals()
        print(f"C589 共 {self.total} 項，失敗 {self.failures} 項", flush=True)
        return 1 if self.failures else 0


def main() -> int:
    case_id = sys.argv[1] if len(sys.argv) > 1 else "C589"
    if case_id != "C589":
        print(f"未知案例：{case_id}", file=sys.stderr)
        return 2
    repo_root = pathlib.Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else pathlib.Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="codenv-c589-", dir="/private/tmp") as td:
        return Runner(repo_root, pathlib.Path(td)).run_all()


if __name__ == "__main__":
    sys.exit(main())
