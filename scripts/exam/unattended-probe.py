#!/usr/bin/env python3
"""C605–C609 隔離考卷：「人在／無人看管」開關（方案 A）。

用法：
  unattended-probe.py <C605|C606> <REPO_ROOT>
  unattended-probe.py <C607|C608|C609> <APP_BUNDLE> <TMP_ROOT>
"""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
FAKE_AGY_REPO = str(__import__("pathlib").Path(__file__).resolve().parent / "fake-agy-noop")   # 放在 repo 裡的假 agy（不放 /private/tmp：重開機或清理後會消失）


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def make_tmp(prefix: str) -> pathlib.Path:
    base = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
    base.mkdir(parents=True, exist_ok=True)
    return pathlib.Path(tempfile.mkdtemp(prefix=prefix, dir=str(base)))


def _extract_swift_func_body(src: str, signature_prefix: str) -> str:
    idx = src.find(signature_prefix)
    assert_true(idx != -1, f"找不到函式簽名：{signature_prefix}")
    brace_start = src.find("{", idx)
    assert_true(brace_start != -1, f"找不到函式開括號：{signature_prefix}")
    depth = 0
    in_str = False
    esc = False
    i = brace_start
    while i < len(src):
        ch = src[i]
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        else:
            if ch == "/" and i + 1 < len(src) and src[i + 1] == "/":
                nl = src.find("\n", i)
                i = len(src) if nl == -1 else nl + 1
                continue
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return src[idx:i + 1]
        i += 1
    raise AssertionError(f"函式括號未閉合：{signature_prefix}")


