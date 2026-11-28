#!/usr/bin/env python3
"""C623 純邏輯隔離考卷：Argon 下架與遷移至 Carbon（規格 2.6 矩陣 1–8 ＋ 舊 collab.json 含 gemini4.0argon）。

用法：
  argon-migration-probe.py C623 <REPO_ROOT>
"""
from __future__ import annotations

import datetime
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def make_tmp(prefix: str) -> pathlib.Path:
    base = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
    try:
        base.mkdir(parents=True, exist_ok=True)
        return pathlib.Path(tempfile.mkdtemp(prefix=prefix, dir=str(base)))
    except PermissionError:
        return pathlib.Path(tempfile.mkdtemp(prefix=prefix))


def check_legacy_collab_todo(root: pathlib.Path) -> list[str]:
    """驗證舊 collab.json 含 gemini4.0argon 與 手動argon 時，codenv-todo 不卡死、路由至 Carbon 且相容額度／上限。"""
    failures: list[str] = []

    def check(label: str, cond: bool, detail: object = None) -> None:
        if cond:
            print(f"通過：{label}")
        else:
            msg = f"失敗：{label}" + (f"（實際={detail!r}）" if detail is not None else "")
            print(msg)
            failures.append(msg)

    sys.path.insert(0, str(root / "scripts/exam"))
    from todo_support import load as load_todo
    import urllib.request

    tmp = make_tmp("c623-collab-")
    orig_popen = subprocess.Popen
    orig_urlopen = urllib.request.urlopen
    try:
        m = load_todo(root, tmp)
        check("AGENTS 含 gemini4carbon → gemini-4-carbon-high",
              m.AGENTS.get("gemini4carbon") == "gemini-4-carbon-high", m.AGENTS)
        check("舊別名 AGENTS['gemini4.0argon'] 指向 gemini-4-carbon-high",
              m.AGENTS.get("gemini4.0argon") == "gemini-4-carbon-high", m.AGENTS.get("gemini4.0argon"))
        check("NICK['gemini4carbon'] 與舊別名皆顯示 Carbon",
              m.NICK.get("gemini4carbon") == "Carbon" and m.NICK.get("gemini4.0argon") == "Carbon",
              {k: m.NICK.get(k) for k in ("gemini4carbon", "gemini4.0argon")})
        check("OWNER_CANONICAL['gemini4.0argon'] == 'gemini4carbon'",
              m.OWNER_CANONICAL.get("gemini4.0argon") == "gemini4carbon", m.OWNER_CANONICAL)
        check("REVIEW_MODEL 改為 gemini-4-carbon-high",
              m.REVIEW_MODEL == "gemini-4-carbon-high", m.REVIEW_MODEL)

        collab_file = tmp / "collab.json"
        board = {
            "goals": [
                {
                    "id": "g1mig",
                    "title": "舊 Argon 看板相容測試",
                    "status": "active",
                    "steps": [
                        {"id": "a1b2c3", "text": "舊自動阿公步驟", "state": "todo", "owner": "gemini4.0argon"},
                        {"id": "d4e5f6", "text": "舊手動阿公步驟", "state": "todo", "owner": "手動argon"},
                    ],
                }
            ],
            "items": [],
        }
        collab_file.write_text(json.dumps(board, ensure_ascii=False), encoding="utf-8")

        def pick_next():
            m._usage_cache.update(at=0.0, rows=None)
            r = m.AgyRunner().next_step()
            return r[1]["id"] if r else None

        # Gemini 正常 90%/80%，即使舊假 /usage 含 Argon 1% 也不得誤擋（Argon 獨立桶已廢止）
        ok_usage = (
            "Gemini Models\tFive Hour Limit Remaining\t90%\t2026-11-28T18:00:00Z\n"
            "Gemini Models\tWeekly Limit Remaining\t80%\t2026-12-03T00:00:00Z\n"
            "Gemini 4 Argon\tWeekly Limit Remaining\t1%\t2026-12-03T00:00:00Z\n"
        )
        with patch.dict(m.ENV, CODENV_AGY_USAGE_FAKE=ok_usage):
            got = pick_next()
            check("舊 gemini4.0argon 步驟可由 AgyRunner.next_step() 正常領取且不被舊 Argon 1% 誤擋",
                  got == "a1b2c3", got)

        # Gemini Models 5 小時剩 3% 時，舊 gemini4.0argon（對應 Carbon）共用 Gemini 池應被暫停
        low_5h = (
            "Gemini Models\tFive Hour Limit Remaining\t3%\t2026-11-28T18:00:00Z\n"
            "Gemini Models\tWeekly Limit Remaining\t80%\t2026-12-03T00:00:00Z\n"
            "Gemini 4 Argon\tWeekly Limit Remaining\t95%\t2026-12-03T00:00:00Z\n"
        )
        with patch.dict(m.ENV, CODENV_AGY_USAGE_FAKE=low_5h):
            got_low = pick_next()
            check("Gemini 5 小時剩 3% 時舊 gemini4.0argon 共用 Gemini 池應暫停不派",
                  got_low is None, got_low)

        # 舊 count.json 記在 gemini4.0argon 的件數應併入 gemini4carbon 上限計算
        ok_usage_all = (
            "Gemini Models\tFive Hour Limit Remaining\t90%\t2026-11-28T18:00:00Z\n"
            "Gemini Models\tWeekly Limit Remaining\t80%\t2026-12-03T00:00:00Z\n"
            "Gemini 4 Argon\tWeekly Limit Remaining\t95%\t2026-12-03T00:00:00Z\n"
        )
        today = datetime.datetime.now().strftime("%Y-%m-%d")
        (pathlib.Path(m.RUNS) / "count.json").write_text(
            json.dumps({"date": today, "counts": {"gemini4.0argon": 2}, "noticed": []}),
            encoding="utf-8",
        )
        with patch.dict(m.ENV, CODENV_AGY_USAGE_FAKE=ok_usage_all), patch.dict(m.LIMITS, {"gemini4carbon": 2}):
            got_lim = pick_next()
            check("LIMITS['gemini4carbon']=2 能擋下 count 記在 gemini4.0argon 的步驟",
                  got_lim is None, got_lim)

        # 還原 subprocess.Popen 以測試真實 CLI `codenv-todo agy-status`
        subprocess.Popen = orig_popen
        urllib.request.urlopen = orig_urlopen
        cli = str(root / "scripts/codenv-todo")
        env = dict(os.environ)
        env["CODENV_COLLAB_FILE"] = str(collab_file)
        p = subprocess.run([sys.executable, cli, "agy-status"], capture_output=True, text=True, env=env, timeout=15)
        check("codenv-todo agy-status 結束碼為 0", p.returncode == 0, (p.returncode, p.stderr))
        check("agy-status 顯示 Carbon 且不再出現「阿公」",
              "Carbon" in p.stdout and "阿公" not in p.stdout, p.stdout.strip())
        check("agy-status 仍列出舊手動argon待貼步驟 d4e5f6",
              "d4e5f6" in p.stdout and "手動argon" in p.stdout, p.stdout.strip())
    finally:
        subprocess.Popen = orig_popen
        urllib.request.urlopen = orig_urlopen
        shutil.rmtree(tmp, ignore_errors=True)

    return failures


