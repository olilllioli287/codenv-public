#!/usr/bin/env python3
"""判斷指定考卷時段內，pmset -g log 是否顯示電腦睡過。"""

from __future__ import annotations

import datetime as dt
import math
import re
import sys
from typing import Iterable


UTC = dt.timezone.utc
TIMESTAMP = re.compile(
    r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4})\s+(.*)$"
)
EVENT = re.compile(r"^(Sleep|Wake|DarkWake)\s+(.*?)\s*$")
CONTINUATION = re.compile(r"^(?:DriverReason|DriverDetails):")
HEADER = re.compile(r"^PM ASL data store:")
SUMMARY_HEADER = re.compile(r"^Time stamp\s+Domain")
SUMMARY_UUID = re.compile(r"^UUID:")
SLEEP_WAKE_SUMMARY = re.compile(r"^Sleep/Wakes since boot(?::| at )")
TOTAL_SLEEP_WAKE_SUMMARY = re.compile(r"^Total Sleep/Wakes since boot(?::| at )")
ASSERTION_FOOTER = re.compile(r"^Assertion status system-wide:")


def warn(message: str) -> int:
    clean = message.replace("\t", " ").replace("\r", " ").replace("\n", " ")
    print(f"WARN\t{clean}")
    return 0


def parse_arguments(argv: list[str]) -> tuple[str, object]:
    if len(argv) == 1 and argv[0] == "--check":
        return "check", None
    if len(argv) == 2 and argv[0] == "--batch":
        return "batch", argv[1]
    if len(argv) != 4 or argv[0] != "--start" or argv[2] != "--end":
        raise ValueError("用法：release-sleep.py --start <epoch秒> --end <epoch秒> | --check | --batch <區間檔>")
    try:
        start = int(argv[1], 10)
        end = int(argv[3], 10)
    except ValueError as error:
        raise ValueError("開始與結束時間必須是 epoch 秒整數") from error
    if end < start:
        raise ValueError("結束時間早於開始時間")
    # 預先確認結束時間可格式化，避免睡眠紀錄無法解析時也輸出 traceback。
    epoch_datetime(end)
    return "single", (start, end)


def epoch_datetime(value: int | float) -> dt.datetime:
    if not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError("epoch 秒必須是有限數字")
    try:
        return dt.datetime(1970, 1, 1, tzinfo=UTC) + dt.timedelta(seconds=value)
    except OverflowError as error:
        raise ValueError("epoch 秒超出可處理範圍") from error


def format_timestamp(value: dt.datetime) -> str:
    return value.strftime("%Y-%m-%d %H:%M:%S %z")


def parse_log(
    lines: Iterable[str],
) -> tuple[list[tuple[dt.datetime, str, dt.datetime]], dt.datetime]:
    events: list[tuple[dt.datetime, int, str, dt.datetime]] = []
    record_count = 0
    earliest_ts: dt.datetime | None = None
    in_summary = False
    summary_uuid_seen = False
    in_assertion_footer = False

    for line_number, raw_line in enumerate(lines, start=1):
        line = raw_line.rstrip("\r\n")
        if not line.strip():
            continue
        stripped = line.strip()
        if in_assertion_footer:
            continue
        if ASSERTION_FOOTER.match(stripped):
            in_assertion_footer = True
            continue
        if HEADER.match(stripped):
            continue
        if SLEEP_WAKE_SUMMARY.match(stripped) or TOTAL_SLEEP_WAKE_SUMMARY.match(stripped):
            continue
        if SUMMARY_HEADER.match(stripped):
            in_summary = True
            summary_uuid_seen = False
            continue
        if in_summary:
            if SUMMARY_UUID.match(stripped):
                summary_uuid_seen = True
                continue
            if summary_uuid_seen:
                if not TIMESTAMP.match(line):
                    raise ValueError(f"第 {line_number} 行摘要格式不符")
                # 每個 sleep cycle 表頭（Time stamp／===／UUID:）後緊接第一筆真實事件紀錄，不可略過。
                in_summary = False
                summary_uuid_seen = False
            else:
                continue

        match = TIMESTAMP.match(line)
        if not match:
            # pmset 的 WakeDetails 後可能用無時間戳續行列出驅動原因。
            if CONTINUATION.match(line.strip()):
                continue
            raise ValueError(f"第 {line_number} 行格式不符")

        try:
            local_timestamp = dt.datetime.strptime(
                match.group(1), "%Y-%m-%d %H:%M:%S %z"
            )
        except ValueError as error:
            raise ValueError(f"第 {line_number} 行時間格式不符") from error
        timestamp = local_timestamp.astimezone(UTC)

        record_count += 1
        if earliest_ts is None or timestamp < earliest_ts:
            earliest_ts = timestamp
        event_match = EVENT.match(match.group(2).strip())
        if not event_match:
            continue

        name, details = event_match.groups()
        if name == "Sleep" and details.startswith("Entering Sleep state"):
            events.append((timestamp, line_number, "sleep", local_timestamp))
        elif name == "Wake" and re.match(r"^Wake from(?:\s|$)", details):
            # Wake Requests、DarkWake 等都不代表真正醒來。
            events.append((timestamp, line_number, "wake", local_timestamp))

    if in_summary:
        raise ValueError("pmset 摘要資料不完整")
    if record_count == 0 or earliest_ts is None:
        raise ValueError("pmset 記錄為空或沒有有效時間戳")

    events.sort(key=lambda event: (event[0], event[1]))
    return (
        [
            (timestamp, kind, local_timestamp)
            for timestamp, _, kind, local_timestamp in events
        ],
        earliest_ts,
    )


