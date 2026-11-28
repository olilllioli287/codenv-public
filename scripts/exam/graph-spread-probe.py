#!/usr/bin/env python3
"""C585 native black-box probe for graph spread layout, red-pill attribution, determinism, and 30-chat performance."""

from __future__ import annotations

import json
import math
import os
import pathlib
import signal
import subprocess
import sys
import time
from typing import Any

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import psread  # noqa: E402

FAKE_AGY = pathlib.Path(os.environ["CODENV_TEST_AGY_BIN"]) if os.environ.get("CODENV_TEST_AGY_BIN") else None


def check(label: str, passed: bool, detail: str = "") -> bool:
    status = "通過" if passed else "失敗"
    suffix = f"；{detail}" if detail else ""
    print(f"{status}：{label}{suffix}", flush=True)
    return passed


def read_processes() -> list[tuple[int, int, str]]:
    return psread.pid_ppid_command()


def app_pids(state: pathlib.Path, rows: list[tuple[int, int, str]] | None = None) -> list[int]:
    rows = rows if rows is not None else read_processes()
    needle = str(state)
    return [
        pid for pid, _ppid, command in rows
        if needle in command and "--state-dir" in command and "/Contents/MacOS/Workbench" in command
    ]


def descendants(roots: list[int], rows: list[tuple[int, int, str]]) -> list[tuple[int, str]]:
    parents = {pid: ppid for pid, ppid, _command in rows}
    commands = {pid: command for pid, _ppid, command in rows}
    found: set[int] = set()
    frontier = list(roots)
    while frontier:
        parent = frontier.pop()
        for pid, ppid in parents.items():
            if ppid == parent and pid not in found:
                found.add(pid)
                frontier.append(pid)
    return [(pid, commands[pid]) for pid in found if pid in commands]


def stop_test_app(state: pathlib.Path) -> bool:
    for pid in app_pids(state):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and app_pids(state):
        time.sleep(0.2)
    for pid in app_pids(state):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    return not app_pids(state)


def run_instance(
    app: pathlib.Path,
    state: pathlib.Path,
    label: str,
    wait_files: list[pathlib.Path],
    graph_ops: list[str],
    commander_ops: list[str] | None = None,
    store_ops: list[str] | None = None,
) -> bool:
    state.mkdir(parents=True, exist_ok=True)
    compact = state / "compact-state"
    claude_home = state / ".claude"
    project = state / "project"
    compact.mkdir(parents=True, exist_ok=True)
    claude_home.mkdir(parents=True, exist_ok=True)
    project.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(compact)
    env["CODENV_POOL_USAGE_FILE"] = str(state / "pool-usage.json")
    command = [
        "/usr/bin/open", "-g", "-n", str(app), "--args",
        "--state-dir", str(state),
        "--claude-home", str(claude_home),
        "--background", "--test-screen", "ipad", "--test-hidden", "--usage-fake",
        "--agy-bin", str(FAKE_AGY),
        "--right-tab", "0.7:windows",
    ]
    for op in commander_ops or []:
        command.extend(["--commander-op", op])
    for op in store_ops or []:
        command.extend(["--store-op", op])
    for op in graph_ops:
        command.extend(["--graph-op", op])
    command.extend(["--quit", "60", "-NSAppSleepDisabled", "YES", "-ApplePersistenceIgnoreState", "YES"])

    opened = subprocess.run(command, env=env, capture_output=True, text=True, check=False)
    if opened.returncode != 0:
        check(f"{label} open -g 啟動測試實例", False, f"exit={opened.returncode}")
        return False

    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        if all(p.is_file() and p.stat().st_size > 0 for p in wait_files):
            break
        time.sleep(0.25)

    files_ok = all(p.is_file() and p.stat().st_size > 0 for p in wait_files)
    check(f"{label} 所有輸出檔就緒", files_ok, f"缺少={[str(p.name) for p in wait_files if not (p.is_file() and p.stat().st_size > 0)]}")

    rows = read_processes()
    roots = app_pids(state, rows)
    child_cmds = [text for _pid, text in descendants(roots, rows)]
    agy_children = [text for text in child_cmds if "agy -p=" in text]
    security_children = [text for text in child_cmds if "security" in pathlib.Path(text.split()[0]).name.lower()]
    check(f"{label} 未啟動真 agy 子程序", not agy_children, f"數量={len(agy_children)}")
    check(f"{label} 未啟動 security 子程序", not security_children, f"數量={len(security_children)}")
    stopped = stop_test_app(state)
    check(f"{label} 測試 App 已停止", stopped, f"殘留 PID={app_pids(state)}")
    return files_ok and not agy_children and not security_children and stopped