def check_swift_migration_tests(root: pathlib.Path) -> list[str]:
    """執行 Swift 單元測試 ArgonMigrationTests（涵蓋規格 2.6 矩陣 1–8）。"""
    failures: list[str] = []
    iso = make_tmp("c623-swift-")
    try:
        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(iso)
        mod_cache = str(iso / "swift-modcache")
        env.setdefault("CLANG_MODULE_CACHE_PATH", mod_cache)
        env.setdefault("SWIFT_MODULECACHE_PATH", mod_cache)
        p = subprocess.run(
            ["swift", "test", "--disable-sandbox", "--filter", "ArgonMigrationTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=240,
        )
        combined = (p.stdout + "\n" + p.stderr).strip()
        if p.returncode == 0:
            print("通過：swift test --filter ArgonMigrationTests（規格 2.6 遷移矩陣 1–8 全過）")
        else:
            tail = "\n".join(combined.splitlines()[-40:])
            msg = f"失敗：ArgonMigrationTests 未通過（rc={p.returncode}）\n{tail}"
            print(msg)
            failures.append(msg)
    finally:
        shutil.rmtree(iso, ignore_errors=True)
    return failures


def check_static_contracts(root: pathlib.Path) -> list[str]:
    """確認產品設定頁與看板不再含「阿公」，且選池器 deep-review 已切換為 Carbon。"""
    failures: list[str] = []

    def check(label: str, cond: bool, detail: object = None) -> None:
        if cond:
            print(f"通過：{label}")
        else:
            msg = f"失敗：{label}" + (f"（實際={detail!r}）" if detail is not None else "")
            print(msg)
            failures.append(msg)

    settings_src = (root / "Sources/Workbench/SettingsPages.swift").read_text(encoding="utf-8")
    board_src = (root / "Sources/Workbench/CollabBoard.swift").read_text(encoding="utf-8")
    check("SettingsPages.swift 不含「阿公」或 gemini-4-argon",
          "阿公" not in settings_src and "gemini-4-argon" not in settings_src)
    check("CollabBoard.swift 不含「阿公」",
          "阿公" not in board_src)

    picker_src = (root / "scripts/quota_picker.py").read_text(encoding="utf-8")
    check("quota_picker.py 不再定義 agy-argon 池",
          '"agy-argon"' not in picker_src and "'agy-argon'" not in picker_src)
    check("quota_picker.py deep-review 指向 gemini-4-carbon-high",
          '"gemini-4-carbon-high"' in picker_src)
    return failures


def main() -> int:
    if len(sys.argv) < 3 or sys.argv[1] != "C623":
        print("用法：argon-migration-probe.py C623 <REPO_ROOT>", file=sys.stderr)
        return 2
    root = pathlib.Path(sys.argv[2]).resolve()
    failures: list[str] = []
    failures.extend(check_legacy_collab_todo(root))
    failures.extend(check_static_contracts(root))
    failures.extend(check_swift_migration_tests(root))
    print(f"C623 總結：失敗 {len(failures)} 項")
    return 0 if not failures else 1


if __name__ == "__main__":
    raise SystemExit(main())