def parse_events(lines: Iterable[str]) -> list[tuple[dt.datetime, str, dt.datetime]]:
    events, _ = parse_log(lines)
    return events


def build_sleep_intervals(
    events: list[tuple[dt.datetime, str, dt.datetime]],
) -> list[tuple[dt.datetime, dt.datetime, dt.datetime | None, dt.datetime | None]]:
    sleeping_since: tuple[dt.datetime, dt.datetime] | None = None
    intervals: list[
        tuple[dt.datetime, dt.datetime, dt.datetime | None, dt.datetime | None]
    ] = []

    for timestamp, kind, local_timestamp in events:
        if kind == "sleep":
            # DarkWake 後的 Back to Sleep 不會結束既有睡眠狀態。
            if sleeping_since is None:
                sleeping_since = (timestamp, local_timestamp)
        elif kind == "wake" and sleeping_since is not None:
            intervals.append((sleeping_since[0], sleeping_since[1], timestamp, local_timestamp))
            sleeping_since = None

    if sleeping_since is not None:
        intervals.append((sleeping_since[0], sleeping_since[1], None, None))

    return intervals


def find_sleep_interval_in(
    intervals: list[tuple[dt.datetime, dt.datetime, dt.datetime | None, dt.datetime | None]],
    start: dt.datetime,
    end: dt.datetime,
) -> tuple[dt.datetime, dt.datetime | None] | None:
    for sleep_time, sleep_display, wake_time, wake_display in intervals:
        if start == end:
            if sleep_time == start:
                return sleep_display, wake_display
            if sleep_time < start and wake_time is not None and wake_time >= start:
                return sleep_display, wake_display
            continue
        # 入睡事件在考卷區間內就算睡過，即使醒來發生於區間結束之後。
        if start <= sleep_time < end:
            return sleep_display, wake_display
        # 開跑前已睡著且有確認 Wake，只要醒來時間不早於區間起點即有重疊（含涵蓋整段短題）。
        if sleep_time < start and wake_time is not None and wake_time >= start:
            return sleep_display, wake_display
    return None


def find_sleep_interval(
    events: list[tuple[dt.datetime, str, dt.datetime]],
    start: dt.datetime,
    end: dt.datetime,
) -> tuple[dt.datetime, dt.datetime | None] | None:
    return find_sleep_interval_in(build_sleep_intervals(events), start, end)


def evaluate_query(
    intervals: list[tuple[dt.datetime, dt.datetime, dt.datetime | None, dt.datetime | None]],
    earliest_ts: dt.datetime,
    start: dt.datetime,
    end: dt.datetime,
) -> tuple[str, str, str]:
    interval = find_sleep_interval_in(intervals, start, end)
    if interval is not None:
        sleep_time, wake_time = interval
        wake_text = (
            format_timestamp(wake_time)
            if wake_time
            else format_timestamp(end.astimezone(sleep_time.tzinfo))
        )
        return ("SLEPT", format_timestamp(sleep_time), wake_text)
    if earliest_ts > start:
        return (
            "UNCOVERED",
            f"pmset 紀錄最早時間（{format_timestamp(earliest_ts)}）晚於查詢起點（{format_timestamp(start)}），可能已輪替",
            "",
        )
    return ("AWAKE", "", "")


def main(argv: list[str]) -> int:
    try:
        mode, payload = parse_arguments(argv)
        events, earliest_ts = parse_log(sys.stdin)
    except (OSError, ValueError) as error:
        return warn(str(error))

    if mode == "check":
        print(f"OK\t{int(earliest_ts.timestamp())}")
        return 0

    intervals = build_sleep_intervals(events)

    if mode == "single":
        assert isinstance(payload, tuple)
        start_epoch, end_epoch = payload
        try:
            start = epoch_datetime(start_epoch)
            end = epoch_datetime(end_epoch)
        except ValueError as error:
            return warn(str(error))
        status, arg1, arg2 = evaluate_query(intervals, earliest_ts, start, end)
        if status == "SLEPT":
            print(f"SLEPT\t{arg1}\t{arg2}")
        elif status == "UNCOVERED":
            return warn(arg1)
        else:
            print("AWAKE")
        return 0

    if mode == "batch":
        assert isinstance(payload, str)
        try:
            with open(payload, "r", encoding="utf-8") as fh:
                query_lines = fh.readlines()
        except OSError as error:
            return warn(f"無法讀取批次區間檔：{error}")

        for raw in query_lines:
            line = raw.rstrip("\r\n")
            if not line.strip():
                continue
            parts = line.split("\t")
            if len(parts) != 3:
                bad_id = parts[0] if parts else "?"
                print(f"{bad_id}\tERROR\t區間格式錯誤")
                continue
            item_id, raw_start, raw_end = parts
            try:
                start_val = float(raw_start)
                end_val = float(raw_end)
                if not math.isfinite(start_val) or not math.isfinite(end_val) or start_val <= 0 or end_val < start_val:
                    raise ValueError("時間區間無效")
                start_dt = epoch_datetime(start_val)
                end_dt = epoch_datetime(end_val)
            except ValueError as error:
                clean = str(error).replace("\t", " ").replace("\n", " ")
                print(f"{item_id}\tERROR\t{clean}")
                continue

            status, arg1, arg2 = evaluate_query(intervals, earliest_ts, start_dt, end_dt)
            if status == "SLEPT":
                print(f"{item_id}\tSLEPT\t{arg1}\t{arg2}")
            elif status == "UNCOVERED":
                clean = arg1.replace("\t", " ").replace("\n", " ")
                print(f"{item_id}\tERROR\t{clean}")
            else:
                print(f"{item_id}\tAWAKE")
        return 0

    return warn("未知模式")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
