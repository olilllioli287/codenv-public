#!/usr/bin/env python3
"""C560 / C561 / C562 純邏輯考卷：codenv-todo wake --commander。

- C560：區長喚醒自己的總指揮成功（實跑 codenv-todo.main 驗證 payload 白名單鍵＋輸出與 ListAgents ref 提示＋既有 wake "<名字>"、--by 忽略與 "-" 開頭聊天室名行為不變＋與 teamInfo 共用判定接線與壞樣本變異對照）
- C561：叫別區或別的總指揮被拒（子程序實跑 CLI 夾帶名字參數／多餘參數／未知旗標零請求拒絕＋無所屬 team 與同深度歧義清楚報錯＋BrowserServer 對 commander:true 夾帶 name 與紅線 1 白名單防線＋壞樣本變異對照）
- C562：總指揮已在線時回「已在線」不重開（實跑 codenv-todo.main 驗證已在線與「你就是總指揮」輸出＋Reconnect.swift 純函式 evaluateWakeCommanderState 含 pane 不在 workspace.panes 防重開與非 Claude 判斷＋壞樣本變異對照）

全程只用 /tmp 暫存隔離環境與原始碼靜態／變異對照，絕不開 App、不碰正式 state／偏好／~/.claude／剪貼簿。
"""
import contextlib
import importlib.machinery
import io
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

CASE_ID = sys.argv[1] if len(sys.argv) >= 2 else ""
ROOT = Path(sys.argv[2]).resolve() if len(sys.argv) >= 3 else Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Sources" / "Workbench"
CODENV_TODO = ROOT / "scripts" / "codenv-todo"

failures = []
passed = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global passed
    if ok:
        passed += 1
        print(f"  [PASS] {name}")
    else:
        failures.append(f"{name}: {detail}")
        print(f"  [FAIL] {name} — {detail}")


def load_cli_module():
    return importlib.machinery.SourceFileLoader("codenv_todo_wake_mod", str(CODENV_TODO)).load_module()


def run_cli_inproc(mod, argv: list[str], conv_id: str, responder):
    """以假 app_call 實跑真實 codenv-todo.main(argv)，擷取發送 payload、stdout、stderr 與 exit code。"""
    sent = []
    orig_app_call = mod.app_call
    old_conv = os.environ.get("CODENV_CONVERSATION")
    os.environ["CODENV_CONVERSATION"] = conv_id

    def fake_app_call(payload, feature, timeout=35, sent_hint=None):
        sent.append({"payload": dict(payload), "feature": feature})
        return responder(payload)

    mod.app_call = fake_app_call
    out_buf = io.StringIO()
    err_buf = io.StringIO()
    rc = 0
    try:
        with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
            try:
                mod.main(argv)
            except SystemExit as e:
                rc = e.code if isinstance(e.code, int) else (1 if e.code else 0)
    finally:
        mod.app_call = orig_app_call
        if old_conv is None:
            os.environ.pop("CODENV_CONVERSATION", None)
        else:
            os.environ["CODENV_CONVERSATION"] = old_conv
    return rc, out_buf.getvalue(), err_buf.getvalue(), sent


def make_isolated_env(sock_dir: Path, conv_id: str) -> dict:
    env = dict(os.environ)
    env["CODENV_BROWSER_DIR"] = str(sock_dir)
    env["CODENV_CONVERSATION"] = conv_id
    env.pop("CODENV_SCOPED_TOKEN", None)
    env.pop("CODENV_SOCKET", None)
    env["CODENV_STATE_DIR"] = str(sock_dir.parent / "state")
    env["CODENV_COLLAB_FILE"] = str(sock_dir.parent / "collab.json")
    return env


def run_cli_subproc(argv: list[str], env: dict) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(CODENV_TODO), *argv],
        capture_output=True,
        text=True,
        env=env,
        timeout=10,
    )


def audit_c560_sources(bs: str, rc: str, mw: str) -> list[str]:
    errs = []
    if "var wakeCommander:" not in bs:
        errs.append("BrowserServer.swift 缺少 wakeCommander handler")
    if "BrowserServer.shared.wakeCommander" not in mw:
        errs.append("MainWindow.swift 未接線 BrowserServer.shared.wakeCommander")
    if "func resolveWakeCommander(" not in rc:
        errs.append("Reconnect.swift 缺少 resolveWakeCommander")
    if "func executeWakeCommander(" not in rc:
        errs.append("Reconnect.swift 缺少 executeWakeCommander")
    if "func resolveWakeCommanderSession(" not in rc or "resolveWakeCommanderSession(of:" not in rc:
        errs.append("Reconnect.swift 缺少 wake 專用 resolveWakeCommanderSession(of:) 判定")
    if "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的" not in rc:
        errs.append("Reconnect.swift 缺少 ListAgents ref 提示")
    return errs


