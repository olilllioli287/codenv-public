#!/usr/bin/env python3
"""C625 純邏輯考卷：新 CLI 連舊 App 擋 watchMode 單次退回重送。

以 in-process FakeUnixSocket 攔截 socket.socket，直接執行真實 scripts/codenv-todo.main(argv)
與 app_call(...) 完整路徑（含讀 token/socket 檔、JSON 序列化、\\n 分界、重開連線、stderr 提示、
逾時／連不上例外處理與結束碼），避免受沙盒 AF_UNIX connect 限制且不碰任何正式資料。

驗證要點：
1. wake／send／send --wait 遇到舊 App 僅因 watchMode 被白名單拒絕時，拿掉 watchMode 重送一次並成功：
   - stderr 恰好印出一行「App 版本較舊，已略過 watchMode；重開 App 後生效」
   - stdout 與 exit code 與原本成功時一致（send --wait 保留等待回覆與 timeout 語意）
   - 重送請求不含 watchMode，其餘鍵值與 dispatchID 與首送完全相同
2. 其他未授權參數、watchMode 連同別的未授權鍵（雙順序）、不匹配指令的錯誤、一般錯誤、
   socket 逾時（CODENV_SEND_CLIENT_TIMEOUT）與連不上（ECONNREFUSED）一律不重送。
3. 重送最多一次：重送仍回失敗或異常仍回 watchMode 拒絕時皆立即報錯停止，總請求數嚴格等於 2。
4. 新版 App 直接接受 watchMode 時不重送且無 stderr 提示（總請求數嚴格等於 1）。
5. 靜態安全核對：BrowserServer.swift 在 serve(_:) 派進主執行緒及 handle(_:done:) 進指令 switch 前先驗鍵白名單。
"""

import contextlib
import errno
import importlib.machinery
import io
import json
import os
import re
import shutil
import socket
import sys
import tempfile
import types
import uuid
from pathlib import Path

NOTICE_LINE = "App 版本較舊，已略過 watchMode；重開 App 後生效"


def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


