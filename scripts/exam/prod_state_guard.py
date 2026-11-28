"""測試版沒碰到正式 state.json 與其他正式檔／偏好的守門（共用）。

為什麼不比 mtime／hash：使用者正在用的正式 codenv、agyp、Claude 自己會隨時寫檔，mtime／size／hash 隨時會變，會誤判成「測試碰了正式檔」。
做法：測試開始時產生隨機 UUID 標記，放進暫存 --state-dir 的資料夾名（假專案、聊天室路徑都在底下，會被 App 寫進 state）；
測試結束後只讀一次正式檔，裡面找不到標記才算沒碰到。另外：
  - 確認測試實例用的 state 路徑確實在暫存根目錄底下、不是正式資料夾。
  - 對照組（必跑）：把標記塞進一份假的「正式檔」副本，偵測函式必須抓得到；沒標記的另一份必須判無。對照失效就判失敗，不讓守門變成永遠通過。
  - 隔離 defaults suite 驗證：正式 com.local.aiworkbench 只做唯讀 defaults export，不寫不刪；正面驗證測試實例使用獨立的 <bundleID>.test.<hash> suite 且偏好確實寫進該獨立 suite，並確認正式 domain 找不到本次隨機標記（附對照組）。

唯讀與安全邊界說明：
  - 名稱模式（mode='names'）只用 iterdir() 列第一層名稱、不開任何檔、不建任何東西。
  - 內容模式（mode='content'）只對指定的正式檔（或指定目錄下檔案）做唯讀 read_text（有大小上限 max_bytes=4_000_000，超過上限跳過）。
  - mkdir 只在對照組自我測試且只在暫存資料夾（TEMP_ROOT 底下的 TemporaryDirectory）內執行，絕不對正式路徑建立或修改任何檔案或目錄。
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import plistlib
import stat
import subprocess
import tempfile
import uuid

TEMP_ROOT = pathlib.Path("/private/tmp/codenv-test")
PROD_SUPPORT_DIR = pathlib.Path.home() / "Library" / "Application Support" / "AI 工作台"
PROD_STATE_JSON = PROD_SUPPORT_DIR / "state.json"
PROD_DEFAULTS_DOMAIN = "com.local.aiworkbench"


def new_marker() -> str:
    """隨機標記；放進暫存資料夾名（小寫 hex，檔名安全）。"""
    return uuid.uuid4().hex


def marker_in_file(path: pathlib.Path, marker: str) -> bool:
    """只讀一次；讀不到檔（不存在）算沒有標記。"""
    try:
        return marker in path.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return False


def _state_dir_ok(state_dir: pathlib.Path, marker: str) -> tuple[bool, str]:
    resolved = os.path.realpath(state_dir)
    temp_root = os.path.realpath(TEMP_ROOT)
    prod = os.path.realpath(PROD_SUPPORT_DIR)
    under_temp = resolved == temp_root or resolved.startswith(temp_root + os.sep)
    is_prod = resolved == prod or resolved.startswith(prod + os.sep)
    has_marker = marker in resolved
    return under_temp and not is_prod and has_marker, f"{resolved} under_temp={under_temp} is_prod={is_prod} has_marker={has_marker}"


def check_prod_state_untouched(check, marker: str, state_dirs: list[pathlib.Path], label: str = "") -> None:
    """check 是各探針自己的 rec.check(label, passed, detail)。呼叫一次要產出 3 項檢查。"""
    prefix = f"[隔離]{label} "
    try:
        prod_has = marker_in_file(PROD_STATE_JSON, marker)
        prod_ok = not prod_has
        prod_detail = f"marker={marker}, prod={PROD_STATE_JSON}"
    except OSError as exc:
        prod_ok = False
        prod_detail = f"讀取失敗（fail-closed）：{PROD_STATE_JSON}: {exc}"
    check(prefix + "正式 state.json 裡找不到這次測試的隨機標記（不比 mtime：正式 codenv 自己會存檔）",
          prod_ok, prod_detail)

    bad = []
    for d in state_dirs:
        ok, detail = _state_dir_ok(d, marker)
        if not ok:
            bad.append(detail)
    check(prefix + "測試實例用的 --state-dir 都在暫存根目錄底下、帶標記、不是正式資料夾",
          bool(state_dirs) and not bad, "; ".join(bad) if bad else f"{len(state_dirs)} 個 state-dir 皆合格")

    # 對照組：把標記寫進假的「正式 state.json」副本，偵測必須抓到；沒標記的副本必須判無
    TEMP_ROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=TEMP_ROOT) as td:
        fake_hit = pathlib.Path(td) / "fake-prod-hit.json"
        fake_miss = pathlib.Path(td) / "fake-prod-miss.json"
        fake_hit.write_text(json.dumps({"chats": [{"cwd": f"/private/tmp/codenv-test/x-{marker}/proj"}]}), encoding="utf-8")
        fake_miss.write_text(json.dumps({"chats": [{"cwd": "/Users/someone/proj"}]}), encoding="utf-8")
        caught = marker_in_file(fake_hit, marker)
        clean = not marker_in_file(fake_miss, marker)
    check(prefix + "對照組：標記被塞進假的正式檔時偵測得到、沒塞時判無（守門本身有效）",
          caught and clean, f"caught={caught}, clean={clean}")


# ───────────── 其他正式檔／目錄（agy-swap、container-map、帳本、projects 目錄…）的同類守門 ─────────────

def _scan(path: pathlib.Path, marker: str, mode: str, max_bytes: int = 4_000_000) -> tuple[list[str], list[str]]:
    """回傳 (hits, errors)。遇到無法 stat／列目錄／讀檔等 OSError 一律 fail-closed 記進 errors，絕不吞錯判通過。
    mode='content'：檔案讀內容；目錄遞迴比檔名＋讀內容（超過 max_bytes 的一般檔跳過）。
    mode='names'：只比目錄第一層的名稱（給 ~/.claude/projects 這種很大的目錄，不讀內容）。"""
    hits: list[str] = []
    errors: list[str] = []
    if mode not in ("content", "names"):
        errors.append(f"{path}: 未知掃描模式 {mode!r}")
        return hits, errors

    try:
        st = path.stat()
    except FileNotFoundError:
        return hits, errors
    except OSError as exc:
        errors.append(f"{path}: {exc}")
        return hits, errors

    if stat.S_ISREG(st.st_mode):
        if mode == "names":
            if marker in path.name:
                hits.append(str(path))
            return hits, errors
        if st.st_size <= max_bytes:
            try:
                if marker in path.read_text(encoding="utf-8", errors="replace"):
                    hits.append(str(path))
            except FileNotFoundError:
                return hits, errors
            except OSError as exc:
                errors.append(f"{path}: {exc}")
        return hits, errors

    if not stat.S_ISDIR(st.st_mode):
        errors.append(f"{path}: 非一般檔案或目錄（mode={oct(st.st_mode)}）")
        return hits, errors

    if mode == "names":
        try:
            for child in path.iterdir():
                if marker in child.name:
                    hits.append(str(child))
        except OSError as exc:
            errors.append(f"{path}: {exc}")
        return hits, errors

    def _on_walk_error(exc: OSError) -> None:
        target = getattr(exc, "filename", None) or str(path)
        errors.append(f"{target}: {exc}")

    for root, dirs, files in os.walk(path, onerror=_on_walk_error):
        for name in dirs + files:
            if marker in name:
                hits.append(str(pathlib.Path(root) / name))
        for name in files:
            p = pathlib.Path(root) / name
            try:
                fst = p.stat()
            except FileNotFoundError:
                continue
            except OSError as exc:
                errors.append(f"{p}: {exc}")
                continue
            if not stat.S_ISREG(fst.st_mode):
                continue
            if fst.st_size <= max_bytes:
                try:
                    if marker in p.read_text(encoding="utf-8", errors="replace"):
                        hits.append(str(p))
                except FileNotFoundError:
                    continue
                except OSError as exc:
                    errors.append(f"{p}: {exc}")
    return hits, errors


def check_real_paths_marker_free(check, label: str, items: list[tuple[pathlib.Path, str]], marker: str) -> None:
    """items：[(正式路徑, 'content'|'names')]。不比 mtime／size：正式 codenv、agyp 會一直寫這些檔。
    只驗這次測試的隨機標記（放在暫存資料夾名／假專案路徑裡）沒有出現在裡面；任何讀取錯誤一律 fail-closed；附對照組，對照失效就判失敗。"""
    hits: list[str] = []
    errors: list[str] = []
    for path, mode in items:
        h, e = _scan(path, marker, mode)
        hits.extend(h)
        errors.extend(e)
    check(f"[隔離]{label} 正式檔／目錄裡找不到這次測試的隨機標記（不比 mtime：正式環境會自己寫這些檔）",
          not hits and not errors,
          f"marker={marker}, 檢查 {len(items)} 項, 命中={hits[:3]}, 讀取錯誤={errors[:3]}")

    TEMP_ROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=TEMP_ROOT) as td:
        base = pathlib.Path(td)
        (base / "by-content").mkdir()
        (base / "by-content" / "f.json").write_text(json.dumps({"cwd": f"/x/{marker}/p"}), encoding="utf-8")
        (base / "by-name").mkdir()
        (base / "by-name" / f"proj-{marker}").mkdir()
        (base / "clean").mkdir()
        (base / "clean" / "f.json").write_text("{}", encoding="utf-8")
        unreadable_dir = base / "unreadable-dir"
        unreadable_dir.mkdir()
        unreadable_file = base / "clean" / "unreadable.json"
        unreadable_file.write_text("{}", encoding="utf-8")
        try:
            c_h, c_e = _scan(base / "by-content", marker, "content")
            bn_h, bn_e = _scan(base / "by-name", marker, "names")
            bc_h, bc_e = _scan(base / "by-name", marker, "content")
            cl_c_h, cl_c_e = _scan(base / "clean", marker, "content")
            cl_n_h, cl_n_e = _scan(base / "clean", marker, "names")
            fail_closed_ok = True
            if os.geteuid() != 0:
                os.chmod(unreadable_file, 0o000)
                os.chmod(unreadable_dir, 0o000)
                _, uf_e = _scan(base / "clean", marker, "content")
                _, ud_c_e = _scan(unreadable_dir, marker, "content")
                _, ud_n_e = _scan(unreadable_dir, marker, "names")
                fail_closed_ok = bool(uf_e) and bool(ud_c_e) and bool(ud_n_e)
            ok = (
                bool(c_h) and not c_e
                and bool(bn_h) and not bn_e
                and bool(bc_h) and not bc_e
                and not cl_c_h and not cl_c_e
                and not cl_n_h and not cl_n_e
                and fail_closed_ok
            )
        finally:
            try:
                os.chmod(unreadable_file, 0o600)
            except OSError:
                pass
            try:
                os.chmod(unreadable_dir, 0o700)
            except OSError:
                pass
    check(f"[隔離]{label} 對照組：標記在內容或名稱裡時偵測得到、乾淨目錄判無、讀不了時 fail-closed（守門本身有效）", ok, f"ok={ok}")


# ───────────── 隔離 UserDefaults suite 驗證（正式 domain 只做唯讀 export） ─────────────

def read_app_bundle_id(app_path: pathlib.Path | str) -> str:
    """讀測試 App 的 CFBundleIdentifier；讀不到時退回預設正式 bundle ID。"""
    plist_path = pathlib.Path(app_path) / "Contents" / "Info.plist"
    try:
        with plist_path.open("rb") as f:
            info = plistlib.load(f)
        bid = info.get("CFBundleIdentifier")
        if isinstance(bid, str) and bid.strip():
            return bid.strip()
    except Exception:
        pass
    return PROD_DEFAULTS_DOMAIN


def compute_test_suite_name(app_path: pathlib.Path | str, state_dir: pathlib.Path) -> str:
    """對應 AppDefaults.testSuiteName：<bundleID>.test.<sha256(normalized_state_dir)[:32]>。"""
    resolved = str(state_dir.resolve())
    for top in ("tmp", "var", "etc"):
        if resolved == f"/private/{top}" or resolved.startswith(f"/private/{top}/"):
            resolved = resolved[len("/private"):]
            break
    digest = hashlib.sha256(resolved.encode("utf-8")).hexdigest()[:32]
    return f"{read_app_bundle_id(app_path)}.test.{digest}"


def read_suite_plist(suite: str) -> dict:
    """唯讀匯出單一 UserDefaults suite 並解析成 dict；不存在或無法解析回傳 {}。"""
    r = subprocess.run(
        ["/usr/bin/defaults", "export", suite, "-"],
        capture_output=True,
        timeout=10,
    )
    if r.returncode != 0 or not r.stdout:
        return {}
    try:
        parsed = plistlib.loads(r.stdout)
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def delete_suite_plist(suite: str) -> None:
    """只允許刪除測試用獨立 suite（含 .test. 且非正式 domain），絕不碰正式 domain。"""
    if ".test." not in suite or suite == PROD_DEFAULTS_DOMAIN:
        raise ValueError(f"refuse to delete non-test UserDefaults suite: {suite!r}")
    subprocess.run(
        ["/usr/bin/defaults", "delete", suite],
        capture_output=True,
        timeout=10,
    )


def _marker_in_plist_bytes(raw: bytes, marker: str) -> bool:
    return marker in raw.decode("utf-8", errors="replace")


def check_isolated_defaults_suite(
    check,
    label: str,
    app_path: pathlib.Path | str,
    state_dirs: list[pathlib.Path],
    *,
    written_checks: list[tuple[str, dict, str, object]] | None = None,
    clean_checks: list[tuple[str, dict, str]] | None = None,
    marker: str | None = None,
) -> None:
    """驗證測試實例使用獨立的 <bundleID>.test.<hash> suite 而非正式 domain（不比正式 defaults 前後值）。

    - written_checks：[(suite_name, suite_prefs_dict, key, expected_non_empty_value)]，正面證明測試的偏好寫入落在獨立測試 suite。
    - clean_checks：[(suite_name, suite_prefs_dict, key)]，驗證未寫入步驟對應的獨立 suite 不含該鍵。
    - marker：唯讀 defaults export 正式 domain 一次，確認找不到本次隨機標記，並附暫存對照組。
    """
    prefix = f"[隔離]{label} "
    bundle_id = read_app_bundle_id(app_path)
    suites = [compute_test_suite_name(app_path, d) for d in state_dirs]
    suites_ok = (
        bool(suites)
        and len(suites) == len(set(suites))
        and all(".test." in s and s != PROD_DEFAULTS_DOMAIN and s != bundle_id for s in suites)
    )
    check(
        prefix + "所有測試實例皆使用獨立 .test. UserDefaults suite（非正式 domain 且互不重複）",
        suites_ok,
        f"suites={len(suites)}, unique={len(set(suites))}, prod={PROD_DEFAULTS_DOMAIN}",
    )

    if written_checks:
        bad_writes: list[str] = []
        for suite, prefs, key, expected in written_checks:
            if ".test." not in suite or suite in (PROD_DEFAULTS_DOMAIN, bundle_id):
                bad_writes.append(f"non-test suite={suite}")
                continue
            if not expected or not isinstance(prefs, dict) or prefs.get(key) != expected:
                bad_writes.append(
                    f"suite={suite} key={key} has_key={isinstance(prefs, dict) and key in prefs} matched={isinstance(prefs, dict) and prefs.get(key) == expected}"
                )
        check(
            prefix + "測試重排實際寫入獨立 .test. suite 且內容與 dump 一致（證明未改走正式 domain）",
            not bad_writes,
            "; ".join(bad_writes) if bad_writes else f"已驗證 {len(written_checks)} 筆獨立 suite 寫入",
        )

    if clean_checks:
        bad_clean: list[str] = []
        for suite, prefs, key in clean_checks:
            if ".test." not in suite or (isinstance(prefs, dict) and key in prefs):
                bad_clean.append(f"suite={suite} unexpectedly has {key}")
        check(
            prefix + "未寫入的獨立測試 suite 不含該偏好鍵（跨 suite 隔離）",
            not bad_clean,
            "; ".join(bad_clean) if bad_clean else f"已驗證 {len(clean_checks)} 個乾淨獨立 suite",
        )

    if marker:
        r = subprocess.run(
            ["/usr/bin/defaults", "export", PROD_DEFAULTS_DOMAIN, "-"],
            capture_output=True,
            timeout=10,
        )
        if r.returncode == 0:
            prod_clean = not _marker_in_plist_bytes(r.stdout, marker)
            detail = f"domain={PROD_DEFAULTS_DOMAIN}, bytes={len(r.stdout)}, marker={marker}"
        else:
            err = r.stderr.decode("utf-8", errors="replace").strip()
            missing = ("does not exist" in err) or ("Could not find" in err)
            prod_clean = missing
            detail = f"domain={PROD_DEFAULTS_DOMAIN}, rc={r.returncode}, stderr={err[:120]}"
        check(
            prefix + "正式 com.local.aiworkbench 偏好（唯讀 export）裡找不到這次測試的隨機標記",
            prod_clean,
            detail,
        )

        TEMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=TEMP_ROOT) as td:
            hit_p = pathlib.Path(td) / "fake-prod-hit.plist"
            miss_p = pathlib.Path(td) / "fake-prod-miss.plist"
            hit_p.write_bytes(plistlib.dumps({"probeMarker": f"test-{marker}"}, fmt=plistlib.FMT_XML))
            miss_p.write_bytes(plistlib.dumps({"probeMarker": "clean-value"}, fmt=plistlib.FMT_XML))
            caught = _marker_in_plist_bytes(hit_p.read_bytes(), marker)
            clean = not _marker_in_plist_bytes(miss_p.read_bytes(), marker)
        check(
            prefix + "對照組：標記出現在假的正式 plist 時偵測得到、乾淨 plist 判無（守門本身有效）",
            caught and clean,
            f"caught={caught}, clean={clean}",
        )