def run_c605(root: pathlib.Path) -> None:
    """C605：純邏輯單元測試＋權限紅線與 UserDefaults 靜態把關。"""
    u_src = (root / "Sources/Workbench/UnattendedMode.swift").read_text(encoding="utf-8")
    probe_marker = "// MARK: - 原生隔離探針"
    assert_true(probe_marker in u_src, "UnattendedMode.swift 缺少原生隔離探針分界標記")
    prod_src = u_src.split(probe_marker, 1)[0]
    prod_code = "\n".join(line.split("//", 1)[0] for line in prod_src.splitlines())
    assert_true("UserDefaults" not in prod_code and "appDefaults" not in prod_code,
                "UnattendedMode.swift 正式碼絕不得使用 UserDefaults / appDefaults 存狀態")
    assert_true("claudePermissionArguments" not in prod_code and '"--settings"' not in prod_code,
                "UnattendedMode.swift 正式碼絕不得碰權限參數或 --settings")

    # 靜態核對 ChatSession.swift：
    # 1. claudePermissionArguments() 與 claudeSettingsPath() 整個函式本體絕不含 unattended
    # 2. start() 中從 claudePermissionArguments 到 extraArgs 的整段權限／設定組裝區絕不含 unattended
    # 3. 整個 start() 本體移除明確允許的「系統提示（startupSystemPromptNote）」與 announcedUnattended 重設後，絕不得再出現任何 unattended（擋住跨行新增權限分支）
    # 4. spawn() 統一為所有子程序引擎注入 CODENV_UNATTENDED_FILE
    cs_src = (root / "Sources/Workbench/ChatSession.swift").read_text(encoding="utf-8")
    perm_body = _extract_swift_func_body(cs_src, "static func claudePermissionArguments(")
    settings_body = _extract_swift_func_body(cs_src, "static func claudeSettingsPath(")
    assert_true("unattended" not in perm_body.lower(), "claudePermissionArguments() 本體禁止引用 unattended")
    assert_true("unattended" not in settings_body.lower(), "claudeSettingsPath() 本體禁止引用 unattended")

    perm_call_marker = "args += Self.claudePermissionArguments("
    extra_args_marker = "args += Self.extraArgs"
    assert_true(perm_call_marker in cs_src and extra_args_marker in cs_src, "ChatSession.start() 缺少預期權限／設定組裝區段")
    perm_section = cs_src.split(perm_call_marker, 1)[1].split(extra_args_marker, 1)[0]
    assert_true("unattended" not in perm_section.lower(), f"ChatSession.start() 權限／設定區段禁止引用 unattended：\n{perm_section}")

    start_body = _extract_swift_func_body(cs_src, "func start() -> Bool")
    allowed_start_lines = (
        "announcedUnattended = false",
        "announcedUnattended = true",
        "let unattendedCtrl = UnattendedModeController.shared",
        "notes.append(UnattendedModeStore.startupSystemPromptNote(",
    )
    for line in start_body.splitlines():
        code_part = line.split("//", 1)[0]
        if "unattended" in code_part.lower():
            assert_true(any(tok in code_part for tok in allowed_start_lines),
                        f"ChatSession.start() 出現未預期之 unattended 程式碼（禁止於啟動處修改權限或其他分支）：{line}")

    assert_true("private func spawn(" in cs_src, "ChatSession.swift 缺少 spawn()")
    spawn_section = cs_src.split("private func spawn(", 1)[1].split("p.environment = env", 1)[0]
    assert_true('env["CODENV_UNATTENDED_FILE"]' in spawn_section,
                "ChatSession.spawn() 必須為所有子程序引擎統一注入 CODENV_UNATTENDED_FILE")

    iso = make_tmp("c605-unattended-")
    try:
        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(iso)
        env["CODENV_COLLAB_FILE"] = str(iso / "collab.json")
        env["CODENV_UNATTENDED_FILE"] = str(iso / "unattended.json")
        p = subprocess.run(
            ["swift", "test", "--filter", "UnattendedModeTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        assert_true(p.returncode == 0, f"UnattendedModeTests 失敗（rc={p.returncode}）：\n{p.stdout}\n{p.stderr}")
    finally:
        shutil.rmtree(iso, ignore_errors=True)
    print("斷言通過 C605（UnattendedModeTests 全過＋零 UserDefaults＋全函式／跨行權限邊界把關＋全引擎環境變數）")


def run_c606(root: pathlib.Path) -> None:
    """C606：CLI codenv-todo unattended 隔離防穿透、狀態機與 autoApprove=true 安全入隊測試。"""
    cli = str(root / "scripts/codenv-todo")
    tmp = make_tmp("c606-unattended-")
    try:
        state_dir = tmp / "state"
        state_dir.mkdir()
        collab = state_dir / "collab.json"
        # 預置 autoApprove=true 與 10 天前舊項
        seed = {
            "autoApprove": True,
            "items": [{"id": "old10", "col": "done", "text": "十天前舊項", "doneAt": "2026-11-01T00:00:00Z"}],
            "goals": [],
        }
        collab.write_text(json.dumps(seed, ensure_ascii=False, indent=2), encoding="utf-8")

        # 刻意注入指向模擬外部目錄的 CODENV_COLLAB_FILE / CODENV_UNATTENDED_FILE（絕不指向真實正式目錄），驗證 --state-dir 強制隔離
        fake_formal = tmp / "fake-formal"
        fake_formal.mkdir()
        env = dict(os.environ)
        env["CODENV_COLLAB_FILE"] = str(fake_formal / "collab.json")
        env["CODENV_UNATTENDED_FILE"] = str(fake_formal / "unattended.json")
        env.pop("CODENV_SCOPED_TOKEN", None)
        env.pop("CODENV_BROWSER_DIR", None)

        def call(*args: str, extra_env: dict | None = None) -> subprocess.CompletedProcess:
            e = dict(env)
            if extra_env:
                e.update(extra_env)
            return subprocess.run(
                [sys.executable, cli, "unattended", *args, "--state-dir", str(state_dir)],
                env=e,
                capture_output=True,
                text=True,
                timeout=15,
            )

        # 1. 初始 status → present，且路徑鎖在 state_dir
        p0 = call("status", "--json")
        assert_true(p0.returncode == 0, p0.stderr)
        s0 = json.loads(p0.stdout)
        assert_true(s0["mode"] == "present" and s0["paidCapUSD"] == 0.0, s0)
        assert_true(os.path.realpath(s0["stateFile"]).startswith(os.path.realpath(str(state_dir))), s0)
        assert_true(os.path.realpath(s0["collabFile"]).startswith(os.path.realpath(str(state_dir))), s0)

        # 2. present 模式下 decide → 必拒
        p_deny = call("decide", "人不該在時記的代決")
        assert_true(p_deny.returncode != 0, "present 模式下 decide 應拒絕")

        # 3. 切進 on → 記 decide → 寫 ask（驗證忽略 autoApprove=true 強制 proposed）
        p_on = call("on", "--json")
        assert_true(p_on.returncode == 0, p_on.stderr)
        assert_true(json.loads(p_on.stdout)["mode"] == "unattended", p_on.stdout)

        p_dec = call("decide", "選用方案 A", "--reason", "可逆小取捨", "--by", "總指揮", "--json")
        assert_true(p_dec.returncode == 0, p_dec.stderr)
        dec_id = json.loads(p_dec.stdout)["decision"]["id"]

        p_ask = call("ask", "是否執行付費 API（$3）", "--reason", "超過 0 USD 上限", "--by", "總指揮", "--json")
        assert_true(p_ask.returncode == 0, p_ask.stderr)
        ask_goal = json.loads(p_ask.stdout)["goal"]
        assert_true(ask_goal["status"] == "proposed", f"即使 autoApprove=true 仍必須強制 proposed：{ask_goal}")
        assert_true(len(ask_goal["steps"]) == 1 and ask_goal["steps"][0]["owner"] == "你", ask_goal)
        assert_true(ask_goal["steps"][0]["text"].startswith("決定："), ask_goal)

        # 驗證 collab.json 確實落在暫存 state_dir 且保留舊項
        saved_collab = json.loads(collab.read_text(encoding="utf-8"))
        assert_true(any(it.get("id") == "old10" for it in saved_collab["items"]), "既有 10 天前舊項不應被刪")
        assert_true(any(g.get("id") == ask_goal["id"] and g.get("status") == "proposed" for g in saved_collab["goals"]), saved_collab)

        # 4. 切回 off → status 顯示 pendingSummary & waitingOnYou == 1；CLI 不得提供 ack（僅限使用者 UI 按「知道了」）
        p_off = call("off", "--json")
        assert_true(p_off.returncode == 0, p_off.stderr)
        s_after_off = json.loads(call("status", "--json").stdout)
        assert_true(s_after_off["mode"] == "present" and s_after_off["unreadDecisions"] == 1 and s_after_off["waitingOnYou"] == 1 and s_after_off["hasPendingSummary"] is True, s_after_off)

        p_ack_denied = call("ack")
        assert_true(p_ack_denied.returncode != 0, "CLI 不得提供 ack 子指令讓代理偷偷清除未閱決定")
        u_saved = json.loads((state_dir / "unattended.json").read_text(encoding="utf-8"))
        assert_true(u_saved["pendingSummary"] is not None and any(d.get("id") == dec_id for d in u_saved["decisions"]), u_saved)

        # 5. 結構損壞（合法 JSON 但 decisions 不是陣列）→ status 退回 present 帶警告、off 拒絕覆蓋、原檔位元組不動
        bad_dir = tmp / "bad-schema"
        bad_dir.mkdir()
        bad_file = bad_dir / "unattended.json"
        bad_bytes = b'{"version":1,"mode":"unattended","since":"2026-11-27T00:00:00Z","decisions":"not-a-list","history":123}\n'
        bad_file.write_bytes(bad_bytes)
        p_bad_st = subprocess.run([sys.executable, cli, "unattended", "status", "--json", "--state-dir", str(bad_dir)],
                                  env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_bad_st.returncode == 0, p_bad_st.stderr)
        bad_st = json.loads(p_bad_st.stdout)
        assert_true(bad_st["mode"] == "present" and bad_st["warning"], f"結構損壞檔應 fail-safe 退回 present 並回報警告：{bad_st}")
        p_bad_off = subprocess.run([sys.executable, cli, "unattended", "off", "--state-dir", str(bad_dir)],
                                   env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_bad_off.returncode != 0, "結構損壞檔下 off 必須拒絕覆蓋原檔")
        assert_true(bad_file.read_bytes() == bad_bytes, "結構損壞檔位元組絕不得被覆蓋")

        # 6. .bak 備份失敗（.bak 為目錄）→ 必須 fail-closed 中止寫入，原檔不變
        bak_dir = tmp / "bak-fail"
        bak_dir.mkdir()
        assert_true(subprocess.run([sys.executable, cli, "unattended", "on", "--state-dir", str(bak_dir)],
                                   env=env, capture_output=True, text=True, timeout=15).returncode == 0, "bak-fail 前置 on 失敗")
        before_bak_bytes = (bak_dir / "unattended.json").read_bytes()
        bak_blocker = bak_dir / "unattended.json.bak"
        if bak_blocker.exists():
            bak_blocker.unlink()
        bak_blocker.mkdir()
        p_bak_fail = subprocess.run([sys.executable, cli, "unattended", "off", "--state-dir", str(bak_dir)],
                                    env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_bak_fail.returncode != 0, ".bak 備份失敗時必須 fail-closed")
        assert_true((bak_dir / "unattended.json").read_bytes() == before_bak_bytes, ".bak 失敗時原檔不得被覆蓋")

        # 7. symlink unattended.json / collab.json 指向外部檔 → status 警告退回 present、寫入與 ask 必拒且外部檔不動
        sym_dir = tmp / "sym-files"
        sym_dir.mkdir()
        ext_u = fake_formal / "ext-unattended.json"
        ext_u_bytes = b'{"version":1,"mode":"unattended","since":"2026-11-27T00:00:00Z","paidCapUSD":0,"decisions":[],"history":[]}\n'
        ext_u.write_bytes(ext_u_bytes)
        ext_c = fake_formal / "ext-collab.json"
        ext_c_bytes = b'{"items":[],"goals":[]}\n'
        ext_c.write_bytes(ext_c_bytes)
        (sym_dir / "unattended.json").symlink_to(ext_u)
        (sym_dir / "collab.json").symlink_to(ext_c)
        p_sym_st = subprocess.run([sys.executable, cli, "unattended", "status", "--json", "--state-dir", str(sym_dir)],
                                  env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_sym_st.returncode == 0, p_sym_st.stderr)
        sym_st = json.loads(p_sym_st.stdout)
        assert_true(sym_st["mode"] == "present" and sym_st["warning"], f"symlink unattended.json 必拒讀並警告：{sym_st}")
        p_sym_on = subprocess.run([sys.executable, cli, "unattended", "on", "--state-dir", str(sym_dir)],
                                  env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_sym_on.returncode != 0 and ext_u.read_bytes() == ext_u_bytes, "symlink unattended.json 必拒寫")
        p_sym_ask = subprocess.run([sys.executable, cli, "unattended", "ask", "不該穿透", "--state-dir", str(sym_dir)],
                                   env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_sym_ask.returncode != 0 and ext_c.read_bytes() == ext_c_bytes, "symlink collab.json 必拒寫")

        # 8. collab.json 無法讀取（損壞 JSON）時：status 回報 warning，off 即使無代決也必須 fail-safe 保留 pendingSummary
        bad_c_dir = tmp / "bad-collab"
        bad_c_dir.mkdir()
        (bad_c_dir / "collab.json").write_text("{corrupt-collab", encoding="utf-8")
        assert_true(subprocess.run([sys.executable, cli, "unattended", "on", "--state-dir", str(bad_c_dir)],
                                   env=env, capture_output=True, text=True, timeout=15).returncode == 0, "bad-collab on 失敗")
        p_bc_off = subprocess.run([sys.executable, cli, "unattended", "off", "--json", "--state-dir", str(bad_c_dir)],
                                  env=env, capture_output=True, text=True, timeout=15)
        assert_true(p_bc_off.returncode == 0, p_bc_off.stderr)
        bc_off_out = json.loads(p_bc_off.stdout)
        assert_true(bool(bc_off_out.get("warning")), f"collab.json 損壞時 off 應回報 warning：{bc_off_out}")
        bc_saved = json.loads((bad_c_dir / "unattended.json").read_text(encoding="utf-8"))
        assert_true(bc_saved.get("pendingSummary") is not None, f"collab.json 損壞時 off 必 fail-safe 保留 pendingSummary：{bc_saved}")

        # 9. CLI 經由暫存 Unix domain socket（CODENV_BROWSER_DIR）同步 on/off，並驗證正式環境 vs 隔離環境的預設 socket 判定
        bdir = tmp / "fake-browser"
        bdir.mkdir()
        sock_path = str(bdir / "codenv.sock")
        (bdir / "socket").write_text(sock_path + "\n", encoding="utf-8")
        (bdir / "token").write_text("test-tok-123\n", encoding="utf-8")
        received_reqs = []
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(sock_path)
        srv.listen(4)
        srv.settimeout(5.0)

        def _serve_two():
            for _ in range(2):
                try:
                    conn, _ = srv.accept()
                except OSError:
                    break
                with conn:
                    raw = b""
                    while b"\n" not in raw:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        raw += chunk
                    req = json.loads(raw.decode("utf-8").strip())
                    received_reqs.append(req)
                    mode = "unattended" if req.get("op") == "on" else "present"
                    resp = {"ok": True, "mode": mode, "since": "2026-11-27T00:00:00Z", "notifiedChiefs": 2}
                    conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))

        t = threading.Thread(target=_serve_two, daemon=True)
        t.start()
        try:
            sock_env = dict(env)
            sock_env["CODENV_BROWSER_DIR"] = str(bdir)
            p_sock_on = subprocess.run([sys.executable, cli, "unattended", "on", "--json"],
                                       env=sock_env, capture_output=True, text=True, timeout=15)
            assert_true(p_sock_on.returncode == 0, p_sock_on.stderr)
            assert_true(json.loads(p_sock_on.stdout).get("notifiedChiefs") == 2, p_sock_on.stdout)
            p_sock_off = subprocess.run([sys.executable, cli, "unattended", "off", "--json"],
                                        env=sock_env, capture_output=True, text=True, timeout=15)
            assert_true(p_sock_off.returncode == 0, p_sock_off.stderr)
            assert_true(json.loads(p_sock_off.stdout).get("notifiedChiefs") == 2, p_sock_off.stdout)
        finally:
            t.join(timeout=3.0)
            srv.close()
        assert_true([r.get("op") for r in received_reqs] == ["on", "off"] and all(r.get("token") == "test-tok-123" for r in received_reqs),
                    f"CLI socket 同步封包不符：{received_reqs}")

        # 驗證一般聊天室帶有正式 CODENV_UNATTENDED_FILE 時不誤判為隔離，仍允許連預設 browser socket；隔離路徑則必為 False
        loader = importlib.machinery.SourceFileLoader("codenv_todo_probe_mod", cli)
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        formal_dir = os.path.expanduser("~/Library/Application Support/codenv")
        formal_u = os.path.join(formal_dir, "unattended.json")
        formal_c = os.path.join(formal_dir, "collab.json")
        assert_true(mod._unattended_should_use_default_browser_dir(None, formal_u, formal_c, env={"CODENV_UNATTENDED_FILE": formal_u}) is True,
                    "一般正式聊天室帶正式 CODENV_UNATTENDED_FILE 必須允許連預設 browser socket")
        assert_true(mod._unattended_should_use_default_browser_dir(None, str(state_dir / "unattended.json"), formal_c, env={}) is False,
                    "指向暫存目錄的 CODENV_UNATTENDED_FILE 絕不得連正式 browser socket")
        assert_true(mod._unattended_should_use_default_browser_dir(str(state_dir), formal_u, formal_c, env={}) is False,
                    "帶 --state-dir 時絕不得連正式 browser socket")

        # 10. 空字串／全空白／'-' 開頭的 --state-dir 或 CODENV_STATE_DIR 必立即拒絕並退出，絕不退回正式路徑或連 socket
        for bad_sd in ("", "   ", "-bad"):
            p_bad_sd = subprocess.run(
                [sys.executable, cli, "unattended", "on", "--state-dir", bad_sd],
                env=env, capture_output=True, text=True, timeout=15,
            )
            assert_true(p_bad_sd.returncode != 0, f"無效 --state-dir {bad_sd!r} 必須拒絕並回非 0")
        bad_env_sd = dict(env)
        bad_env_sd["CODENV_STATE_DIR"] = "   "
        p_bad_env = subprocess.run(
            [sys.executable, cli, "unattended", "status"],
            env=bad_env_sd, capture_output=True, text=True, timeout=15,
        )
        assert_true(p_bad_env.returncode != 0, "空白 CODENV_STATE_DIR 必須拒絕並回非 0")

        # 11. 沙盒 token 必拒＋確認模擬外部目錄未產生任何新檔
        p_scoped = call("on", extra_env={"CODENV_SCOPED_TOKEN": "fake-scoped"})
        assert_true(p_scoped.returncode != 0, "沙盒權杖不應操作 unattended")
        assert_true(not (fake_formal / "collab.json").exists() and not (fake_formal / "unattended.json").exists(), "不得寫出到 --state-dir 之外")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("斷言通過 C606（CLI unattended 隔離防穿透＋symlink／壞結構／.bak／壞 collab fail-closed＋socket 同步＋autoApprove=true 強制 proposed＋拒 ack）")