def audit_c561_sources(bs: str, rc: str) -> list[str]:
    errs = []
    if "allowedWakeCommanderKeys" not in bs:
        errs.append("BrowserServer.swift 缺少 allowedWakeCommanderKeys 白名單")
    if not re.search(r'"wake":\s*\["token",\s*"cmd",\s*"conv",\s*"name",\s*"commander"\]', bs):
        errs.append("BrowserServer.swift allowedRequestKeysByCommand 缺少 wake 白名單")
    if 'if req["name"] != nil' not in bs:
        errs.append("BrowserServer.swift parseWakeRequest 缺少 commander:true 禁帶 name 的把關")
    if "CFBooleanGetTypeID()" not in bs:
        errs.append("BrowserServer.swift parseWakeRequest 缺少嚴格布林型別檢查")
    if "setCommanderChatPermission" in bs or "setCommanderChatPermission" in rc:
        errs.append("wake 實作不得觸碰權限預設寫入")
    if "sendText(" in rc:
        errs.append("Reconnect.swift 不得在 wake 裡送訊息")
    if "func resolveWakeCommander(" in rc and "name:" in rc.split("func resolveWakeCommander(")[1].split(")")[0]:
        errs.append("resolveWakeCommander 不得接受外部目標 name 參數")
    if "case .ambiguous" not in rc or "team 歸屬不明確" not in rc or "case ambiguous(" not in rc:
        errs.append("同深度歧義缺少 fail-closed「team 歸屬不明確」處理")
    if "func resolveWakeCommanderSession(" not in rc:
        errs.append("Reconnect.swift 缺少 resolveWakeCommanderSession（不可兜底到第一個總指揮）")
    else:
        body = rc.split("func resolveWakeCommanderSession(", 1)[1].split("func resolveWakeCommander(", 1)[0]
        if "fallbackGroupID" in body or "commanderSessionID(" in body:
            errs.append("resolveWakeCommanderSession 不得使用 fallbackGroupID 或 commanderSessionID 兜底")
        if "sessions.first(where:" in body:
            errs.append("resolveWakeCommanderSession 不得兜底到第一個總指揮")
    return errs


def audit_c562_sources(rc: str) -> list[str]:
    errs = []
    if "static func evaluateWakeCommanderState(" not in rc:
        errs.append("Reconnect.swift 缺少可單測的純函式 evaluateWakeCommanderState")
    if "case .alreadyOnline(" not in rc:
        errs.append("Reconnect.swift executeWakeCommander 缺少 .alreadyOnline 短路分支")
    m_online = re.search(r"case \.alreadyOnline\([^)]*\):([\s\S]*?)return done\(reply\)", rc)
    if not m_online:
        errs.append("Reconnect.swift .alreadyOnline 分支未立即 return done(reply)")
    else:
        body = m_online.group(1)
        if '"alreadyRunning": true' not in body or "已在線" not in body:
            errs.append("Reconnect.swift .alreadyOnline 分支未回 alreadyRunning:true 與「已在線」")
        if "startWake(" in body or "wakeStart(" in body:
            errs.append("Reconnect.swift .alreadyOnline 分支誤呼叫 startWake／wakeStart")
    if "pane?.session.isRunning" not in rc:
        errs.append("Reconnect.swift wakeCommander 未讀取 pane?.session.isRunning")
    if "ClaudeSessions.registration(of: chief.claudeSession)" not in rc:
        errs.append("Reconnect.swift wakeCommander 未檢查 ClaudeSessions.registration 防 pane 不在 workspace.panes 時重開")
    if "case .nonClaude(" not in rc or "不需要喚醒" not in rc:
        errs.append("Reconnect.swift 缺少非 Claude 總指揮回「不需要喚醒」分支")
    if "你就是總指揮" not in rc:
        errs.append("Reconnect.swift 缺少「你就是總指揮」回覆")
    return errs


PYTHON_EXCEPTION_MARKERS = (
    "Traceback (most recent call last)",
    "Traceback",
    "NameError",
    "SyntaxError",
    "TypeError",
    "AttributeError",
    "ImportError",
    "KeyError",
)


