#!/usr/bin/env python3
"""考卷／出版斷點續跑原子目錄鎖（供 release.sh 與 scripts/release-resume.sh 共用）。

設計：
- 取得鎖時先在同一父目錄建立暫存目錄並寫入 pid（fsync），再用原子 rename（macOS renamex_np + RENAME_EXCL）換成鎖目錄。
- 釋放鎖時先驗證 pid 歸屬，再原子 rename 移開後才刪除，確保鎖目錄永不處於「存在但沒有 pid」的中間狀態。
- 僅在確認持鎖 pid 已終止（ESRCH）且複查 inode／pid 一致時才回收死鎖；無 pid 或格式異常一律保守拒移（fail-closed）。
"""
from __future__ import annotations

import argparse
import ctypes
import errno
import os
import re
import secrets
import shutil
import stat
import sys


PID_RE = re.compile(r"^[1-9][0-9]*$")
RENAME_EXCL = 0x00000004


def is_pid_alive(pid_num: int) -> bool:
    try:
        os.kill(pid_num, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def read_lock_pid(lock_dir: str) -> tuple[str, str]:
    pid_path = os.path.join(lock_dir, "pid")
    try:
        info = os.lstat(pid_path)
    except FileNotFoundError:
        return ("missing", "")
    except OSError:
        return ("invalid", "")
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        return ("invalid", "")
    try:
        with open(pid_path, "r", encoding="utf-8") as fh:
            raw = fh.read().strip()
    except OSError:
        return ("invalid", "")
    if not PID_RE.match(raw):
        return ("invalid", raw)
    return ("ok", raw)


def atomic_rename_dir_excl(src: str, dst: str) -> tuple[str, str]:
    if sys.platform == "darwin":
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        libc.renamex_np.restype = ctypes.c_int
        rc = libc.renamex_np(os.fsencode(src), os.fsencode(dst), RENAME_EXCL)
        if rc == 0:
            return ("ok", "")
        err = ctypes.get_errno()
        if err in (errno.EEXIST, errno.ENOTEMPTY):
            return ("exists", "")
        return ("error", f"errno={err} ({os.strerror(err)})")
    try:
        os.rename(src, dst)
        return ("ok", "")
    except OSError as exc:
        if exc.errno in (errno.EEXIST, errno.ENOTEMPTY):
            return ("exists", "")
        return ("error", str(exc))


def acquire_lock(lock_dir: str, owner_pid: str, version: str, action: str) -> int:
    pid_str = owner_pid.strip()
    if not PID_RE.match(pid_str):
        print(f"錯誤：無效的鎖持有者 PID（{pid_str}）。", file=sys.stderr)
        return 1
    abs_lock = os.path.abspath(lock_dir)
    parent_dir = os.path.dirname(abs_lock)
    lock_name = os.path.basename(abs_lock)
    ver_label = version or (lock_name[6:] if lock_name.startswith(".lock-") else lock_name)
    os.makedirs(parent_dir, mode=0o700, exist_ok=True)

    staging_dir = os.path.join(
        parent_dir,
        f"{lock_name}.staging.{pid_str}.{os.getpid()}.{secrets.token_hex(4)}",
    )
    os.mkdir(staging_dir, 0o700)
    staging_pid = os.path.join(staging_dir, "pid")
    fd = os.open(staging_pid, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.write(fd, f"{pid_str}\n".encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)

    acquired = False
    try:
        for attempt in range(1, 7):
            status, detail = atomic_rename_dir_excl(staging_dir, abs_lock)
            if status == "ok":
                acquired = True
                return 0
            if status != "exists":
                print(f"錯誤：無法取得版本 {ver_label} 的續跑目錄鎖（{detail}）。", file=sys.stderr)
                return 1

            try:
                lock_info = os.lstat(abs_lock)
            except FileNotFoundError:
                continue  # 持鎖者剛釋放，重試
            except OSError as exc:
                print(f"錯誤：無法檢查版本 {ver_label} 的續跑目錄鎖（{exc}）。", file=sys.stderr)
                return 1

            if stat.S_ISLNK(lock_info.st_mode) or not stat.S_ISDIR(lock_info.st_mode):
                print(f"錯誤：版本 {ver_label} 的續跑鎖路徑不是目錄，拒絕覆蓋（{abs_lock}）。", file=sys.stderr)
                return 1

            pid_state, holder_pid = read_lock_pid(abs_lock)
            if pid_state == "missing":
                if not os.path.lexists(abs_lock):
                    continue
                print(f"錯誤：版本 {ver_label} 的續跑鎖目錄缺少有效 PID，拒絕移走（{abs_lock}）。", file=sys.stderr)
                return 1
            if pid_state != "ok":
                print(f"錯誤：版本 {ver_label} 的續跑鎖 PID 無法驗證，拒絕移走（{abs_lock}）。", file=sys.stderr)
                return 1

            if is_pid_alive(int(holder_pid)):
                if action == "clean":
                    print(f"錯誤：版本 {ver_label} 的續跑目錄正在被程序 PID {holder_pid} 使用，拒絕清理。", file=sys.stderr)
                else:
                    print(f"錯誤：版本 {ver_label} 的續跑目錄正在被另一個程序（PID {holder_pid}）使用，無法同時寫入。", file=sys.stderr)
                return 1

            # 確認持鎖者已終止（ESRCH）：再比對一次 inode 與 pid 後原子移開死鎖
            try:
                recheck_info = os.lstat(abs_lock)
                recheck_state, recheck_pid = read_lock_pid(abs_lock)
            except FileNotFoundError:
                continue
            except OSError as exc:
                print(f"錯誤：回收死鎖前複查失敗（{exc}）。", file=sys.stderr)
                return 1
            if recheck_info.st_ino != lock_info.st_ino or recheck_state != "ok" or recheck_pid != holder_pid:
                continue

            stale_dir = os.path.join(
                parent_dir,
                f"{lock_name}.stale.{pid_str}.{attempt}.{secrets.token_hex(4)}",
            )
            try:
                os.rename(abs_lock, stale_dir)
            except FileNotFoundError:
                continue
            except OSError as exc:
                print(f"錯誤：無法移開死鎖目錄（{exc}）。", file=sys.stderr)
                return 1

            stale_state, stale_pid = read_lock_pid(stale_dir)
            if stale_state == "ok" and stale_pid == holder_pid:
                shutil.rmtree(stale_dir, ignore_errors=True)
                continue
            # 極端競態：移開的不是剛剛看到的死鎖，嘗試原位還原並中止
            atomic_rename_dir_excl(stale_dir, abs_lock)
            print(f"錯誤：版本 {ver_label} 的續跑鎖在回收期間已被其他程序接管。", file=sys.stderr)
            return 1

        print(f"錯誤：無法取得版本 {ver_label} 的續跑目錄鎖（{abs_lock}）。", file=sys.stderr)
        return 1
    finally:
        if not acquired:
            shutil.rmtree(staging_dir, ignore_errors=True)


def release_lock(lock_dir: str, owner_pid: str) -> int:
    pid_str = owner_pid.strip()
    abs_lock = os.path.abspath(lock_dir)
    try:
        info = os.lstat(abs_lock)
    except FileNotFoundError:
        return 0
    except OSError:
        return 1
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
        return 1
    pid_state, cur_pid = read_lock_pid(abs_lock)
    if pid_state != "ok" or cur_pid != pid_str:
        return 1
    releasing_dir = os.path.join(
        os.path.dirname(abs_lock),
        f"{os.path.basename(abs_lock)}.releasing.{pid_str}.{secrets.token_hex(4)}",
    )
    try:
        os.rename(abs_lock, releasing_dir)
    except FileNotFoundError:
        return 0
    except OSError:
        return 1
    shutil.rmtree(releasing_dir, ignore_errors=True)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="續跑原子目錄鎖")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_acq = sub.add_parser("acquire")
    p_acq.add_argument("--lock-dir", required=True)
    p_acq.add_argument("--pid", required=True)
    p_acq.add_argument("--version", default="")
    p_acq.add_argument("--action", choices=("write", "clean"), default="write")

    p_rel = sub.add_parser("release")
    p_rel.add_argument("--lock-dir", required=True)
    p_rel.add_argument("--pid", required=True)

    args = parser.parse_args()
    if args.cmd == "acquire":
        return acquire_lock(args.lock_dir, args.pid, args.version, args.action)
    return release_lock(args.lock_dir, args.pid)


if __name__ == "__main__":
    sys.exit(main())