class InProcSocketHub:
    """In-process Unix socket 模擬器：驗證 app_call 真實連線、分幀、關閉與每次請求內容。"""

    def __init__(self, browser_dir: Path):
        self.browser_dir = browser_dir
        self.browser_dir.mkdir(parents=True, exist_ok=True)
        self.token = "tok-" + uuid.uuid4().hex
        self.sock_path = str(browser_dir / "ctl.sock")
        (browser_dir / "token").write_text(self.token, encoding="utf-8")
        (browser_dir / "socket").write_text(self.sock_path, encoding="utf-8")
        self.requests = []
        self.timeouts = []
        self.connect_attempts = 0
        self.open_sockets = 0
        self.responder = None
        self.connect_error = None

    def make_socket_cls(self):
        hub = self

        class FakeUnixSocket:
            def __init__(self, family, sock_type, *args, **kwargs):
                assert_true(family == socket.AF_UNIX, f"預期 AF_UNIX，實際 {family!r}")
                assert_true(sock_type == socket.SOCK_STREAM, f"預期 SOCK_STREAM，實際 {sock_type!r}")
                self._timeout = None
                self._connected = False
                self._closed = False
                self._send_buf = bytearray()
                self._recv_buf = b""
                self._recv_off = 0
                self._pending_err = None
                hub.open_sockets += 1

            def settimeout(self, t):
                assert_true(not self._closed, "不得對已關閉 socket 呼叫 settimeout")
                self._timeout = t

            def connect(self, path):
                assert_true(not self._closed, "不得對已關閉 socket 呼叫 connect")
                assert_true(path == hub.sock_path, f"連到非預期 socket 路徑：{path!r} != {hub.sock_path!r}")
                hub.connect_attempts += 1
                if hub.connect_error is not None:
                    raise hub.connect_error
                self._connected = True

            def sendall(self, data: bytes):
                assert_true(self._connected and not self._closed, "sendall 前必須已連線且未關閉")
                self._send_buf.extend(data)
                if b"\n" in self._send_buf:
                    line = bytes(self._send_buf).split(b"\n", 1)[0]
                    req = json.loads(line.decode("utf-8"))
                    assert_true(req.get("token") == hub.token, f"token 不符：{req.get('token')!r}")
                    idx = len(hub.requests)
                    hub.requests.append(dict(req))
                    hub.timeouts.append(self._timeout)
                    try:
                        resp = hub.responder(req, idx, self._timeout)
                        self._recv_buf = (json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8")
                        self._recv_off = 0
                    except BaseException as exc:
                        self._pending_err = exc

            def recv(self, bufsize: int) -> bytes:
                assert_true(self._connected and not self._closed, "recv 前必須已連線且未關閉")
                if self._pending_err is not None:
                    err = self._pending_err
                    self._pending_err = None
                    raise err
                if self._recv_off >= len(self._recv_buf):
                    return b""
                chunk = self._recv_buf[self._recv_off:self._recv_off + bufsize]
                self._recv_off += len(chunk)
                return chunk

            def close(self):
                if not self._closed:
                    self._closed = True
                    hub.open_sockets -= 1

        return FakeUnixSocket

    def snapshot_count(self) -> int:
        return len(self.requests)

    def requests_since(self, start_idx: int):
        return [dict(r) for r in self.requests[start_idx:]]

    def timeouts_since(self, start_idx: int):
        return list(self.timeouts[start_idx:])


def load_cli_module(cli_path: str):
    return importlib.machinery.SourceFileLoader("codenv_todo_c625_mod", cli_path).load_module()


def make_isolated_env(tmp: Path, browser_dir: Path, conv_id: str, extra_env=None) -> dict:
    env = {
        "CODENV_BROWSER_DIR": str(browser_dir),
        "CODENV_STATE_DIR": str(tmp / "state"),
        "CODENV_COLLAB_FILE": str(tmp / "collab.json"),
        "CODENV_CONVERSATION": conv_id,
    }
    if extra_env:
        env.update(extra_env)
    return env


def run_cli_inproc(mod, hub: InProcSocketHub, argv, env_overrides: dict):
    """直接跑真實 codenv-todo.main(argv) 與 app_call，僅以 FakeUnixSocket 攔截 socket.socket。"""
    managed_keys = set(env_overrides.keys()) | {
        "CODENV_SCOPED_TOKEN",
        "CODENV_SOCKET",
        "CODENV_COMPACT_DIR",
        "CODENV_SEND_CLIENT_TIMEOUT",
        "CODENV_BROWSER_DIR",
        "CODENV_STATE_DIR",
        "CODENV_COLLAB_FILE",
        "CODENV_CONVERSATION",
    }
    saved_env = {k: os.environ.get(k) for k in managed_keys}
    saved_scoped = getattr(mod, "SCOPED_TOKEN", None)
    orig_socket_cls = socket.socket

    for k in ("CODENV_SCOPED_TOKEN", "CODENV_SOCKET", "CODENV_COMPACT_DIR", "CODENV_SEND_CLIENT_TIMEOUT"):
        os.environ.pop(k, None)
    for k, v in env_overrides.items():
        os.environ[k] = v
    mod.SCOPED_TOKEN = None
    socket.socket = hub.make_socket_cls()

    out_buf = io.StringIO()
    err_buf = io.StringIO()
    rc = 0
    try:
        with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
            try:
                mod.main(list(argv))
            except SystemExit as e:
                rc = e.code if isinstance(e.code, int) else (1 if e.code else 0)
    finally:
        socket.socket = orig_socket_cls
        mod.SCOPED_TOKEN = saved_scoped
        for k, prev in saved_env.items():
            if prev is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = prev

    return types.SimpleNamespace(returncode=rc, stdout=out_buf.getvalue(), stderr=err_buf.getvalue())


def assert_retry_stripped_only_watch_mode(first_req: dict, second_req: dict):
    assert_true("watchMode" in first_req, f"首送應包含 watchMode：{first_req!r}")
    assert_true("watchMode" not in second_req, f"重送不得包含 watchMode：{second_req!r}")
    stripped = {k: v for k, v in first_req.items() if k != "watchMode"}
    assert_true(
        stripped == second_req,
        f"除 watchMode 外所有鍵值必須完全相同：first-stripped={stripped!r}, second={second_req!r}",
    )


def audit_browser_server_order(root: Path):
    bs = (root / "Sources" / "Workbench" / "BrowserServer.swift").read_text(encoding="utf-8")
    m_serve = re.search(r"private func serve\([^\n]+\n([\s\S]*?)\n\s*private func reply\(", bs)
    assert_true(m_serve is not None, "找不到 BrowserServer.serve(_:)")
    serve_body = m_serve.group(1)
    pos_whitelist = serve_body.find("requestKeyWhitelistError(for: req0)")
    pos_dispatch_main = serve_body.find("DispatchQueue.main.async { self.handle(req, done: finish) }")
    assert_true(pos_whitelist != -1, "serve(_:) 缺少 requestKeyWhitelistError(for: req0)")
    assert_true(pos_dispatch_main != -1, "serve(_:) 缺少 DispatchQueue.main.async handle 派送")
    assert_true(
        pos_whitelist < pos_dispatch_main,
        f"serve(_:) 必須先驗 requestKeyWhitelistError 再派送 handle（{pos_whitelist} vs {pos_dispatch_main}）",
    )

    m_handle = re.search(r"private func handle\([^\n]+\n([\s\S]*?)switch req\[\"cmd\"\]", bs)
    assert_true(m_handle is not None, "找不到 BrowserServer.handle(_:done:) 與 switch req[\"cmd\"]")
    assert_true(
        "requestKeyWhitelistError(for: req" in m_handle.group(1),
        "handle(_:done:) 在 switch req[\"cmd\"] 前缺少 requestKeyWhitelistError 驗證",
    )


def run_cases(root: Path, cli: str, tmp: Path):
    browser_dir = tmp / "browser"
    (tmp / "state").mkdir(parents=True, exist_ok=True)
    conv_id = "aaaaaaaa-1111-4111-8111-111111111111"
    mod = load_cli_module(cli)
    hub = InProcSocketHub(browser_dir)
    expected_total_requests = 0

    env = make_isolated_env(tmp, browser_dir, conv_id)

    # 1) wake 舊 App 擋 watchMode -> 重送成功 + stderr 提示 + 總請求 == 2
    start = hub.snapshot_count()
    def resp_wake_old(req, idx, timeout):
        if "watchMode" in req:
            return {"ok": False, "error": "指令 wake 不接受未授權參數：watchMode"}
        return {"ok": True, "name": req.get("name"), "pid": 12345, "placed": True}
    hub.responder = resp_wake_old
    p1 = run_cli_inproc(mod, hub, ["wake", "W1"], env)
    reqs1 = hub.requests_since(start)
    expected_total_requests += 2
    assert_true(p1.returncode == 0, f"[wake fallback] rc={p1.returncode}, out={p1.stdout!r}, err={p1.stderr!r}")
    assert_true("已喚醒：W1（程序 12345）" in p1.stdout, f"[wake fallback] stdout 非預期：{p1.stdout!r}")
    assert_true(p1.stderr == NOTICE_LINE + "\n", f"[wake fallback] stderr 非預期：{p1.stderr!r}")
    assert_true(len(reqs1) == 2, f"[wake fallback] 應送 2 次，實際 {len(reqs1)}")
    assert_true(reqs1[0].get("watchMode") == "default", f"[wake fallback] 首送應帶 watchMode=default：{reqs1[0]!r}")
    assert_retry_stripped_only_watch_mode(reqs1[0], reqs1[1])
    print("  [PASS] 1. wake 舊 App 擋 watchMode 單次退回重送成功")

    # 2a) send（自動產生 dispatchID）舊 App 擋 watchMode -> 重送成功 + dispatchID 保留 + 總請求 == 2
    start = hub.snapshot_count()
    def resp_send_old(req, idx, timeout):
        if "watchMode" in req:
            return {"ok": False, "error": "指令 send 不接受未授權參數：watchMode"}
        return {
            "ok": True,
            "id": "11111111",
            "name": req.get("target"),
            "engine": "claude",
            "sent": True,
            "messageID": req.get("dispatchID"),
        }
    hub.responder = resp_send_old
    p2a = run_cli_inproc(mod, hub, ["send", "W1", "hello-auto"], env)
    reqs2a = hub.requests_since(start)
    expected_total_requests += 2
    assert_true(p2a.returncode == 0, f"[send auto dispatchID] rc={p2a.returncode}, err={p2a.stderr!r}")
    assert_true(len(reqs2a) == 2, f"[send auto dispatchID] 應送 2 次，實際 {len(reqs2a)}")
    did_a = reqs2a[0].get("dispatchID")
    assert_true(bool(did_a) and reqs2a[1].get("dispatchID") == did_a, f"[send auto dispatchID] dispatchID 必相同：{reqs2a!r}")
    assert_true(f"已送出：W1（id 11111111，引擎 claude，messageID {did_a}）" in p2a.stdout, f"[send auto dispatchID] stdout={p2a.stdout!r}")
    assert_true(p2a.stderr == NOTICE_LINE + "\n", f"[send auto dispatchID] stderr={p2a.stderr!r}")
    assert_true(reqs2a[0].get("watchMode") == "default", f"[send auto dispatchID] 首送應帶 watchMode=default：{reqs2a[0]!r}")
    assert_retry_stripped_only_watch_mode(reqs2a[0], reqs2a[1])
    print("  [PASS] 2a. send（自動 dispatchID）舊 App 擋 watchMode 單次退回重送成功")

    # 2b) send（顯式 --dispatch-id）舊 App 擋 watchMode -> 重送沿用同一 dispatchID
    explicit_did = "dddddddd-2222-4222-8222-222222222222"
    start = hub.snapshot_count()
    p2b = run_cli_inproc(mod, hub, ["send", "W1", "hello-explicit", "--dispatch-id", explicit_did], env)
    reqs2b = hub.requests_since(start)
    expected_total_requests += 2
    assert_true(p2b.returncode == 0, f"[send explicit dispatchID] rc={p2b.returncode}, err={p2b.stderr!r}")
    assert_true(len(reqs2b) == 2, f"[send explicit dispatchID] 應送 2 次，實際 {len(reqs2b)}")
    assert_true(
        reqs2b[0].get("dispatchID") == explicit_did and reqs2b[1].get("dispatchID") == explicit_did,
        f"[send explicit dispatchID] dispatchID 必為 {explicit_did}：{reqs2b!r}",
    )
    assert_true(f"messageID {explicit_did}" in p2b.stdout, f"[send explicit dispatchID] stdout={p2b.stdout!r}")
    assert_true(p2b.stderr == NOTICE_LINE + "\n", f"[send explicit dispatchID] stderr={p2b.stderr!r}")
    assert_retry_stripped_only_watch_mode(reqs2b[0], reqs2b[1])
    print("  [PASS] 2b. send（--dispatch-id）舊 App 擋 watchMode 保留同 ID 重送成功")

    # 3) send --wait 舊 App 擋 watchMode -> 重送成功且保留 wait/timeout/dispatchID/client_timeout/回覆輸出
    start = hub.snapshot_count()
    def resp_send_wait_old(req, idx, timeout):
        if "watchMode" in req:
            return {"ok": False, "error": "指令 send 不接受未授權參數：watchMode"}
        return {
            "ok": True,
            "id": "11111111",
            "name": req.get("target"),
            "engine": "claude",
            "sent": True,
            "messageID": req.get("dispatchID"),
            "reply": "已完成回覆",
        }
    hub.responder = resp_send_wait_old
    p3 = run_cli_inproc(mod, hub, ["send", "W1", "wait-msg", "--wait", "--timeout", "45"], env)
    reqs3 = hub.requests_since(start)
    timeouts3 = hub.timeouts_since(start)
    expected_total_requests += 2
    assert_true(p3.returncode == 0, f"[send --wait] rc={p3.returncode}, err={p3.stderr!r}")
    assert_true(len(reqs3) == 2, f"[send --wait] 應送 2 次，實際 {len(reqs3)}")
    assert_true(reqs3[0].get("watchMode") == "off", f"[send --wait] 首送應帶 watchMode=off：{reqs3[0]!r}")
    assert_true(reqs3[1].get("wait") is True and reqs3[1].get("timeout") == 45, f"[send --wait] wait/timeout 不可變：{reqs3[1]!r}")
    assert_true(timeouts3 == [55, 55], f"[send --wait] client timeout 應保持 55s：{timeouts3!r}")
    assert_retry_stripped_only_watch_mode(reqs3[0], reqs3[1])
    assert_true("已送出：W1" in p3.stdout and "回答：\n已完成回覆" in p3.stdout, f"[send --wait] stdout={p3.stdout!r}")
    assert_true(p3.stderr == NOTICE_LINE + "\n", f"[send --wait] stderr={p3.stderr!r}")
    print("  [PASS] 3. send --wait 舊 App 擋 watchMode 退回重送成功且語意不變")

    # 4) 其他未授權參數不重送（總請求 == 1）
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "指令 send 不接受未授權參數：bypass"}
    p4 = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs4 = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p4.returncode != 0, f"[other unauth] 應失敗，實際 rc={p4.returncode}")
    assert_true("指令 send 不接受未授權參數：bypass" in p4.stderr, f"[other unauth] stderr={p4.stderr!r}")
    assert_true(NOTICE_LINE not in p4.stderr, f"[other unauth] 不得印 fallback 提示：{p4.stderr!r}")
    assert_true(len(reqs4) == 1, f"[other unauth] 應嚴格送 1 次，實際 {len(reqs4)}")
    print("  [PASS] 4. 其他未授權參數不重送")

    # 5a) watchMode 連同別的未授權鍵（watchFile、watchMode）不重送
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "指令 send 不接受未授權參數：watchFile、watchMode"}
    p5a = run_cli_inproc(mod, hub, ["send", "W1", "msg", "--watch-file", str(tmp / "out.md")], env)
    reqs5a = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p5a.returncode != 0, f"[multi key 5a] 應失敗，實際 rc={p5a.returncode}")
    assert_true("watchFile、watchMode" in p5a.stderr, f"[multi key 5a] stderr={p5a.stderr!r}")
    assert_true(NOTICE_LINE not in p5a.stderr, f"[multi key 5a] 不得印 fallback 提示：{p5a.stderr!r}")
    assert_true(len(reqs5a) == 1, f"[multi key 5a] 應嚴格送 1 次，實際 {len(reqs5a)}")

    # 5b) watchMode 在前的多鍵（watchMode、zzz）不重送
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "指令 send 不接受未授權參數：watchMode、zzz"}
    p5b = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs5b = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p5b.returncode != 0, f"[multi key 5b] 應失敗，實際 rc={p5b.returncode}")
    assert_true("watchMode、zzz" in p5b.stderr, f"[multi key 5b] stderr={p5b.stderr!r}")
    assert_true(NOTICE_LINE not in p5b.stderr, f"[multi key 5b] 不得印 fallback 提示：{p5b.stderr!r}")
    assert_true(len(reqs5b) == 1, f"[multi key 5b] 應嚴格送 1 次，實際 {len(reqs5b)}")

    # 5c) 錯誤指令名與實際請求不符（send 收到「指令 wake ...」）不重送
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "指令 wake 不接受未授權參數：watchMode"}
    p5c = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs5c = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p5c.returncode != 0, f"[cmd mismatch 5c] 應失敗，實際 rc={p5c.returncode}")
    assert_true(NOTICE_LINE not in p5c.stderr, f"[cmd mismatch 5c] 不得印 fallback 提示：{p5c.stderr!r}")
    assert_true(len(reqs5c) == 1, f"[cmd mismatch 5c] 應嚴格送 1 次，實際 {len(reqs5c)}")

    # 5d) 錯誤字串沒綁指令名（泛用「不接受未授權參數：watchMode」）也不重送（App 實際輸出一律帶「指令 <cmd>」）
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "不接受未授權參數：watchMode"}
    p5d = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs5d = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p5d.returncode != 0, f"[unbound 5d] 應失敗，實際 rc={p5d.returncode}")
    assert_true(NOTICE_LINE not in p5d.stderr, f"[unbound 5d] 不得印 fallback 提示：{p5d.stderr!r}")
    assert_true(len(reqs5d) == 1, f"[unbound 5d] 應嚴格送 1 次，實際 {len(reqs5d)}")
    print("  [PASS] 5. watchMode 連同別的未授權鍵（雙順序）、指令名不符、未綁指令名皆不重送")

    # 6a) 重送仍失敗（回業務錯誤）-> 回報重送後錯誤、無成功提示、總請求 == 2
    start = hub.snapshot_count()
    def resp_retry_other_err(req, idx, timeout):
        if "watchMode" in req:
            return {"ok": False, "error": "指令 send 不接受未授權參數：watchMode"}
        return {"ok": False, "error": "找不到目標聊天室"}
    hub.responder = resp_retry_other_err
    p6a = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs6a = hub.requests_since(start)
    expected_total_requests += 2
    assert_true(p6a.returncode != 0, f"[retry err 6a] 應失敗，實際 rc={p6a.returncode}")
    assert_true("找不到目標聊天室" in p6a.stderr, f"[retry err 6a] stderr={p6a.stderr!r}")
    assert_true(NOTICE_LINE not in p6a.stderr, f"[retry err 6a] 重送失敗不得印成功提示：{p6a.stderr!r}")
    assert_true(len(reqs6a) == 2, f"[retry err 6a] 應嚴格送 2 次，實際 {len(reqs6a)}")

    # 6b) 重送仍回同樣 watchMode 拒絕（異常伺服器）-> 最多重送 1 次、不無限迴圈、總請求 == 2
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "指令 send 不接受未授權參數：watchMode"}
    p6b = run_cli_inproc(mod, hub, ["send", "W1", "msg"], env)
    reqs6b = hub.requests_since(start)
    expected_total_requests += 2
    assert_true(p6b.returncode != 0, f"[retry loop guard 6b] 應失敗，實際 rc={p6b.returncode}")
    assert_true("不接受未授權參數：watchMode" in p6b.stderr, f"[retry loop guard 6b] stderr={p6b.stderr!r}")
    assert_true(NOTICE_LINE not in p6b.stderr, f"[retry loop guard 6b] 不得印提示：{p6b.stderr!r}")
    assert_true(len(reqs6b) == 2, f"[retry loop guard 6b] 嚴格只准重送 1 次（總數 2），實際 {len(reqs6b)}")
    print("  [PASS] 6. 重送仍失敗立即回報且嚴格最多重送一次")

    # 7) App 新版直接接受 -> 總請求 == 1 且 stderr 為空
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": True, "name": req.get("name"), "pid": 22222, "placed": True}
    p7a = run_cli_inproc(mod, hub, ["wake", "W1"], env)
    reqs7a = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p7a.returncode == 0, f"[new App wake] rc={p7a.returncode}, err={p7a.stderr!r}")
    assert_true(p7a.stderr == "", f"[new App wake] 不得印任何 stderr：{p7a.stderr!r}")
    assert_true(len(reqs7a) == 1 and reqs7a[0].get("watchMode") == "default", f"[new App wake] reqs={reqs7a!r}")

    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {
        "ok": True, "id": "11111111", "name": "W1", "engine": "claude",
        "sent": True, "messageID": req.get("dispatchID"),
    }
    p7b = run_cli_inproc(mod, hub, ["send", "W1", "hi-new"], env)
    reqs7b = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p7b.returncode == 0, f"[new App send] rc={p7b.returncode}, err={p7b.stderr!r}")
    assert_true(p7b.stderr == "", f"[new App send] 不得印任何 stderr：{p7b.stderr!r}")
    assert_true(len(reqs7b) == 1 and reqs7b[0].get("watchMode") == "default", f"[new App send] reqs={reqs7b!r}")
    print("  [PASS] 7. 新版 App 接受時零重送且無任何 stderr 提示")

    # 8a) 一般錯誤不重送
    start = hub.snapshot_count()
    hub.responder = lambda req, idx, timeout: {"ok": False, "error": "目標不存在"}
    p8a = run_cli_inproc(mod, hub, ["send", "W1", "hi"], env)
    reqs8a = hub.requests_since(start)
    expected_total_requests += 1
    assert_true(p8a.returncode != 0 and "目標不存在" in p8a.stderr, f"[err 8a] err={p8a.stderr!r}")
    assert_true(NOTICE_LINE not in p8a.stderr and len(reqs8a) == 1, f"[err 8a] reqs={reqs8a!r}")

    # 8b) socket 逾時不重送（保留 sent_hint / dispatchID 提醒）
    start = hub.snapshot_count()
    def resp_timeout(req, idx, timeout):
        raise socket.timeout("timed out")
    hub.responder = resp_timeout
    env_timeout = make_isolated_env(tmp, browser_dir, conv_id, extra_env={"CODENV_SEND_CLIENT_TIMEOUT": "0.2"})
    p8b = run_cli_inproc(mod, hub, ["send", "W1", "slow-msg"], env_timeout)
    reqs8b = hub.requests_since(start)
    timeouts8b = hub.timeouts_since(start)
    expected_total_requests += 1
    assert_true(p8b.returncode != 0, f"[timeout 8b] 應失敗，實際 rc={p8b.returncode}")
    assert_true("codenv socket 通訊失敗" in p8b.stderr and "dispatchID=" in p8b.stderr, f"[timeout 8b] stderr={p8b.stderr!r}")
    assert_true(NOTICE_LINE not in p8b.stderr and len(reqs8b) == 1, f"[timeout 8b] 不得重送：{reqs8b!r}")
    assert_true(timeouts8b == [0.2], f"[timeout 8b] 預期 timeout=0.2，實際 {timeouts8b!r}")

    # 8c) 連不上（ECONNREFUSED）不重送
    start_conn = hub.connect_attempts
    hub.connect_error = OSError(errno.ECONNREFUSED, "Connection refused")
    try:
        p8c = run_cli_inproc(mod, hub, ["wake", "W1"], env)
    finally:
        hub.connect_error = None
    assert_true(p8c.returncode != 0 and "codenv socket 通訊失敗" in p8c.stderr, f"[conn refused 8c] err={p8c.stderr!r}")
    assert_true(NOTICE_LINE not in p8c.stderr, f"[conn refused 8c] 不得印提示：{p8c.stderr!r}")
    assert_true(hub.connect_attempts - start_conn == 1, f"[conn refused 8c] 連不上應只嘗試 1 次，實際 {hub.connect_attempts - start_conn}")
    print("  [PASS] 8. 一般錯誤、socket 逾時與連不上皆不重送")

    # 9) 靜態安全核對 BrowserServer.swift 驗證順序
    audit_browser_server_order(root)
    print("  [PASS] 9. BrowserServer.swift 先驗白名單再派送靜態把關")

    # 10) 全程請求總次數與 socket 關閉嚴格驗證
    actual_total = hub.snapshot_count()
    assert_true(
        actual_total == expected_total_requests,
        f"全程總請求次數應嚴格為 {expected_total_requests}，實際 {actual_total}",
    )
    assert_true(hub.open_sockets == 0, f"所有 socket 必須關閉，殘留 {hub.open_sockets}")
    print(f"  [PASS] 10. 全程總請求次數嚴格等於預期（{actual_total} == {expected_total_requests}）且無未關閉 socket")


def main():
    if len(sys.argv) < 3:
        print("用法：watchmode-fallback-probe.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
        sys.exit(2)
    case_id = sys.argv[1]
    root = Path(sys.argv[2]).resolve()
    assert_true(case_id == "C625", f"未知案例：{case_id}")
    cli = str(root / "scripts" / "codenv-todo")
    assert_true(os.path.isfile(cli), f"找不到 codenv-todo：{cli}")

    tmp = Path(tempfile.mkdtemp(prefix="c625-wf-", dir="/tmp"))
    try:
        run_cases(root, cli, tmp)
        print("斷言通過 C625（舊 App 擋 watchMode 單次退回重送＋冪等保留＋安全不重送邊界）")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