def is_expected_cli_rejection(returncode: int, stderr: str, expected_rc: int, expected_substr: str) -> bool:
    """嚴格驗證 CLI 拒絕：必須符合預期非零碼與錯誤文字，且不得含 Python 例外或 socket 連線錯誤。"""
    if returncode != expected_rc or returncode == 0:
        return False
    if not stderr or not stderr.strip():
        return False
    for marker in PYTHON_EXCEPTION_MARKERS:
        if marker in stderr:
            return False
    if "找不到 codenv 的通道" in stderr or "socket" in stderr:
        return False
    return expected_substr in stderr


def run_c560() -> None:
    print("== C560：區長喚醒自己的總指揮成功（含 --by 與 '-' 開頭聊天室名相容） ==")
    lead_conv = "aaaaaaaa-1111-4111-8111-111111111111"
    chief_conv = "bbbbbbbb-2222-4222-8222-222222222222"
    mod = load_cli_module()

    def responder(req):
        if req.get("cmd") == "wake" and req.get("commander") is True:
            if "name" in req:
                return {"ok": False, "error": "wake --commander 不接受 name"}
            if req.get("conv") == lead_conv:
                return {
                    "ok": True,
                    "alreadyRunning": False,
                    "name": "codenv",
                    "commander": "codenv",
                    "id": chief_conv[:8],
                    "pid": 43210,
                    "placed": True,
                    "refHint": "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的",
                }
            return {"ok": False, "error": "找不到你所屬的總指揮"}
        if req.get("cmd") == "wake" and req.get("name") in ("施工-sonnet", "-dash-chat"):
            return {"ok": True, "name": req["name"], "pid": 54321, "placed": False}
        return {"ok": False, "error": "不預期的請求"}

    rc, stdout, stderr, sent = run_cli_inproc(mod, ["wake", "--commander"], lead_conv, responder)
    check("區長執行 wake --commander 回傳碼 0", rc == 0, f"rc={rc}, stderr={stderr!r}")
    check("只送出 1 次請求", len(sent) == 1, f"count={len(sent)}")
    if sent:
        req = sent[0]["payload"]
        check(
            "請求僅含白名單鍵（cmd=wake, commander=True, conv）且無 name",
            set(req.keys()) == {"cmd", "commander", "conv"}
            and req["cmd"] == "wake"
            and req["commander"] is True
            and req["conv"] == lead_conv
            and "name" not in req,
            f"req={req!r}",
        )
    check(
        "輸出包含已喚醒總指揮、名稱、PID 與 ListAgents ref 提示",
        "已喚醒總指揮" in stdout
        and "codenv" in stdout
        and "43210" in stdout
        and "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的" in stdout,
        f"stdout={stdout!r}",
    )

    # wake --commander --by foo：接受並忽略 --by，不影響白名單請求
    rc_cmd_by, stdout_cmd_by, stderr_cmd_by, sent_cmd_by = run_cli_inproc(
        mod, ["wake", "--commander", "--by", "foo"], lead_conv, responder
    )
    check(
        "wake --commander --by foo 接受並忽略 --by 成功",
        rc_cmd_by == 0
        and len(sent_cmd_by) == 1
        and sent_cmd_by[0]["payload"] == {"cmd": "wake", "commander": True, "conv": lead_conv}
        and "已喚醒總指揮" in stdout_cmd_by,
        f"rc={rc_cmd_by}, stderr={stderr_cmd_by!r}, sent={sent_cmd_by!r}, stdout={stdout_cmd_by!r}",
    )

    # 既有 wake "<名字>" 與 wake "<名字>" --by foo 行為完全不變（auto-watch 新增白名單鍵 watchMode=default）
    rc_named, stdout_named, stderr_named, sent_named = run_cli_inproc(mod, ["wake", "施工-sonnet"], lead_conv, responder)
    check("既有 wake \"<名字>\" 回傳碼 0", rc_named == 0, f"rc={rc_named}, stderr={stderr_named!r}")
    check(
        "既有 wake 請求維持 name + conv + watchMode=default（不帶 commander）",
        len(sent_named) == 1
        and sent_named[0]["payload"] == {"cmd": "wake", "name": "施工-sonnet", "conv": lead_conv, "watchMode": "default"},
        f"sent={sent_named!r}",
    )
    check(
        "既有 wake 輸出格式保持不變",
        stdout_named.strip() == "已喚醒：施工-sonnet（程序 54321，不在版面上）",
        f"stdout={stdout_named!r}",
    )

    rc_named_by, stdout_named_by, stderr_named_by, sent_named_by = run_cli_inproc(
        mod, ["wake", "施工-sonnet", "--by", "foo"], lead_conv, responder
    )
    check(
        "舊行為 wake \"名\" --by foo 仍成功且忽略 --by",
        rc_named_by == 0
        and len(sent_named_by) == 1
        and sent_named_by[0]["payload"] == {"cmd": "wake", "name": "施工-sonnet", "conv": lead_conv, "watchMode": "default"}
        and stdout_named_by.strip() == "已喚醒：施工-sonnet（程序 54321，不在版面上）",
        f"rc={rc_named_by}, stderr={stderr_named_by!r}, sent={sent_named_by!r}",
    )

    # 以 "-" 開頭的聊天室名字（非已知旗標）在 wake "<名字>" 模式下維持舊行為當成名字
    rc_dash, stdout_dash, stderr_dash, sent_dash = run_cli_inproc(mod, ["wake", "-dash-chat"], lead_conv, responder)
    check(
        "名字以 '-' 開頭的聊天室在 wake \"<名字>\" 模式下維持舊行為成功",
        rc_dash == 0
        and len(sent_dash) == 1
        and sent_dash[0]["payload"] == {"cmd": "wake", "name": "-dash-chat", "conv": lead_conv, "watchMode": "default"}
        and "-dash-chat" in stdout_dash,
        f"rc={rc_dash}, stderr={stderr_dash!r}, sent={sent_dash!r}",
    )

    bs = (SOURCES / "BrowserServer.swift").read_text(encoding="utf-8")
    rc_src = (SOURCES / "Reconnect.swift").read_text(encoding="utf-8")
    mw = (SOURCES / "MainWindow.swift").read_text(encoding="utf-8")
    errs = audit_c560_sources(bs, rc_src, mw)
    check("產品原始碼具備完整的 wake --commander 接線與專用歸屬判定", not errs, "; ".join(errs))

    # 壞樣本變異對照：移除 MainWindow 接線、專用歸屬判定或 ref 提示必紅
    bad_mw = mw.replace("BrowserServer.shared.wakeCommander", "// removed")
    check("壞樣本對照（必紅）— 移除 MainWindow wakeCommander 接線", len(audit_c560_sources(bs, rc_src, bad_mw)) > 0, "未檢出")
    bad_rc = rc_src.replace("喚醒後一律重新 ListAgents 取 ref，不要沿用舊的", "")
    check("壞樣本對照（必紅）— 移除 ListAgents ref 提示", len(audit_c560_sources(bs, bad_rc, mw)) > 0, "未檢出")
    bad_rc_res = rc_src.replace("resolveWakeCommanderSession(of:", "commander(of:")
    check("壞樣本對照（必紅）— 移除 wake 專用 resolveWakeCommanderSession 判定", len(audit_c560_sources(bs, bad_rc_res, mw)) > 0, "未檢出")