def to_screen(graph: dict[str, Any], node: dict[str, Any]) -> tuple[float, float]:
    b = graph["bounds"]
    vp = graph["viewport"]
    return (
        b["x"] + b["width"] / 2.0 + vp["x"] + node["fx"] * vp["scale"],
        b["y"] + b["height"] / 2.0 + vp["y"] + node["fy"] * vp["scale"],
    )


def point_to_segment_distance(p: tuple[float, float], a: tuple[float, float], b: tuple[float, float]) -> float:
    vx, vy = b[0] - a[0], b[1] - a[1]
    len_sq = vx * vx + vy * vy
    if len_sq < 1e-6:
        return math.hypot(p[0] - a[0], p[1] - a[1])
    t = max(0.0, min(1.0, ((p[0] - a[0]) * vx + (p[1] - a[1]) * vy) / len_sq))
    return math.hypot(p[0] - (a[0] + t * vx), p[1] - (a[1] + t * vy))


def quad_bezier_distance(p: tuple[float, float], a: tuple[float, float], c: tuple[float, float], b: tuple[float, float], samples: int = 24) -> float:
    def pt(t: float) -> tuple[float, float]:
        u = 1.0 - t
        return (u * u * a[0] + 2 * u * t * c[0] + t * t * b[0],
                u * u * a[1] + 2 * u * t * c[1] + t * t * b[1])
    best = float("inf")
    prev = pt(0.0)
    for k in range(1, samples + 1):
        cur = pt(k / samples)
        best = min(best, point_to_segment_distance(p, prev, cur))
        prev = cur
    return best


def segments_properly_intersect(a1: tuple[float, float], a2: tuple[float, float], b1: tuple[float, float], b2: tuple[float, float]) -> bool:
    def orient(p: tuple[float, float], q: tuple[float, float], r: tuple[float, float]) -> float:
        return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0])
    eps = 1e-4
    o1, o2 = orient(a1, a2, b1), orient(a1, a2, b2)
    o3, o4 = orient(b1, b2, a1), orient(b1, b2, a2)
    return ((o1 > eps and o2 < -eps) or (o1 < -eps and o2 > eps)) and ((o3 > eps and o4 < -eps) or (o3 < -eps and o4 > eps))


def rects_intersect(r1: dict[str, float], r2: dict[str, float]) -> bool:
    return not (
        r1["x"] + r1["width"] <= r2["x"] + 0.01
        or r2["x"] + r2["width"] <= r1["x"] + 0.01
        or r1["y"] + r1["height"] <= r2["y"] + 0.01
        or r2["y"] + r2["height"] <= r1["y"] + 0.01
    )