def run_native(case_id: str, app_bundle: str, tmp_root: str) -> None:
    exe = pathlib.Path(app_bundle) / "Contents/MacOS/Workbench"
    assert_true(exe.is_file(), f"找不到測試執行檔：{exe}")
    work = pathlib.Path(tmp_root) / case_id.lower()
    state = work / "state"
    fake_formal = work / "fake-formal"
    out_json = state / "probe.json"
    state.mkdir(parents=True, exist_ok=True)
    fake_formal.mkdir(parents=True, exist_ok=True)

    # 使用 /tmp 模擬正式目錄（絕不指到真實 ~/Library/Application Support/codenv）
    env = dict(os.environ)
    env["CODENV_COLLAB_FILE"] = str(fake_formal / "collab.json")
    env["CODENV_UNATTENDED_FILE"] = str(fake_formal / "unattended.json")
    env["CODENV_TEST_AGY_BIN"] = os.environ.get("CODENV_TEST_AGY_BIN") or FAKE_AGY_REPO

    # 驗證空字串／全空白／'-' 開頭的 --state-dir 在原生 App 入口直接拒絕退出（絕不退回正式資料）
    for bad_sd in ("", "   ", "-bad"):
        p_bad = subprocess.run(
            [
                str(exe),
                "--state-dir", bad_sd,
                "--background",
                "-NSAppSleepDisabled", "YES",
                "--unattended-probe", str(out_json),
                "--formal-support-dir", str(fake_formal),
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert_true(p_bad.returncode != 0 and not out_json.exists(), f"無效 --state-dir {bad_sd!r} 必須立即拒絕退出")
    env_bad_sd = dict(env)
    env_bad_sd["CODENV_STATE_DIR"] = "   "
    p_bad_env = subprocess.run(
        [str(exe), "--background", "-NSAppSleepDisabled", "YES", "--unattended-probe", str(out_json)],
        env=env_bad_sd, capture_output=True, text=True, timeout=15,
    )
    assert_true(p_bad_env.returncode != 0 and not out_json.exists(), "空白 CODENV_STATE_DIR 在原生 App 入口必須立即拒絕退出")

    # 驗證輸出路徑越出 state-dir 會被拒絕
    escaped = work / "escaped-probe.json"
    p_esc = subprocess.run(
        [
            str(exe),
            "--state-dir", str(state),
            "--background",
            "-NSAppSleepDisabled", "YES",
            "--unattended-probe", str(escaped),
            "--formal-support-dir", str(fake_formal),
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert_true(p_esc.returncode != 0 and not escaped.exists(), "探針輸出路徑越出 --state-dir 必須拒絕且不寫檔")

    p = subprocess.run(
        [
            str(exe),
            "--state-dir", str(state),
            "--background",
            "-NSAppSleepDisabled", "YES",
            "--unattended-probe", str(out_json),
            "--formal-support-dir", str(fake_formal),
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert_true(p.returncode == 0 and out_json.is_file(), f"{case_id} 原生探針失敗（rc={p.returncode}）：{p.stdout}\n{p.stderr}")
    assert_true(not (fake_formal / "collab.json").exists() and not (fake_formal / "unattended.json").exists(), "模擬正式目錄不得有任何寫入")
    res = json.loads(out_json.read_text(encoding="utf-8"))
    assert_true(res.get("ok") is True, f"{case_id} 回傳 ok!=true：{res}")

    if case_id == "C607":
        assert_true(res["insideState"] is True and res["insideFormal"] is False and res["symStateRejected"] is True and res["symFileRejected"] is True, f"隔離防穿透或 symlink 檔案防護失敗：{res}")
        assert_true(res["permissionArgsUnchanged"] is True and res["settingsPathUnchanged"] is True, f"權限紅線受影響：{res}")
        assert_true(res["promptMentionsUnattended"] is True, f"啟動提示未含無人看管指引：{res}")
        assert_true(res["notifiedOnCount"] == 1 and res["allNotifiedAreChiefsOnly"] is True and res["externalReloadNotified"] is True,
                    f"模式切換與外部檔切換應只經 deliverSwitchNotice 以 now=false 通知線上未封存總指揮（1-2 行），絕不通知施工室或離線室：{res}")
        print("斷言通過 C607（原生模式切換＋外部檔重載補通知＋只通知線上總指揮 now=false＋symlink 防護＋權限參數完全不變）")
    elif case_id == "C608":
        assert_true(res["waitingAfterAsk"] >= 1 and res["inboxHasAsk"] is True,
                    f"autoApprove=true 下紅線入隊應立刻進入 waitingOnYou 與 inbox：{res}")
        assert_true(res["summaryShownOnOff"] is True and res["summaryClosedAfterAck"] is True,
                    f"切回人在應開啟彙整面板（showingSummarySheet），按「知道了」應關閉：{res}")
        assert_true(res["pendingSurvivesReopen"] is True, f"未按「知道了」前重開應保留未閱彙整：{res}")
        assert_true(res["clearedAfterAck"] is True and res["archivedWithAckAt"] is True,
                    f"按「知道了」後應寫 acknowledgedAt 並歸檔，重開不重彈：{res}")
        assert_true(res["corruptFailSafePresent"] is True and res["corruptBytesIntact"] is True,
                    f"損壞檔應 fail-safe 退回 present 且原檔不動：{res}")
        print("斷言通過 C608（原生切回開啟彙整面板＋接既有 waitingOnYou＋按知道了關閉歸檔＋損壞檔 fail-safe）")
    elif case_id == "C609":
        assert_true(res["isMockBackend"] is True, "測試實例必須注入 MockIdleSleepBackend，絕不呼叫真 IOKit 電源鎖")
        assert_true(res["heldWhileWorking"] is True and res["acquireCountAfterOn"] == 1,
                    f"無人看管＋活躍工作應透過 Mock 取得防休眠鎖：{res}")
        assert_true(res["heldAfterOff"] is False and res["releaseCountAfterOff"] == 1,
                    f"切回人在應立即釋放防休眠鎖：{res}")
        assert_true(res["heldAtWork"] is True and res["stillHeldInGrace"] is True and res["releasedAfterGrace"] is True,
                    f"活躍工作歸零後應於寬限期滿自動釋放防休眠鎖：{res}")
        print("斷言通過 C609（防休眠測試嚴格走 MockIdleSleepBackend＋活躍持鎖＋寬限／切回釋放）")
    else:
        raise AssertionError(f"未知案例：{case_id}")


def main() -> None:
    if len(sys.argv) < 3:
        print("用法：unattended-probe.py <C605..C609> ...", file=sys.stderr)
        sys.exit(2)
    cid = sys.argv[1]
    if cid == "C605":
        run_c605(pathlib.Path(sys.argv[2]).resolve())
    elif cid == "C606":
        run_c606(pathlib.Path(sys.argv[2]).resolve())
    elif cid in ("C607", "C608", "C609"):
        assert_true(len(sys.argv) >= 4, "原生案例需傳 <APP_BUNDLE> <TMP_ROOT>")
        run_native(cid, sys.argv[2], sys.argv[3])
    else:
        raise AssertionError(f"未知案例：{cid}")


if __name__ == "__main__":
    main()