def run_c561() -> None:
    print("== C561：叫別區或別的總指揮被拒（CLI 夾帶參數與偽造請求鍵皆無法繞過） ==")
    lead_conv = "aaaaaaaa-1111-4111-8111-111111111111"

    # 0. 確認 codenv-todo 確實定義 print_help 與 usage_error，且 wake --help / -h 實跑正常無例外
    mod = load_cli_module()
    check(
        "scripts/codenv-todo 確實定義可呼叫的 print_help 與 usage_error",
        callable(getattr(mod, "print_help", None)) and callable(getattr(mod, "usage_error", None)),
        f"print_help={getattr(mod, 'print_help', None)!r}, usage_error={getattr(mod, 'usage_error', None)!r}",
    )

    # 1. 子程序實跑反向題：指向空暫存 browser 目錄，所有夾帶名字或多餘旗標必須在連 socket 前以預期錯誤文字拒絕（Python 例外一律判失敗）
    with tempfile.TemporaryDirectory(prefix="codenv-c561-", dir="/tmp") as tmp:
        sock_dir = Path(tmp) / "browser"
        sock_dir.mkdir(mode=0o700)
        env = make_isolated_env(sock_dir, lead_conv)

        for help_flag in ("--help", "-h"):
            help_proc = run_cli_subproc(["wake", help_flag], env)
            help_ok = (
                help_proc.returncode == 0
                and "用法：codenv-todo wake" in help_proc.stdout
                and not help_proc.stderr.strip()
            )
            check(
                f"codenv-todo wake {help_flag} 走 print_help 正常印用法無例外",
                help_ok,
                f"rc={help_proc.returncode}, stdout={help_proc.stdout.strip()!r}, stderr={help_proc.stderr.strip()!r}",
            )

        bad_cli_invocations = [
            (["wake", "--commander", "工具總指揮"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "研究區聊天室"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "工具總指揮", "--commander"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", ""], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "--commander"], 2, "重複指定旗標：--commander"),
            (["wake", "--commander=工具總指揮"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "--by", "foo", "工具總指揮"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "--target", "工具總指揮"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "--bypass"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--commander", "--help"], 2, "wake --commander 不接受聊天室名字或其他參數"),
            (["wake", "--unknown", "施工-sonnet"], 1, '用法：codenv-todo wake "<聊天室名字>"'),
            (["wake", "--commander", "--by"], 1, "--by 後面要接名字"),
        ]
        for argv, expected_rc, expected_err in bad_cli_invocations:
            proc = run_cli_subproc(argv, env)
            ok = is_expected_cli_rejection(proc.returncode, proc.stderr, expected_rc, expected_err)
            check(
                f"CLI 子程序在連 socket 前以預期訊息拒絕：codenv-todo {' '.join(argv)}",
                ok,
                f"rc={proc.returncode} (want {expected_rc}), want_err={expected_err!r}, stderr={proc.stderr.strip()!r}",
            )

        # 壞樣本自檢：Python 例外（Traceback／NameError）必須判為失敗
        fake_tb = 'Traceback (most recent call last):\n  File "codenv-todo", line 2338\nNameError: name \'usage_error\' is not defined\n'
        check(
            "壞樣本對照（必紅）— Python Traceback／NameError 必須判失敗",
            not is_expected_cli_rejection(1, fake_tb, 2, "wake --commander 不接受聊天室名字或其他參數")
            and not is_expected_cli_rejection(1, fake_tb, 1, "NameError"),
            "Traceback／NameError 被誤判通過",
        )

    # 2. 不屬於任何 team 時，App 回報明確錯誤 → CLI 非零退出並印錯誤
    rc_orphan, _, err_orphan, sent_orphan = run_cli_inproc(
        mod,
        ["wake", "--commander"],
        "cccccccc-3333-4333-8333-333333333333",
        lambda req: {"ok": False, "error": "找不到你所屬的總指揮（你不屬於任何總指揮 team）"},
    )
    check(
        "無所屬 team 時 CLI 清楚報錯並以非零退出",
        rc_orphan != 0 and len(sent_orphan) == 1 and "不屬於任何總指揮 team" in err_orphan,
        f"rc={rc_orphan}, stderr={err_orphan!r}",
    )

    # 3. 產品原始碼防偽造、同深度歧義 fail-closed、無兜底與紅線 1 靜態檢查 + 壞樣本變異對照
    bs = (SOURCES / "BrowserServer.swift").read_text(encoding="utf-8")
    rc_src = (SOURCES / "Reconnect.swift").read_text(encoding="utf-8")
    errs = audit_c561_sources(bs, rc_src)
    check("BrowserServer 與 Reconnect 防偽造／歧義／禁兜底與紅線 1 靜態檢查", not errs, "; ".join(errs))

    bad_bs_1 = bs.replace('if req["name"] != nil', "if false")
    check("壞樣本對照（必紅）— 移除 parseWakeRequest 的 name 禁帶把關", len(audit_c561_sources(bad_bs_1, rc_src)) > 0, "未檢出")
    bad_bs_2 = bs.replace("allowedWakeCommanderKeys", "removedKeys")
    check("壞樣本對照（必紅）— 移除 allowedWakeCommanderKeys 白名單", len(audit_c561_sources(bad_bs_2, rc_src)) > 0, "未檢出")
    bad_bs_3 = bs.replace("CFBooleanGetTypeID()", "0 /* relaxed */")
    check("壞樣本對照（必紅）— 放寬 commander 嚴格布林檢查", len(audit_c561_sources(bad_bs_3, rc_src)) > 0, "未檢出")
    bad_rc_amb = rc_src.replace("team 歸屬不明確", "取第一個")
    check("壞樣本對照（必紅）— 移除同深度歧義 fail-closed 報錯", len(audit_c561_sources(bs, bad_rc_amb)) > 0, "未檢出")
    bad_rc_fallback = rc_src.replace(
        "if let only = matched.first { return .matched(only) }",
        "if let only = matched.first { return .matched(only) }\n        if let first = sessions.first(where: { $0.area == nil && $0.groups != nil }) { return .matched(first) }",
    )
    check("壞樣本對照（必紅）— 恢復孤立組兜底到第一個總指揮", len(audit_c561_sources(bs, bad_rc_fallback)) > 0, "未檢出")


def run_c562() -> None:
    print("== C562：總指揮已在線時回「已在線」不重開（含「你就是總指揮」與未掛載 pane 防重開） ==")
    lead_conv = "aaaaaaaa-1111-4111-8111-111111111111"
    chief_conv = "bbbbbbbb-2222-4222-8222-222222222222"
    mod = load_cli_module()
    start_attempts = {"count": 0}

    def responder(req):
        if req.get("cmd") != "wake" or req.get("commander") is not True:
            return {"ok": False, "error": "預期 wake --commander"}
        if req.get("conv") == lead_conv:
            return {
                "ok": True,
                "alreadyRunning": True,
                "name": "codenv",
                "commander": "codenv",
                "id": chief_conv[:8],
                "pid": 77777,
                "placed": True,
                "note": "已在線（程序 77777），不重開",
                "refHint": "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的",
            }
        if req.get("conv") == chief_conv:
            return {
                "ok": True,
                "selfCommander": True,
                "alreadyRunning": True,
                "name": "codenv",
                "commander": "codenv",
                "id": chief_conv[:8],
                "placed": True,
                "note": "你就是總指揮",
            }
        start_attempts["count"] += 1
        return {"ok": False, "error": "未知呼叫者"}

    rc_online, stdout_online, stderr_online, sent_online = run_cli_inproc(
        mod, ["wake", "--commander"], lead_conv, responder
    )
    check("總指揮已在線時回傳碼 0", rc_online == 0, f"rc={rc_online}, stderr={stderr_online!r}")
    check(
        "輸出明確含「已在線」、原 PID 且含 ListAgents 提示，不重開",
        "已在線" in stdout_online
        and "77777" in stdout_online
        and "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的" in stdout_online
        and "已喚醒總指揮" not in stdout_online
        and start_attempts["count"] == 0,
        f"stdout={stdout_online!r}, starts={start_attempts['count']}",
    )

    rc_self, stdout_self, stderr_self, sent_self = run_cli_inproc(
        mod, ["wake", "--commander"], chief_conv, responder
    )
    check("呼叫者本身就是總指揮時回傳碼 0", rc_self == 0, f"rc={rc_self}, stderr={stderr_self!r}")
    check(
        "輸出回「你就是總指揮」且未重開",
        "你就是總指揮" in stdout_self and start_attempts["count"] == 0,
        f"stdout={stdout_self!r}, starts={start_attempts['count']}",
    )
    all_sent = sent_online + sent_self
    check(
        "共送出 2 次請求且皆無 name 鍵",
        len(all_sent) == 2 and all("name" not in r["payload"] for r in all_sent),
        f"sent={all_sent!r}",
    )

    rc_src = (SOURCES / "Reconnect.swift").read_text(encoding="utf-8")
    errs = audit_c562_sources(rc_src)
    check("Reconnect.swift 純函式在線判斷、未掛載 pane 防重開與你就是總指揮契約檢查", not errs, "; ".join(errs))

    bad_rc_1 = rc_src.replace("case .alreadyOnline(", "case .disabled(")
    check("壞樣本對照（必紅）— 移除 .alreadyOnline 短路（會在線重開）", len(audit_c562_sources(bad_rc_1)) > 0, "未檢出")
    bad_rc_2 = rc_src.replace("return done(reply)", "runtime.startWake(chief) { _ in }; return done(reply)", 1)
    check("壞樣本對照（必紅）— 在線分支誤呼叫 startWake", len(audit_c562_sources(bad_rc_2)) > 0, "未檢出")
    bad_rc_3 = rc_src.replace("ClaudeSessions.registration(of: chief.claudeSession)", "nil")
    check("壞樣本對照（必紅）— 移除登錄檔存活檢查（pane 不在 workspace.panes 會誤判離線）", len(audit_c562_sources(bad_rc_3)) > 0, "未檢出")


def main() -> int:
    if CASE_ID == "C560":
        run_c560()
    elif CASE_ID == "C561":
        run_c561()
    elif CASE_ID == "C562":
        run_c562()
    else:
        print(f"未知案例：{CASE_ID}（僅支援 C560、C561、C562）", file=sys.stderr)
        return 2
    print(f"{CASE_ID} 完成：通過 {passed}、失敗 {len(failures)}")
    if failures:
        for f in failures:
            print(f"  失敗細節：{f}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