def verify_geometry_metrics(
    graph: dict[str, Any] | None,
    label: str,
    big: bool,
    expected_areas: int,
    expected_chats: int,
    expected_centers: int = 1,
    check_perf: bool = True,
) -> bool:
    expected_total = expected_centers + expected_areas + expected_chats
    if not isinstance(graph, dict):
        check(
            f"{label} 節點數 == 中心({expected_centers})+區({expected_areas})+聊天室({expected_chats})={expected_total}",
            False,
            f"graph 無效（type={type(graph).__name__}），actual total=0 (center=0, area=0, chat=0)",
        )
        return False

    okay = True
    raw_nodes = graph.get("nodes")
    nodes = [n for n in raw_nodes if isinstance(n, dict)] if isinstance(raw_nodes, list) else []
    actual_total = len(raw_nodes) if isinstance(raw_nodes, list) else 0
    actual_centers = sum(1 for n in nodes if n.get("kind") == "center")
    actual_areas = sum(1 for n in nodes if n.get("kind") == "area")
    actual_chats = sum(1 for n in nodes if n.get("kind") == "chat")
    counts_ok = (
        isinstance(raw_nodes, list)
        and len(nodes) == actual_total
        and expected_centers >= 1
        and expected_areas >= 0
        and expected_chats >= 0
        and expected_total > 0
        and actual_total == expected_total
        and actual_centers == expected_centers
        and actual_areas == expected_areas
        and actual_chats == expected_chats
    )
    okay &= check(
        f"{label} 節點數 == 中心({expected_centers})+區({expected_areas})+聊天室({expected_chats})={expected_total}",
        counts_ok,
        f"actual total={actual_total} (center={actual_centers}, area={actual_areas}, chat={actual_chats})",
    )
    if not counts_ok:
        return False

    if not isinstance(graph.get("viewport"), dict) or not isinstance(graph.get("bounds"), dict):
        check(f"{label} dump 含 viewport 與 bounds", False, f"keys={sorted(graph.keys())}")
        return False

    okay &= check(f"{label} alpha == 0（已同步收斂）", abs(float(graph.get("alpha", -1))) <= 1e-6, f"alpha={graph.get('alpha')}")
    okay &= check(f"{label} allNodesVisible == True", graph.get("allNodesVisible") is True)
    if check_perf:
        okay &= check(f"{label} stepMs < 2.0", float(graph.get("stepMs", 99)) < 2.0, f"stepMs={graph.get('stepMs')}")
        okay &= check(f"{label} drawMs < 16.0", float(graph.get("drawMs", 99)) < 16.0, f"drawMs={graph.get('drawMs')}")

    # 1) 世界座標最小間距 + 螢幕座標圓不重疊
    ns = 1.25 if big else 1.0
    scale = float(graph["viewport"]["scale"])
    min_world_ok = True
    min_area_ok = True
    screen_ok = True
    worst_world = ""
    for i in range(len(nodes)):
        for j in range(i + 1, len(nodes)):
            a, b = nodes[i], nodes[j]
            d = math.hypot(a["fx"] - b["fx"], a["fy"] - b["fy"])
            req = a["r"] + b["r"] + 20.0
            if d < req - 0.1:
                min_world_ok = False
                worst_world = f"{a['title']}/{b['title']}={d:.2f}<{req:.2f}"
            if a["kind"] == "area" and b["kind"] == "area" and d < 80.0 - 0.1:
                min_area_ok = False
            sa, sb = to_screen(graph, a), to_screen(graph, b)
            sd = math.hypot(sa[0] - sb[0], sa[1] - sb[1])
            ra = max(a["r"] * scale * ns, 3.0 if a["kind"] == "chat" else 5.0)
            rb = max(b["r"] * scale * ns, 3.0 if b["kind"] == "chat" else 5.0)
            if sd < ra + rb - 0.1:
                screen_ok = False
    okay &= check(f"{label} 任意兩節點世界距 >= r1+r2+20", min_world_ok, worst_world)
    okay &= check(f"{label} 區與區中心距 >= 80", min_area_ok)
    okay &= check(f"{label} 螢幕座標節點圓不重疊", screen_ok)

    # 2) 外向群聚、零回捲與頂層區角度區間不互穿
    by_title = {n["rawTitle"]: n for n in nodes}
    outward_ok = True
    for n in nodes:
        if n["kind"] == "chat" and n.get("parent") in by_title:
            parent = by_title[n["parent"]]
            if parent["kind"] == "area":
                if math.hypot(n["fx"], n["fy"]) <= math.hypot(parent["fx"], parent["fy"]) + 15.0:
                    outward_ok = False
    okay &= check(f"{label} 區內聊天室距原點 > 父區 + 15 pt", outward_ok)

    # 頂層區角度區間互不重疊（利用 tree edges 回溯每個節點所屬頂層區）
    by_id = {n["nodeID"]: n for n in nodes}
    tree_edges = [e for e in graph.get("edges", []) if e.get("kind") == "tree"]
    parent_of = {e["toID"]: e["fromID"] for e in tree_edges}
    center_node = next((n for n in nodes if n["kind"] == "center"), None)
    if center_node is not None:
        center_id = center_node["nodeID"]
        top_areas = [n for n in nodes if n["kind"] == "area" and parent_of.get(n["nodeID"]) == center_id]
        if len(top_areas) > 1:
            def wrap_ang(a: float) -> float:
                r = math.fmod(a, 2.0 * math.pi)
                if r > math.pi:
                    r -= 2.0 * math.pi
                if r < -math.pi:
                    r += 2.0 * math.pi
                return r

            def top_area_of(nid: str) -> str | None:
                cur = nid
                seen: set[str] = set()
                while cur in parent_of and cur not in seen:
                    seen.add(cur)
                    p = parent_of[cur]
                    if p == center_id:
                        return cur if by_id.get(cur, {}).get("kind") == "area" else None
                    cur = p
                return None

            intervals: list[tuple[str, float, float]] = []
            for area in top_areas:
                aid = area["nodeID"]
                ac = math.atan2(area["fy"], area["fx"])
                members = [n for n in nodes if n["nodeID"] == aid or top_area_of(n["nodeID"]) == aid]
                offs = [wrap_ang(math.atan2(m["fy"], m["fx"]) - ac) for m in members]
                intervals.append((aid, ac + min(offs), ac + max(offs)))

            def arc_contains(start: float, end: float, ang: float) -> bool:
                span = end - start
                d = (ang - start) % (2.0 * math.pi)
                return d <= span + 1e-4

            disjoint = True
            for i in range(len(intervals)):
                for j in range(i + 1, len(intervals)):
                    _, s1, e1 = intervals[i]
                    _, s2, e2 = intervals[j]
                    if arc_contains(s1, e1, s2) or arc_contains(s1, e1, e2) or arc_contains(s2, e2, s1) or arc_contains(s2, e2, e1):
                        disjoint = False
            okay &= check(f"{label} 不同頂層區角度區間不互穿", disjoint)

    # 3) 樹狀邊零交叉
    crossings = 0
    for i in range(len(tree_edges)):
        for j in range(i + 1, len(tree_edges)):
            e1, e2 = tree_edges[i], tree_edges[j]
            if len({e1["fromID"], e1["toID"], e2["fromID"], e2["toID"]}) < 4:
                continue
            a1 = (by_id[e1["fromID"]]["fx"], by_id[e1["fromID"]]["fy"])
            a2 = (by_id[e1["toID"]]["fx"], by_id[e1["toID"]]["fy"])
            b1 = (by_id[e2["fromID"]]["fx"], by_id[e2["fromID"]]["fy"])
            b2 = (by_id[e2["toID"]]["fx"], by_id[e2["toID"]]["fy"])
            if segments_properly_intersect(a1, a2, b1, b2):
                crossings += 1
    okay &= check(f"{label} 樹狀邊交叉數 == 0", crossings == 0, f"crossings={crossings}")

    # 4) 已繪出節點標籤框兩兩不相交
    frames = [n["labelFrame"] for n in nodes if isinstance(n.get("labelFrame"), dict)]
    labels_disjoint = True
    for i in range(len(frames)):
        for j in range(i + 1, len(frames)):
            if rects_intersect(frames[i], frames[j]):
                labels_disjoint = False
    okay &= check(f"{label} 已繪出 labelFrame 兩兩不相交", labels_disjoint)
    return okay


