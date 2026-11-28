#!/usr/bin/env python3
"""Safely inspect or clean codenv test UserDefaults suites (com.local.aiworkbench.test.<32-hex>)."""

from __future__ import annotations

import argparse
import io
import math
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
from contextlib import redirect_stdout
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable, Sequence

PROD_DOMAIN = "com.local.aiworkbench"
PROD_PLIST = "com.local.aiworkbench.plist"

# 嚴格比對完整檔名與 domain（\Z 排除末尾換行符，禁止前綴或萬用字元）。
_UUID = r"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"
_SUITE = r"(?:test\.[0-9a-f]{32}|test\.f12adj\." + _UUID + r"|unit\.f12panel\." + _UUID + r")"
PLIST_RE = re.compile(r"com\.local\.aiworkbench\." + _SUITE + r"\.plist\Z")
DOMAIN_RE = re.compile(r"com\.local\.aiworkbench\." + _SUITE + r"\Z")
STATE_DIR_ARG_RE = re.compile(r"(?:^|\s)--state-dir(?:\s|=|$)")

SAMPLE_EDGE_COUNT = 5


@dataclass(frozen=True)
class Candidate:
    name: str
    domain: str
    path: Path
    mtime: float


@dataclass(frozen=True)
class ScanResult:
    root: Path
    candidates: list[Candidate]
    skipped_symlinks: int
    skipped_non_regular: int
    skipped_boundary: int
    skipped_before_since: int


@dataclass(frozen=True)
class ProcessRow:
    pid: int
    ucomm: str
    command: str


@dataclass(frozen=True)
class CleanReport:
    scan: ScanResult
    applied: bool
    deleted: int
    defaults_deleted: int
    unlinked: int
    skipped_during_apply: int
    errors: list[str]


def real_preferences_dir() -> Path:
    return (Path.home() / "Library" / "Preferences").resolve(strict=False)


def extract_test_domain(filename: str) -> str | None:
    """僅接受嚴格符合 com.local.aiworkbench.test.<32位小寫hex>.plist 的檔名，並顯式排除正式 domain。"""
    if filename == PROD_PLIST or not PLIST_RE.fullmatch(filename):
        return None
    domain = filename[: -len(".plist")]
    if domain == PROD_DOMAIN or not DOMAIN_RE.fullmatch(domain):
        return None
    return domain


def verify_safe_target(target: Path, expected_root: Path, expected_name: str) -> os.stat_result | None:
    """以 lstat 排除 symlink 與非常規檔，並確認 resolve 後父目錄精確為 expected_root。"""
    info = target.lstat()
    if stat.S_ISLNK(info.st_mode):
        return None
    if not stat.S_ISREG(info.st_mode):
        return None
    real_parent = target.parent.resolve(strict=True)
    real_target = target.resolve(strict=True)
    if real_parent != expected_root or real_target.parent != expected_root or real_target.name != expected_name:
        return None
    return info


def scan_candidates(prefs_dir: Path, since: float | None = None) -> ScanResult:
    if not prefs_dir.exists():
        return ScanResult(
            root=prefs_dir.resolve(strict=False),
            candidates=[],
            skipped_symlinks=0,
            skipped_non_regular=0,
            skipped_boundary=0,
            skipped_before_since=0,
        )
    if not prefs_dir.is_dir():
        raise RuntimeError(f"Preferences 路徑不是資料夾：{prefs_dir}")

    root = prefs_dir.resolve(strict=True)
    candidates: list[Candidate] = []
    skipped_symlinks = 0
    skipped_non_regular = 0
    skipped_boundary = 0
    skipped_before_since = 0

    for entry in sorted(root.iterdir(), key=lambda p: p.name):
        name = entry.name
        domain = extract_test_domain(name)
        if domain is None:
            continue
        target = root / name
        try:
            info = target.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(info.st_mode):
            skipped_symlinks += 1
            continue
        if not stat.S_ISREG(info.st_mode):
            skipped_non_regular += 1
            continue
        try:
            real_parent = target.parent.resolve(strict=True)
            real_target = target.resolve(strict=True)
        except FileNotFoundError:
            continue
        if real_parent != root or real_target.parent != root or real_target.name != name:
            skipped_boundary += 1
            continue
        if since is not None and info.st_mtime < since:
            skipped_before_since += 1
            continue
        candidates.append(Candidate(name=name, domain=domain, path=target, mtime=info.st_mtime))

    # 雙重防呆：斷言正式 domain / plist 絕不出現在候選清單中。
    for cand in candidates:
        if cand.domain == PROD_DOMAIN or cand.name == PROD_PLIST:
            raise RuntimeError(f"安全斷言失敗：正式偏好出現在候選清單中（{cand.name}）")

    return ScanResult(
        root=root,
        candidates=candidates,
        skipped_symlinks=skipped_symlinks,
        skipped_non_regular=skipped_non_regular,
        skipped_boundary=skipped_boundary,
        skipped_before_since=skipped_before_since,
    )