def exercise_spread_fixture(app: pathlib.Path, base: pathlib.Path) -> bool:
    state = base / "spread-fixture" / "state"
    project = state / "project"
    dump_right = state / "spread-right.json"
    dump_panel = state / "spread-panel.json"
    shot_right = state / "spread-right.png"
    shot_panel = state / "spread-f6.png"
    okay = run_instance(
        app, state, "spread-fixture-run1",
        [dump_right, dump_panel, shot_right, shot_panel],
        commander_ops=[f"0.4:new:SpreadChief:SpreadGroup:{project}:multi"],
        store_ops=["0.9:select-session:SpreadChief"],
        graph_ops=[
            "1.1:mode:graph",
            "1.4:spread-fixture",
            f"2.2:dump:{dump_right}",
            f"2.4:shot:{shot_right}",
            "2.8:panel:open",
            f"3.5:dump:{dump_panel}",
            f"3.7:shot:{shot_panel}",
        ],
    )
    if not okay:
        return False

    # 第二次獨立啟動同一個 state.json，驗證跨啟動決定性 (<= 0.01 pt)
    dump_run2 = state / "spread-right-run2.json"
    okay &= run_instance(
        app, state, "spread-fixture-run2",
        [dump_run2],
        store_ops=["0.9:select-session:SpreadChief"],
        graph_ops=["1.1:mode:graph", f"2.2:dump:{dump_run2}"],
    )
    if not okay:
        return False

    r1 = json.loads(dump_right.read_text(encoding="utf-8")).get("right")
    p1 = json.loads(dump_panel.read_text(encoding="utf-8")).get("panel")
    r2 = json.loads(dump_run2.read_text(encoding="utf-8")).get("right")

    for view_label, g, big in [("spread-right", r1, False), ("spread-f6", p1, True)]:
        view_ok = verify_geometry_metrics(g, view_label, big=big, expected_areas=1, expected_chats=2)
        okay &= view_ok
        if not view_ok:
            continue
        edges = [e for e in g.get("edges", []) if e.get("kind") == "assignment" and e.get("stage") == "stuck"]
        okay &= check(f"{view_label} 有 stuck 紅框派工邊", len(edges) == 1, f"count={len(edges)}")
        if edges:
            e = edges[0]
            has_fields = isinstance(e.get("curved"), bool) and isinstance(e.get("controlPoint"), dict) and "pillRect" in e and isinstance(e.get("minNonEndpointClearance"), (int, float))
            okay &= check(f"{view_label} dump 含新增觀測欄位", has_fields)
            clr = float(e.get("minNonEndpointClearance", -1))
            okay &= check(f"{view_label} minNonEndpointClearance >= 10.0 pt", clr >= 10.0, f"actual={clr:.2f}")
            if isinstance(e.get("pillRect"), dict):
                nodes_by_title = {n["rawTitle"]: n for n in g["nodes"]}
                codex_scr = to_screen(g, nodes_by_title["codex"])
                from_scr = to_screen(g, next(n for n in g["nodes"] if n["nodeID"] == e["fromID"]))
                to_scr = to_screen(g, next(n for n in g["nodes"] if n["nodeID"] == e["toID"]))
                ctrl = (float(e["controlPoint"]["x"]), float(e["controlPoint"]["y"]))
                pill = e["pillRect"]
                pill_center = (pill["x"] + pill["width"] / 2.0, pill["y"] + pill["height"] / 2.0)
                d_curve = quad_bezier_distance(pill_center, from_scr, ctrl, to_scr)
                d_codex = math.hypot(pill_center[0] - codex_scr[0], pill_center[1] - codex_scr[1])
                okay &= check(f"{view_label} pillRect 中心距曲線 < 距 codex", d_curve < d_codex, f"dCurve={d_curve:.2f}, dCodex={d_codex:.2f}")

    if isinstance(r1, dict) and isinstance(r2, dict):
        pos1 = {n["nodeID"]: (n["fx"], n["fy"]) for n in r1.get("nodes", []) if isinstance(n, dict) and "nodeID" in n}
        pos2 = {n["nodeID"]: (n["fx"], n["fy"]) for n in r2.get("nodes", []) if isinstance(n, dict) and "nodeID" in n}
        common = set(pos1.keys()) & set(pos2.keys())
        same_set = len(pos1) == 4 and set(pos1.keys()) == set(pos2.keys())
        max_diff = max((math.hypot(pos1[k][0] - pos2[k][0], pos1[k][1] - pos2[k][1]) for k in common), default=999.0)
        okay &= check(
            "跨兩次獨立啟動座標差值 <= 0.01 pt",
            same_set and max_diff <= 0.01,
            f"nodes=({len(pos1)},{len(pos2)}), max_diff={max_diff:.6f}",
        )
    else:
        okay &= check("跨兩次獨立啟動座標差值 <= 0.01 pt", False, "dump 缺少 right 物件")
    return okay


def exercise_30_chats(app: pathlib.Path, base: pathlib.Path) -> bool:
    okay = True
    # (a) 4 區共 30 聊天室 + 3 條派工線（預期：1 中心 + 4 區 + 30 聊天室 = 35 節點）
    state30 = base / "spread30" / "state"
    project30 = state30 / "project"
    dump_r = state30 / "spread30-right.json"
    dump_p = state30 / "spread30-panel.json"
    shot_r = state30 / "spread30-right.png"
    shot_p = state30 / "spread30-f6.png"
    ok1 = run_instance(
        app, state30, "spread30-fixture",
        [dump_r, dump_p, shot_r, shot_p],
        commander_ops=[f"0.4:new:Spread30Chief:Spread30Group:{project30}:multi"],
        store_ops=["0.9:select-session:Spread30Chief"],
        graph_ops=[
            "1.1:mode:graph",
            "1.4:spread30-fixture",
            f"2.4:dump:{dump_r}",
            f"2.6:shot:{shot_r}",
            "3.0:panel:open",
            f"3.8:dump:{dump_p}",
            f"4.0:shot:{shot_p}",
        ],
    )
    okay &= ok1
    if ok1:
        gr = json.loads(dump_r.read_text(encoding="utf-8")).get("right")
        gp = json.loads(dump_p.read_text(encoding="utf-8")).get("panel")
        okay &= verify_geometry_metrics(gr, "spread30-right", big=False, expected_areas=4, expected_chats=30)
        okay &= verify_geometry_metrics(gp, "spread30-f6", big=True, expected_areas=4, expected_chats=30)

    # (b) 單區 30 聊天室（預期：1 中心 + 1 區 + 30 聊天室 = 32 節點）
    state_b = base / "burst30" / "state"
    project_b = state_b / "project"
    dump_b = state_b / "burst30-right.json"
    shot_b = state_b / "burst30-right.png"
    ok2 = run_instance(
        app, state_b, "area-burst-30",
        [dump_b, shot_b],
        commander_ops=[f"0.4:new:Burst30Chief:Burst30Group:{project_b}:multi"],
        store_ops=["0.9:select-session:Burst30Chief"],
        graph_ops=[
            "1.1:mode:graph",
            "1.4:area-burst:30",
            f"2.4:dump:{dump_b}",
            f"2.6:shot:{shot_b}",
        ],
    )
    okay &= ok2
    if ok2:
        gb = json.loads(dump_b.read_text(encoding="utf-8")).get("right")
        okay &= verify_geometry_metrics(gb, "burst30-right", big=False, expected_areas=1, expected_chats=30)
    return okay


def main() -> int:
    if len(sys.argv) != 3:
        print("用法：graph-spread-probe.py <codenv-test.app> <暫存根目錄>", file=sys.stderr)
        return 2
    app = pathlib.Path(sys.argv[1]).resolve()
    base = pathlib.Path(sys.argv[2]).resolve() / "c585-graph-spread"
    base.mkdir(parents=True, exist_ok=True)
    if FAKE_AGY is None or not FAKE_AGY.is_file() or not os.access(FAKE_AGY, os.X_OK):
        print("請設定可執行的 CODENV_TEST_AGY_BIN 假 agy", file=sys.stderr)
        return 2
    if not (app / "Contents" / "MacOS" / "Workbench").is_file():
        print(f"找不到測試 App 可執行檔：{app}", file=sys.stderr)
        return 2

    passed = all([
        exercise_spread_fixture(app, base),
        exercise_30_chats(app, base),
    ])
    check("C585 關聯圖版面分散、紅框歸屬、決定性與 30 聊天室全數驗收", passed)
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