def _parse_pid_field(text: str) -> dict[int, str]:
    rows: dict[int, str] = {}
    for line in text.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            rows[int(parts[0])] = parts[1]
    return rows


def list_processes_ps(timeout: float = 15.0) -> list[ProcessRow]:
    """用 /bin/ps 取得 (pid, ucomm, command)；失敗時拋出 RuntimeError（讓 --apply fail-closed）。"""
    try:
        ucomm_res = subprocess.run(
            ["/bin/ps", "-axo", "pid=,ucomm="],
            capture_output=True,
            check=False,
            timeout=timeout,
        )
        cmd_res = subprocess.run(
            ["/bin/ps", "-axo", "pid=,command="],
            capture_output=True,
            check=False,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"無法執行 /bin/ps 檢查執行中測試實例：{exc}") from exc

    if ucomm_res.returncode != 0 or cmd_res.returncode != 0:
        err = (ucomm_res.stderr or cmd_res.stderr).decode("utf-8", "replace").strip()
        raise RuntimeError(
            f"/bin/ps 結束碼非零（ucomm={ucomm_res.returncode}, command={cmd_res.returncode}）：{err}"
        )

    ucomm_map = _parse_pid_field(ucomm_res.stdout.decode("utf-8", "replace"))
    cmd_map = _parse_pid_field(cmd_res.stdout.decode("utf-8", "replace"))
    rows: list[ProcessRow] = []
    for pid, command in cmd_map.items():
        rows.append(ProcessRow(pid=pid, ucomm=ucomm_map.get(pid, ""), command=command))
    return rows


def find_running_test_instances(
    rows: Iterable[ProcessRow],
    *,
    exclude_pid: int | None = None,
) -> list[ProcessRow]:
    """找出程序名為 Workbench 且命令列帶 --state-dir 的執行中測試實例。"""
    matches: list[ProcessRow] = []
    for row in rows:
        if exclude_pid is not None and row.pid == exclude_pid:
            continue
        if row.ucomm != "Workbench":
            continue
        if STATE_DIR_ARG_RE.search(row.command):
            matches.append(row)
    return matches


def default_delete_domain(domain: str) -> tuple[bool, str | None]:
    """執行 /usr/bin/defaults delete <domain>。忽略 Domain not found；嚴重錯誤才回傳錯誤訊息。"""
    if domain == PROD_DOMAIN or not DOMAIN_RE.fullmatch(domain):
        raise RuntimeError(f"拒絕刪除不合法或正式 domain：{domain}")
    try:
        res = subprocess.run(
            ["/usr/bin/defaults", "delete", domain],
            capture_output=True,
            check=False,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return False, f"defaults delete {domain} 執行失敗：{exc}"
    if res.returncode == 0:
        return True, None
    stderr_text = res.stderr.decode("utf-8", "replace").strip()
    lower = stderr_text.lower()
    # macOS `defaults delete` 在該 domain 不在 cfprefsd 清單時回傳 1（Domain (...) not found），屬正常現象。
    if "not found" in lower or "does not exist" in lower:
        return False, None
    return False, f"defaults delete {domain} 結束碼 {res.returncode}：{stderr_text or '(無錯誤訊息)'}"


def clean_test_defaults(
    prefs_dir: Path,
    *,
    apply: bool = False,
    since: float | None = None,
    process_lister: Callable[[], list[ProcessRow]] = list_processes_ps,
    defaults_deleter: Callable[[str], tuple[bool, str | None]] | None = None,
    expected_root_override: Path | None = None,
) -> CleanReport:
    scan = scan_candidates(prefs_dir, since=since)
    if not apply:
        return CleanReport(
            scan=scan,
            applied=False,
            deleted=0,
            defaults_deleted=0,
            unlinked=0,
            skipped_during_apply=0,
            errors=[],
        )

    running = find_running_test_instances(process_lister(), exclude_pid=os.getpid())
    if running:
        summary = "、".join(f"pid={r.pid}" for r in running[:5])
        raise RuntimeError(
            f"偵測到 {len(running)} 個執行中的測試實例（Workbench 帶 --state-dir：{summary}），拒絕執行 --apply"
        )

    expected_root = (
        expected_root_override.resolve(strict=False)
        if expected_root_override is not None
        else real_preferences_dir()
    )
    if scan.root != expected_root:
        raise RuntimeError(
            f"目標目錄解析後不是預期的 Preferences 目錄：實際 {scan.root}，預期 {expected_root}"
        )

    deleter = defaults_deleter if defaults_deleter is not None else default_delete_domain

    deleted = 0
    defaults_deleted = 0
    unlinked = 0
    skipped_during_apply = 0
    errors: list[str] = []

    for cand in scan.candidates:
        # 刪除前再做一次嚴格名稱與顯式正式 domain 檢查。
        domain = extract_test_domain(cand.name)
        if domain is None or domain != cand.domain or domain == PROD_DOMAIN:
            skipped_during_apply += 1
            continue

        # 防止 TOCTOU：刪除前再做一次 lstat + resolve 父目錄驗證。
        try:
            info = verify_safe_target(cand.path, expected_root, cand.name)
        except FileNotFoundError:
            skipped_during_apply += 1
            continue
        except OSError as exc:
            errors.append(f"{cand.name}: lstat 失敗：{exc}")
            continue

        if info is None:
            skipped_during_apply += 1
            continue
        if since is not None and info.st_mtime < since:
            skipped_during_apply += 1
            continue

        # 先 defaults delete 清掉 cfprefsd 快取
        had_defaults_del, del_err = deleter(domain)
        if had_defaults_del:
            defaults_deleted += 1
        if del_err is not None:
            errors.append(del_err)

        # 再檢查並 unlink 對應 plist（若尚未被 defaults delete 刪掉）
        try:
            info_after = verify_safe_target(cand.path, expected_root, cand.name)
        except FileNotFoundError:
            # 已被 defaults delete 移除
            deleted += 1
            continue
        except OSError as exc:
            errors.append(f"{cand.name}: unlink 前檢查失敗：{exc}")
            continue

        if info_after is None:
            skipped_during_apply += 1
            continue

        try:
            cand.path.unlink()
            unlinked += 1
            deleted += 1
        except FileNotFoundError:
            deleted += 1
        except OSError as exc:
            errors.append(f"{cand.name}: unlink 失敗：{exc}")

    return CleanReport(
        scan=scan,
        applied=True,
        deleted=deleted,
        defaults_deleted=defaults_deleted,
        unlinked=unlinked,
        skipped_during_apply=skipped_during_apply,
        errors=errors,
    )


def print_report(report: CleanReport, since: float | None = None) -> None:
    scan = report.scan
    names = [c.name for c in scan.candidates]
    domains = {c.domain for c in scan.candidates}
    prod_absent = (PROD_DOMAIN not in domains) and (PROD_PLIST not in names)
    if not prod_absent:
        raise RuntimeError("安全斷言失敗：輸出階段偵測到正式 domain")

    mode_label = "apply" if report.applied else "dry-run"
    print(f"模式：{mode_label}")
    print(f"掃描目錄：{scan.root}")
    if since is not None:
        print(f"時間門檻（--since）：mtime >= {since}")
    print(f"符合條件的測試 suite plist 數量：{len(names)}")

    if (
        scan.skipped_symlinks
        or scan.skipped_non_regular
        or scan.skipped_boundary
        or scan.skipped_before_since
    ):
        print(
            "略過統計："
            f"symlink={scan.skipped_symlinks}、"
            f"非常規檔={scan.skipped_non_regular}、"
            f"路徑邊界不符={scan.skipped_boundary}、"
            f"早於 since={scan.skipped_before_since}"
        )

    total = len(names)
    if total == 0:
        print("符合清單：（無）")
    elif total <= SAMPLE_EDGE_COUNT * 2:
        print(f"前 {min(SAMPLE_EDGE_COUNT, total)} 個：")
        for n in names[:SAMPLE_EDGE_COUNT]:
            print(f"  {n}")
        if total > SAMPLE_EDGE_COUNT:
            print(f"後 {total - SAMPLE_EDGE_COUNT} 個：")
            for n in names[SAMPLE_EDGE_COUNT:]:
                print(f"  {n}")
    else:
        print(f"前 {SAMPLE_EDGE_COUNT} 個：")
        for n in names[:SAMPLE_EDGE_COUNT]:
            print(f"  {n}")
        print(f"  …（中間省略 {total - SAMPLE_EDGE_COUNT * 2} 個）…")
        print(f"後 {SAMPLE_EDGE_COUNT} 個：")
        for n in names[-SAMPLE_EDGE_COUNT:]:
            print(f"  {n}")

    print(f"正式 domain 確認：{PROD_DOMAIN} 不在清理清單中")

    if report.applied:
        print(
            f"清理結果：已清理 {report.deleted} 個"
            f"（defaults delete 成功 {report.defaults_deleted}、unlink {report.unlinked}、"
            f"跳過 {report.skipped_during_apply}、錯誤 {len(report.errors)}）"
        )
        for err in report.errors[:10]:
            print(f"錯誤：{err}", file=sys.stderr)
    else:
        print("目前為 dry-run 模式，未刪除任何檔案；加上 --apply 才會實際刪除。")


def _require(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def run_selftest() -> int:
    """在暫存資料夾建假的 Preferences 目錄驗證比對、排除、--since、symlink 與程序守門，絕不碰真實資料夾。"""
    real_prefs = real_preferences_dir()
    with tempfile.TemporaryDirectory(prefix="codenv-clean-test-defaults-selftest-") as tmp:
        tmp_path = Path(tmp).resolve(strict=True)
        fake_prefs = tmp_path / "Preferences"
        fake_prefs.mkdir()
        _require(fake_prefs != real_prefs, "假 Preferences 路徑不得等於真實路徑")

        # 1. 建立 12 個符合嚴格規則的測試 suite plist（4 個舊、8 個新）
        now = time.time()
        since_ts = now - 50.0
        old_ts = since_ts - 100.0
        exact_ts = since_ts
        new_ts = since_ts + 10.0

        valid_names = [f"com.local.aiworkbench.test.{i:032x}.plist" for i in range(12)]
        for idx, name in enumerate(valid_names):
            p = fake_prefs / name
            p.write_text(f"test-{idx}\n", encoding="utf-8")
            if idx < 4:
                os.utime(p, (old_ts, old_ts))
            elif idx == 4:
                os.utime(p, (exact_ts, exact_ts))
            else:
                os.utime(p, (new_ts, new_ts))

        # 2. 建立各種必須被排除的受保護檔
        protected_names = [
            PROD_PLIST,
            "com.local.aiworkbench.test.plist",
            "com.local.aiworkbench.test." + "a" * 31 + ".plist",
            "com.local.aiworkbench.test." + "a" * 33 + ".plist",
            "com.local.aiworkbench.test." + "A" * 32 + ".plist",
            "com.local.aiworkbench.test." + "a" * 31 + "g.plist",
            "com.local.aiworkbench.test." + "b" * 32 + ".plist.bak",
            "prefix.com.local.aiworkbench.test." + "c" * 32 + ".plist",
            "com.local.aiworkbench.other." + "d" * 32 + ".plist",
            "codenv.lid-interrupt-probe.abc123.plist",
            "unrelated.plist",
        ]
        protected_bytes: dict[str, bytes] = {}
        for name in protected_names:
            p = fake_prefs / name
            p.write_text(f"protected:{name}\n", encoding="utf-8")
            os.utime(p, (new_ts, new_ts))
            protected_bytes[name] = p.read_bytes()

        # 驗證含換行結尾的檔名不會被 $ 寬鬆匹配
        _require(
            extract_test_domain("com.local.aiworkbench.test." + "e" * 32 + ".plist\n") is None,
            "含換行結尾的檔名不得通過比對",
        )
        _require(extract_test_domain(PROD_PLIST) is None, "正式 plist 不得通過比對")

        # 3. 建立惡意 symlink 與同名子目錄
        outside_file = tmp_path / "outside-secret.plist"
        outside_file.write_text("outside\n", encoding="utf-8")
        sym_outside = fake_prefs / ("com.local.aiworkbench.test." + "f" * 31 + "1.plist")
        sym_outside.symlink_to(outside_file)
        sym_prod = fake_prefs / ("com.local.aiworkbench.test." + "f" * 31 + "2.plist")
        sym_prod.symlink_to(fake_prefs / PROD_PLIST)
        dir_decoy = fake_prefs / ("com.local.aiworkbench.test." + "f" * 31 + "3.plist")
        dir_decoy.mkdir()

        # 4. 驗證 dry-run：不刪檔、數量為 12、只印前後各 5 個、確認正式 domain 不在清單
        dry_report = clean_test_defaults(fake_prefs, apply=False)
        _require(len(dry_report.scan.candidates) == 12, f"dry-run 數量應為 12，實際 {len(dry_report.scan.candidates)}")
        _require(dry_report.scan.skipped_symlinks == 2, f"應跳過 2 個 symlink，實際 {dry_report.scan.skipped_symlinks}")
        _require(dry_report.scan.skipped_non_regular == 1, f"應跳過 1 個目錄，實際 {dry_report.scan.skipped_non_regular}")

        buf = io.StringIO()
        with redirect_stdout(buf):
            print_report(dry_report)
        dry_out = buf.getvalue()
        _require("符合條件的測試 suite plist 數量：12" in dry_out, dry_out)
        _require(valid_names[0] in dry_out and valid_names[4] in dry_out, "dry-run 應列出前 5 個")
        _require(valid_names[7] in dry_out and valid_names[11] in dry_out, "dry-run 應列出後 5 個")
        _require(valid_names[5] not in dry_out and valid_names[6] not in dry_out, "dry-run 不應列出中間項目")
        _require(f"正式 domain 確認：{PROD_DOMAIN} 不在清理清單中" in dry_out, dry_out)
        _require(all((fake_prefs / n).is_file() for n in valid_names), "dry-run 不得刪除任何檔案")

        # 5. 驗證有執行中測試實例時 --apply 拒絕執行（且不動檔案）
        def mock_ps_with_test_instance() -> list[ProcessRow]:
            return [
                ProcessRow(100, "Workbench", "/Users/u/Applications/codenv.app/Contents/MacOS/Workbench"),
                ProcessRow(200, "Workbench", "/tmp/AI 工作台.app/Contents/MacOS/Workbench --state-dir /tmp/s1 --background"),
            ]

        blocked = False
        try:
            clean_test_defaults(
                fake_prefs,
                apply=True,
                since=since_ts,
                process_lister=mock_ps_with_test_instance,
                defaults_deleter=lambda _d: (False, None),
                expected_root_override=fake_prefs,
            )
        except RuntimeError as exc:
            blocked = "拒絕執行 --apply" in str(exc) and "pid=200" in str(exc)
        _require(blocked, "有執行中的 Workbench --state-dir 時 --apply 必須拒絕執行")
        _require(all((fake_prefs / n).is_file() for n in valid_names), "被拒絕時不得刪除任何檔案")

        # 6. 驗證行程查詢失敗時 fail-closed 拒絕執行
        def mock_ps_fail() -> list[ProcessRow]:
            raise RuntimeError("ps blocked")

        ps_blocked = False
        try:
            clean_test_defaults(
                fake_prefs,
                apply=True,
                since=since_ts,
                process_lister=mock_ps_fail,
                defaults_deleter=lambda _d: (False, None),
                expected_root_override=fake_prefs,
            )
        except RuntimeError:
            ps_blocked = True
        _require(ps_blocked, "ps 查詢失敗時 --apply 必須 fail-closed 拒絕執行")

        # 7. 驗證只有正式 Workbench（無 --state-dir）或其他程序帶字樣時，允許 --apply
        #    並驗證 --since 只清 mtime >= since_ts（含等於），先 defaults delete 再 unlink
        def mock_ps_safe() -> list[ProcessRow]:
            return [
                ProcessRow(100, "Workbench", "/Users/u/Applications/codenv.app/Contents/MacOS/Workbench"),
                ProcessRow(101, "python3", "python3 check.py Workbench --state-dir /tmp/x"),
                ProcessRow(102, "grep", "grep Workbench --state-dir"),
            ]

        called_defaults: list[str] = []

        def mock_defaults_delete(domain: str) -> tuple[bool, str | None]:
            called_defaults.append(domain)
            # 模擬一半由 defaults delete 直接刪檔、一半僅回 not found 留給 unlink 補刪
            if domain.endswith("4") or domain.endswith("5"):
                p = fake_prefs / f"{domain}.plist"
                if p.exists():
                    p.unlink()
                return True, None
            return False, None

        apply_report = clean_test_defaults(
            fake_prefs,
            apply=True,
            since=since_ts,
            process_lister=mock_ps_safe,
            defaults_deleter=mock_defaults_delete,
            expected_root_override=fake_prefs,
        )
        expected_deleted_names = valid_names[4:]  # idx 4 (== since) 及 idx 5..11 (> since)，共 8 個
        expected_kept_names = valid_names[:4]     # idx 0..3 (< since)，共 4 個
        expected_domains = [n[: -len(".plist")] for n in expected_deleted_names]

        _require(apply_report.deleted == 8, f"應刪除 8 個，實際 {apply_report.deleted}")
        _require(apply_report.defaults_deleted == 2, f"mock defaults delete 成功數應為 2，實際 {apply_report.defaults_deleted}")
        _require(apply_report.unlinked == 6, f"應由 unlink 補刪 6 個，實際 {apply_report.unlinked}")
        _require(apply_report.errors == [], f"不應有錯誤：{apply_report.errors}")
        _require(called_defaults == expected_domains, f"defaults delete 呼叫順序不符：{called_defaults}")
        _require(all(not (fake_prefs / n).exists() for n in expected_deleted_names), "mtime >= since 的測試 plist 都應被刪")
        _require(all((fake_prefs / n).is_file() for n in expected_kept_names), "mtime < since 的測試 plist 必須保留")

        # 確認受保護檔、symlink、外部目標、子目錄全都完好無缺
        for name, content in protected_bytes.items():
            p = fake_prefs / name
            _require(p.is_file() and p.read_bytes() == content, f"受保護檔被動到：{name}")
        _require(sym_outside.is_symlink() and outside_file.is_file(), "外部 symlink 與目標不得被刪")
        _require(sym_prod.is_symlink() and (fake_prefs / PROD_PLIST).is_file(), "指向正式 plist 的 symlink 不得被刪")
        _require(dir_decoy.is_dir(), "同名目錄不得被刪")

        # 8. 驗證路徑邊界不符時（expected_root != prefs_dir）拒絕 --apply
        mismatch_blocked = False
        try:
            clean_test_defaults(
                fake_prefs,
                apply=True,
                process_lister=mock_ps_safe,
                defaults_deleter=mock_defaults_delete,
                expected_root_override=tmp_path / "other-dir",
            )
        except RuntimeError as exc:
            mismatch_blocked = "不是預期的 Preferences 目錄" in str(exc)
        _require(mismatch_blocked, "目標目錄與預期 Preferences 不符時必須拒絕 --apply")

    print(
        "通過：clean-test-defaults.py 自我測試"
        "（嚴格 fullmatch、正式 domain 排除、symlink／目錄保護、dry-run 前後 5 筆摘要、"
        "--since 篩選、defaults delete + unlink、Workbench --state-dir 執行中守門與 fail-closed）"
    )
    return 0


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="檢查或安全清理 codenv 測試實例建立的 UserDefaults suite plist（預設 dry-run）。"
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help="實際刪除符合條件的測試 suite（預設為 dry-run，僅印出統計）",
    )
    parser.add_argument(
        "--since",
        type=float,
        default=None,
        help="僅處理 plist mtime 大於等於此 epoch 秒數的檔案",
    )
    parser.add_argument(
        "--selftest",
        action="store_true",
        help="在暫存資料夾建假的 Preferences 目錄執行自我測試，不碰真實資料夾",
    )
    args = parser.parse_args(argv)
    if args.selftest and (args.apply or args.since is not None):
        parser.error("--selftest 不可與 --apply 或 --since 同時使用")
    if args.since is not None and (not math.isfinite(args.since) or args.since < 0):
        parser.error("--since 必須是非負的有限 epoch 秒數")
    return args


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.selftest:
        return run_selftest()

    prefs = real_preferences_dir()
    try:
        report = clean_test_defaults(prefs, apply=args.apply, since=args.since)
    except (RuntimeError, OSError) as exc:
        print(f"錯誤：{exc}", file=sys.stderr)
        return 3

    print_report(report, since=args.since)
    return 1 if report.errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
