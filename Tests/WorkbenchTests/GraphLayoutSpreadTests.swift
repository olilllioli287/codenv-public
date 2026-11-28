import AppKit
import Foundation
import XCTest
@testable import Workbench

final class GraphLayoutSpreadTests: XCTestCase {
    // MARK: - Helpers

    private func makeUUID(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", n))!
    }

    private func makeNode(
        id: UUID,
        kind: GraphNodeInfo.Kind,
        title: String,
        parent: UUID?,
        state: RPState = .idle,
        context: Int? = nil,
        isAreaLead: Bool = false,
        assignment: GraphAssignment? = nil
    ) -> GraphNodeInfo {
        GraphNodeInfo(
            id: id,
            kind: kind,
            title: title,
            parent: parent,
            state: state,
            context: context,
            placed: true,
            hue: 0.2,
            rawTitle: title,
            isAreaLead: isAreaLead,
            assignment: assignment
        )
    }

    private func makeAssignment(
        title: String,
        stage: GraphAssignment.Stage,
        assignerID: UUID,
        assignerName: String
    ) -> GraphAssignment {
        GraphAssignment(
            taskTitle: title,
            shortTitle: GraphAssignment.shorten(title, limit: 12),
            stage: stage,
            elapsedSeconds: 300,
            elapsedText: "5 分鐘",
            lastAction: "等待回覆",
            assignerName: assignerName,
            assignerID: assignerID,
            activeDispatch: true,
            dispatchClosedReason: nil
        )
    }

    private func segmentsProperlyIntersect(_ a1: CGPoint, _ a2: CGPoint, _ b1: CGPoint, _ b2: CGPoint) -> Bool {
        func orient(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        let eps: CGFloat = 1e-4
        let o1 = orient(a1, a2, b1)
        let o2 = orient(a1, a2, b2)
        let o3 = orient(b1, b2, a1)
        let o4 = orient(b1, b2, a2)
        return ((o1 > eps && o2 < -eps) || (o1 < -eps && o2 > eps))
            && ((o3 > eps && o4 < -eps) || (o3 < -eps && o4 > eps))
    }

    private func countTreeEdgeCrossings(infos: [GraphNodeInfo], positions: [UUID: CGPoint]) -> Int {
        let edges: [(UUID, UUID, CGPoint, CGPoint)] = infos.compactMap { info in
            guard let pid = info.parent, let a = positions[pid], let b = positions[info.id] else { return nil }
            return (pid, info.id, a, b)
        }
        var crossings = 0
        for i in 0..<edges.count {
            for j in (i + 1)..<edges.count {
                let e1 = edges[i], e2 = edges[j]
                if e1.0 == e2.0 || e1.0 == e2.1 || e1.1 == e2.0 || e1.1 == e2.1 { continue }
                if segmentsProperlyIntersect(e1.2, e1.3, e2.2, e2.3) { crossings += 1 }
            }
        }
        return crossings
    }

    private func verifyMinimumDistances(infos: [GraphNodeInfo], result: ChatGraphView.SpreadLayoutResult, file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<infos.count {
            for j in (i + 1)..<infos.count {
                let a = infos[i], b = infos[j]
                guard let pa = result.positions[a.id], let pb = result.positions[b.id],
                      let ra = result.radii[a.id], let rb = result.radii[b.id] else {
                    XCTFail("缺少節點座標", file: file, line: line)
                    return
                }
                let d = hypot(pa.x - pb.x, pa.y - pb.y)
                XCTAssertGreaterThanOrEqual(d, ra + rb + 20.0 - 0.1,
                                            "\(a.title) 與 \(b.title) 間距不足：\(d) < \(ra + rb + 20)", file: file, line: line)
                if a.kind == .area && b.kind == .area {
                    XCTAssertGreaterThanOrEqual(d, 80.0 - 0.1,
                                                "兩區 \(a.title) 與 \(b.title) 中心距不足 80pt：\(d)", file: file, line: line)
                }
            }
        }
    }

    private func verifyOutwardNoRollback(infos: [GraphNodeInfo], result: ChatGraphView.SpreadLayoutResult, file: StaticString = #filePath, line: UInt = #line) {
        let byID = Dictionary(uniqueKeysWithValues: infos.map { ($0.id, $0) })
        for info in infos where info.kind == .chat {
            guard let pid = info.parent, let pInfo = byID[pid], pInfo.kind == .area,
                  let cp = result.positions[info.id], let pp = result.positions[pid] else { continue }
            let chatDist = hypot(cp.x, cp.y)
            let areaDist = hypot(pp.x, pp.y)
            XCTAssertGreaterThan(chatDist, areaDist + 15.0,
                                 "聊天室 \(info.title) 回捲內側：\(chatDist) <= \(areaDist) + 15", file: file, line: line)
        }
    }

    private func verifyDisjointTopAreaSectors(infos: [GraphNodeInfo], result: ChatGraphView.SpreadLayoutResult, file: StaticString = #filePath, line: UInt = #line) {
        let topAreas = infos.filter { $0.kind == .area && infos.first(where: { $0.id == $0.parent }) == nil && $0.parent == infos.first(where: { $0.kind == .center })?.id }
        guard topAreas.count > 1 else { return }
        var intervals: [(UUID, Double, Double)] = []
        for area in topAreas {
            guard let sc = result.sectorCenters[area.id] else { continue }
            let members = infos.filter { $0.id == area.id || result.topAreaIDs[$0.id] == area.id }
            var minOff = Double.infinity, maxOff = -Double.infinity
            for m in members {
                guard let p = result.positions[m.id] else { continue }
                let ang = atan2(Double(p.y), Double(p.x))
                let off = ChatGraphView.wrapAngle(ang - sc)
                minOff = min(minOff, off)
                maxOff = max(maxOff, off)
                if let hs = result.sectorHalfSpans[m.id], hs < .pi - 0.01 {
                    let localOff = abs(ChatGraphView.wrapAngle(ang - (result.sectorCenters[m.id] ?? sc)))
                    XCTAssertLessThanOrEqual(localOff, hs + 0.02, "\(m.title) 超出所屬扇區", file: file, line: line)
                }
            }
            intervals.append((area.id, sc + minOff, sc + maxOff))
        }
        // 以單位圓角度弧驗證不同頂層區的角度區間互不重疊
        func arcContains(_ start: Double, _ end: Double, angle: Double) -> Bool {
            let span = end - start
            var d = (angle - start).truncatingRemainder(dividingBy: 2 * .pi)
            if d < 0 { d += 2 * .pi }
            return d <= span + 1e-4
        }
        for i in 0..<intervals.count {
            for j in (i + 1)..<intervals.count {
                let a = intervals[i], b = intervals[j]
                let overlap = arcContains(a.1, a.2, angle: b.1) || arcContains(a.1, a.2, angle: b.2)
                    || arcContains(b.1, b.2, angle: a.1) || arcContains(b.1, b.2, angle: a.2)
                XCTAssertFalse(overlap, "不同頂層區角度區間互穿：\(a) vs \(b)", file: file, line: line)
            }
        }
    }

    // MARK: - 1. 同區 2 節點外向展開不回捲

    func testTwoNodesInSingleAreaExpandOutwardWithoutRollback() {
        let centerID = makeUUID(1)
        let areaID = makeUUID(2)
        let codexID = makeUUID(3)
        let deputyID = makeUUID(4)
        let infos = [
            makeNode(id: centerID, kind: .center, title: "總指揮", parent: nil),
            makeNode(id: areaID, kind: .area, title: "施工班", parent: centerID),
            makeNode(id: codexID, kind: .chat, title: "codex", parent: areaID),
            makeNode(id: deputyID, kind: .chat, title: "副把手", parent: areaID)
        ]
        let res = ChatGraphView.computeSpreadLayout(infos: infos)
        XCTAssertEqual(res.finalAlpha, 0, "同步收斂後 alpha 必須歸零")
        verifyMinimumDistances(infos: infos, result: res)
        verifyOutwardNoRollback(infos: infos, result: res)
        XCTAssertEqual(countTreeEdgeCrossings(infos: infos, positions: res.positions), 0)

        let areaPos = res.positions[areaID]!
        let areaAngle = atan2(Double(areaPos.y), Double(areaPos.x))
        for cid in [codexID, deputyID] {
            let cp = res.positions[cid]!
            let relAngle = atan2(Double(cp.y - areaPos.y), Double(cp.x - areaPos.x))
            let diff = abs(ChatGraphView.wrapAngle(relAngle - areaAngle))
            XCTAssertLessThanOrEqual(diff, 75.5 * .pi / 180.0, "子節點不得落在父節點朝外 150° 扇區外（禁止回捲內側）")
        }
    }

    // MARK: - 2. 同區 15／30 節點、3 區 × 6 節點與 4 區 30 節點（間距、扇區隔離、0 交叉）

    func testSingleArea15And30ChatsAndFourAreas30ChatsSpreadAndZeroTreeCrossings() {
        // (a) 單區 15 與 30 聊天室
        for count in [15, 30] {
            let centerID = makeUUID(100 + count * 100)
            let areaID = makeUUID(101 + count * 100)
            var infos = [
                makeNode(id: centerID, kind: .center, title: "總指揮", parent: nil),
                makeNode(id: areaID, kind: .area, title: "同區測試", parent: centerID)
            ]
            for k in 1...count {
                infos.append(makeNode(id: makeUUID(200 + count * 100 + k), kind: .chat, title: "同區聊天室\(k)", parent: areaID))
            }
            let res = ChatGraphView.computeSpreadLayout(infos: infos)
            XCTAssertEqual(res.finalAlpha, 0)
            verifyMinimumDistances(infos: infos, result: res)
            verifyOutwardNoRollback(infos: infos, result: res)
            XCTAssertEqual(countTreeEdgeCrossings(infos: infos, positions: res.positions), 0, "單區 \(count) 節點樹狀邊必須 0 交叉")
        }

        // (b) 3 區 × 6 節點
        do {
            let centerID = makeUUID(5000)
            var infos = [makeNode(id: centerID, kind: .center, title: "總指揮", parent: nil)]
            for a in 0..<3 {
                let areaID = makeUUID(5010 + a)
                infos.append(makeNode(id: areaID, kind: .area, title: "分區\(a + 1)", parent: centerID))
                for c in 0..<6 {
                    infos.append(makeNode(id: makeUUID(5100 + a * 20 + c), kind: .chat, title: "聊天\(a)-\(c)", parent: areaID))
                }
            }
            let res = ChatGraphView.computeSpreadLayout(infos: infos)
            verifyMinimumDistances(infos: infos, result: res)
            verifyOutwardNoRollback(infos: infos, result: res)
            verifyDisjointTopAreaSectors(infos: infos, result: res)
            XCTAssertEqual(countTreeEdgeCrossings(infos: infos, positions: res.positions), 0, "3 區 × 6 節點樹狀邊必須 0 交叉")
        }

        // (c) 4 區共 30 聊天室（8+8+7+7）
        do {
            let centerID = makeUUID(6000)
            var infos = [makeNode(id: centerID, kind: .center, title: "總指揮", parent: nil)]
            let counts = [8, 8, 7, 7]
            var seq = 1
            for (a, cnt) in counts.enumerated() {
                let areaID = makeUUID(6010 + a)
                infos.append(makeNode(id: areaID, kind: .area, title: "工作區\(a + 1)", parent: centerID))
                for _ in 0..<cnt {
                    infos.append(makeNode(id: makeUUID(6100 + seq), kind: .chat, title: String(format: "工作%02d", seq), parent: areaID))
                    seq += 1
                }
            }
            let res = ChatGraphView.computeSpreadLayout(infos: infos)
            XCTAssertEqual(res.finalAlpha, 0)
            verifyMinimumDistances(infos: infos, result: res)
            verifyOutwardNoRollback(infos: infos, result: res)
            verifyDisjointTopAreaSectors(infos: infos, result: res)
            XCTAssertEqual(countTreeEdgeCrossings(infos: infos, positions: res.positions), 0, "4 區 30 聊天室樹狀邊必須 0 交叉")
        }
    }

    // MARK: - 3. 派工線避障曲線與膠囊緊貼（不靠近非端點節點）

    func testDispatchCurveAvoidsObstacleAndStaysStraightWhenClear() {
        let fromID = makeUUID(7001)
        let toID = makeUUID(7002)
        let blockerID = makeUUID(7003)
        let sideBlockerID = makeUUID(7004)
        let a = CGPoint(x: 0, y: 0)
        let b = CGPoint(x: 0, y: -220)

        // 無障礙且無樹狀重疊：保持直線
        let clearCurve = ChatGraphView.resolveDispatchCurve(
            fromID: fromID, toID: toID, from: a, to: b,
            obstacles: [ChatGraphView.ObstacleNode(id: blockerID, center: CGPoint(x: 120, y: -110), radius: 8)],
            treeEdges: []
        )
        XCTAssertFalse(clearCurve.curved, "無障礙且無樹狀線重疊時應維持直線")
        XCTAssertGreaterThan(clearCurve.minNonEndpointClearance, 100)

        // 有障礙節點在直線路徑上，且左側另有鄰近節點：自動彎曲並選障礙較少一側，間距 >= 14 pt
        let blockedCurve = ChatGraphView.resolveDispatchCurve(
            fromID: fromID, toID: toID, from: a, to: b,
            obstacles: [
                ChatGraphView.ObstacleNode(id: blockerID, center: CGPoint(x: 0, y: -110), radius: 10),
                ChatGraphView.ObstacleNode(id: sideBlockerID, center: CGPoint(x: -45, y: -110), radius: 6)
            ],
            treeEdges: []
        )
        XCTAssertTrue(blockedCurve.curved, "直線受非端點節點阻擋時必須改畫二次貝茲曲線")
        XCTAssertGreaterThanOrEqual(blockedCurve.minNonEndpointClearance, 14.0,
                                    "避障曲線距非端點節點淨間距須 >= 14 pt：實際 \(blockedCurve.minNonEndpointClearance)")
        XCTAssertGreaterThan(blockedCurve.control.x, 0, "應決定性選擇障礙較少一側（右側）")

        // 與樹狀線重疊（起終點相同）也應自動彎曲分離
        let treeOverlapCurve = ChatGraphView.resolveDispatchCurve(
            fromID: fromID, toID: toID, from: a, to: b,
            obstacles: [],
            treeEdges: [ChatGraphView.TreeEdgeSegment(fromID: fromID, toID: toID, from: a, to: b)]
        )
        XCTAssertTrue(treeOverlapCurve.curved, "派工線與樹狀線重疊時應自動彎曲")
    }

    func testEdgePillStaysCloseToCurveAndRejectsUnrelatedNodeProximity() {
        let codexID = makeUUID(7103)
        let a = CGPoint(x: 100, y: 260)
        let b = CGPoint(x: 180, y: 80)
        let codexCenter = CGPoint(x: 105, y: 155)
        let curve = ChatGraphView.DispatchCurve(
            from: a, to: b,
            control: CGPoint(x: 165, y: 175),
            curved: true,
            minNonEndpointClearance: 24
        )
        let sz = CGSize(width: 56, height: 14)

        // 正常情況：可找到距離曲線 <= 28 pt 且遠離 codex 的位置
        let origin = ChatGraphView.chooseEdgePillOrigin(
            curve: curve,
            size: sz,
            placed: [CGRect(x: codexCenter.x - 6, y: codexCenter.y - 6, width: 12, height: 12)],
            obstacles: [ChatGraphView.ObstacleNode(id: codexID, center: codexCenter, radius: 5)],
            canvasBounds: CGRect(x: 0, y: 0, width: 300, height: 320)
        )
        XCTAssertNotNil(origin)
        if let origin {
            let center = CGPoint(x: origin.x + sz.width / 2, y: origin.y + sz.height / 2)
            let dCurve = curve.distance(to: center)
            let dCodex = hypot(center.x - codexCenter.x, center.y - codexCenter.y)
            XCTAssertLessThanOrEqual(dCurve, 28.5, "膠囊法線偏移不得超過 28 pt")
            XCTAssertLessThan(dCurve + 7.9, dCodex, "膠囊必須比無關節點 codex 更貼近所屬派工曲線")
        }

        // 當曲線 28 pt 內全被既放區域佔滿時：必須省略膠囊（回 nil），絕不漂移到遠處貼在 codex 旁
        let hugeBlocker = CGRect(x: 0, y: 0, width: 300, height: 320)
        let omitted = ChatGraphView.chooseEdgePillOrigin(
            curve: curve,
            size: sz,
            placed: [hugeBlocker],
            obstacles: [ChatGraphView.ObstacleNode(id: codexID, center: codexCenter, radius: 5)],
            canvasBounds: CGRect(x: 0, y: 0, width: 300, height: 320)
        )
        XCTAssertNil(omitted, "28 pt 內無合法空位時應省略膠囊，絕不漂移至無關節點旁")
    }

    // MARK: - 4. 輸入陣列反轉／重排的完全決定性（誤差 <= 1e-6）

    func testReversedAndPermutedInputProducesIdenticalCoordinates() {
        let centerID = makeUUID(8000)
        var infos = [makeNode(id: centerID, kind: .center, title: "總指揮", parent: nil)]
        for a in 0..<4 {
            let areaID = makeUUID(8010 + a)
            infos.append(makeNode(id: areaID, kind: .area, title: "區\(a + 1)", parent: centerID))
            for c in 0..<7 {
                infos.append(makeNode(id: makeUUID(8100 + a * 20 + c), kind: .chat, title: "聊天\(a)-\(c)", parent: areaID))
            }
        }
        let r1 = ChatGraphView.computeSpreadLayout(infos: infos)
        let r2 = ChatGraphView.computeSpreadLayout(infos: Array(infos.reversed()))
        // 交錯重排（偶數索引在前、奇數在後）
        let interleaved = infos.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            + infos.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        let r3 = ChatGraphView.computeSpreadLayout(infos: interleaved)

        for info in infos {
            let p1 = r1.positions[info.id]!
            let p2 = r2.positions[info.id]!
            let p3 = r3.positions[info.id]!
            XCTAssertLessThanOrEqual(hypot(p1.x - p2.x, p1.y - p2.y), 1e-6, "反轉輸入後節點 \(info.title) 座標不一致")
            XCTAssertLessThanOrEqual(hypot(p1.x - p3.x, p1.y - p3.y), 1e-6, "交錯重排後節點 \(info.title) 座標不一致")
        }
    }

    // MARK: - 5. 離線渲染驗證（spread-fixture、spread30-fixture、C137 派工標籤、效能與標籤不重疊）

    func testHeadlessRenderDumpSpreadFixtureAnd30NodesAndC137Compatibility() {
        // (a) spread-fixture（右欄窄畫布 260x320 與 F6 大畫布 1000x700）
        let chiefID = makeUUID(9001)
        let areaID = makeUUID(9002)
        let codexID = makeUUID(9003)
        let deputyID = makeUUID(9004)
        let spreadInfos = [
            makeNode(id: chiefID, kind: .center, title: "codenv", parent: nil),
            makeNode(id: areaID, kind: .area, title: "施工班", parent: chiefID),
            makeNode(id: codexID, kind: .chat, title: "codex", parent: areaID),
            makeNode(id: deputyID, kind: .chat, title: "副把手", parent: areaID, state: .stuck(10),
                     assignment: makeAssignment(title: "修復關聯圖分散與紅框歸屬", stage: .stuck, assignerID: chiefID, assignerName: "codenv"))
        ]
        for (bounds, big) in [(NSRect(x: 0, y: 0, width: 260, height: 320), false), (NSRect(x: 0, y: 0, width: 1000, height: 700), true)] {
            let dump = ChatGraphView.renderDumpForTest(infos: spreadInfos, bounds: bounds, big: big)
            XCTAssertEqual(dump["allNodesVisible"] as? Bool, true)
            XCTAssertEqual((dump["alpha"] as? CGFloat) ?? CGFloat(dump["alpha"] as? Double ?? -1), 0, accuracy: 1e-6)
            XCTAssertLessThan((dump["stepMs"] as? Double) ?? 99, 2.0)
            XCTAssertLessThan((dump["drawMs"] as? Double) ?? 99, 16.0)

            let edges = (dump["edges"] as? [[String: Any]]) ?? []
            let stuckEdge = edges.first { ($0["kind"] as? String) == "assignment" && ($0["stage"] as? String) == "stuck" }
            XCTAssertNotNil(stuckEdge, "應存在 stuck 派工邊")
            if let e = stuckEdge {
                XCTAssertNotNil(e["curved"] as? Bool)
                XCTAssertNotNil(e["controlPoint"] as? [String: Any])
                let clearance = (e["minNonEndpointClearance"] as? Double) ?? -1
                XCTAssertGreaterThanOrEqual(clearance, 10.0, "stuck 派工邊淨間距須 >= 10 pt（實際 \(clearance)）")
                if let pill = e["pillRect"] as? [String: Double],
                   let vp = dump["viewport"] as? [String: Any],
                   let scale = vp["scale"] as? Double,
                   let ox = vp["x"] as? Double,
                   let oy = vp["y"] as? Double,
                   let dumpNodes = dump["nodes"] as? [[String: Any]],
                   let codexDict = dumpNodes.first(where: { ($0["rawTitle"] as? String) == "codex" }),
                   let chiefDict = dumpNodes.first(where: { ($0["rawTitle"] as? String) == "codenv" }),
                   let deputyDict = dumpNodes.first(where: { ($0["rawTitle"] as? String) == "副把手" }),
                   let ctrlDict = e["controlPoint"] as? [String: Double] {
                    func toScr(_ d: [String: Any]) -> CGPoint {
                        CGPoint(x: bounds.midX + ox + (d["fx"] as! Double) * scale,
                                y: bounds.midY + oy + (d["fy"] as! Double) * scale)
                    }
                    let pillCenter = CGPoint(x: pill["x"]! + pill["width"]! / 2, y: pill["y"]! + pill["height"]! / 2)
                    let curve = ChatGraphView.DispatchCurve(
                        from: toScr(chiefDict), to: toScr(deputyDict),
                        control: CGPoint(x: ctrlDict["x"]!, y: ctrlDict["y"]!),
                        curved: (e["curved"] as? Bool) ?? false,
                        minNonEndpointClearance: CGFloat(clearance)
                    )
                    let dCurve = curve.distance(to: pillCenter)
                    let codexScr = toScr(codexDict)
                    let dCodex = hypot(pillCenter.x - codexScr.x, pillCenter.y - codexScr.y)
                    XCTAssertLessThan(dCurve, dCodex, "紅框膠囊中心距派工曲線 (\(dCurve)) 必須小於距 codex (\(dCodex))")
                }
            }
            // 所有已繪出的 labelFrame 彼此不相交
            let dumpNodes = (dump["nodes"] as? [[String: Any]]) ?? []
            let labelRects: [CGRect] = dumpNodes.compactMap { n in
                guard let lf = n["labelFrame"] as? [String: Double] else { return nil }
                return CGRect(x: lf["x"]!, y: lf["y"]!, width: lf["width"]!, height: lf["height"]!)
            }
            for i in 0..<labelRects.count {
                for j in (i + 1)..<labelRects.count {
                    XCTAssertFalse(labelRects[i].intersects(labelRects[j]), "已繪出標籤框相交：\(labelRects[i]) vs \(labelRects[j])")
                }
            }
        }

        // (b) 4 區 30 聊天室 + 3 派工（窄畫布與大畫布皆可視、螢幕圓不重疊、效能達標）
        let c30 = makeUUID(9100)
        var infos30 = [makeNode(id: c30, kind: .center, title: "總指揮", parent: nil)]
        let counts = [8, 8, 7, 7]
        var seq = 1
        for (ai, cnt) in counts.enumerated() {
            let aID = makeUUID(9110 + ai)
            infos30.append(makeNode(id: aID, kind: .area, title: "分區\(ai + 1)", parent: c30))
            for k in 0..<cnt {
                let cid = makeUUID(9200 + seq)
                let assign: GraphAssignment? = (k == 0 && ai < 3)
                    ? makeAssignment(title: "派工任務\(ai + 1)", stage: ai == 0 ? .working : (ai == 1 ? .stuck : .dispatched), assignerID: c30, assignerName: "總指揮")
                    : nil
                infos30.append(makeNode(id: cid, kind: .chat, title: String(format: "工作%02d", seq), parent: aID, state: assign != nil ? .working : .idle, assignment: assign))
                seq += 1
            }
        }
        for (bounds, big) in [(NSRect(x: 0, y: 0, width: 260, height: 320), false), (NSRect(x: 0, y: 0, width: 1000, height: 700), true)] {
            let dump = ChatGraphView.renderDumpForTest(infos: infos30, bounds: bounds, big: big)
            XCTAssertEqual(dump["allNodesVisible"] as? Bool, true)
            XCTAssertLessThan((dump["stepMs"] as? Double) ?? 99, 2.0)
            XCTAssertLessThan((dump["drawMs"] as? Double) ?? 99, 16.0)
            // 螢幕座標兩節點圓互不重疊
            let vp = dump["viewport"] as! [String: Any]
            let scale = vp["scale"] as! Double
            let ns = big ? 1.25 : 1.0
            let dumpNodes = dump["nodes"] as! [[String: Any]]
            for i in 0..<dumpNodes.count {
                for j in (i + 1)..<dumpNodes.count {
                    let a = dumpNodes[i], b = dumpNodes[j]
                    let dx = ((a["fx"] as! Double) - (b["fx"] as! Double)) * scale
                    let dy = ((a["fy"] as! Double) - (b["fy"] as! Double)) * scale
                    let sd = hypot(dx, dy)
                    let raVal = (a["r"] as? Double) ?? Double(a["r"] as? Int ?? 5)
                    let rbVal = (b["r"] as? Double) ?? Double(b["r"] as? Int ?? 5)
                    let ra = max(raVal * scale * ns, (a["kind"] as! String) == "chat" ? 3.0 : 5.0)
                    let rb = max(rbVal * scale * ns, (b["kind"] as! String) == "chat" ? 3.0 : 5.0)
                    XCTAssertGreaterThanOrEqual(sd, ra + rb - 0.1, "螢幕節點圓重疊：\(a["title"] ?? "") vs \(b["title"] ?? "")")
                }
            }
        }

        // (c) C137 相容性：區長派 3 條工作在 F6 畫布全都有畫出短名標籤，且 simulateEdgeHover 沿曲線可命中工作卡
        let chief137 = makeUUID(9500)
        let lead137 = makeUUID(9501)
        let infos137 = [
            makeNode(id: chief137, kind: .center, title: "C137", parent: nil),
            makeNode(id: lead137, kind: .area, title: "測試派工區（區長：測試區長）", parent: chief137, isAreaLead: true),
            makeNode(id: makeUUID(9502), kind: .chat, title: "派工工作一", parent: lead137, state: .working,
                     assignment: makeAssignment(title: "整理派工流程", stage: .dispatched, assignerID: lead137, assignerName: "測試區長")),
            makeNode(id: makeUUID(9503), kind: .chat, title: "派工工作二", parent: lead137, state: .working,
                     assignment: makeAssignment(title: "檢查關聯圖派工標籤碰撞與位置", stage: .working, assignerID: lead137, assignerName: "測試區長")),
            makeNode(id: makeUUID(9504), kind: .chat, title: "卡住工作", parent: lead137, state: .stuck(13),
                     assignment: makeAssignment(title: "修正卡住工作", stage: .stuck, assignerID: lead137, assignerName: "測試區長")),
            makeNode(id: makeUUID(9505), kind: .chat, title: "待驗收工作", parent: lead137),
            makeNode(id: makeUUID(9506), kind: .chat, title: "一般閒置聊天室", parent: lead137)
        ]
        let dump137 = ChatGraphView.renderDumpForTest(infos: infos137, bounds: NSRect(x: 0, y: 0, width: 1000, height: 700), big: true)
        let edges137 = ((dump137["edges"] as? [[String: Any]]) ?? []).filter { ($0["kind"] as? String) == "assignment" }
        XCTAssertEqual(edges137.count, 3)
        for e in edges137 {
            XCTAssertEqual(e["labelDrawn"] as? Bool, true, "C137 派工邊 \(e["to"] ?? "") 短名應可完整畫出")
            XCTAssertEqual(e["curved"] as? Bool, true, "與樹狀線重疊的派工邊應自動彎曲分離")
        }
        // 驗證真實 ChatGraphView.simulateEdgeHover 沿曲線可命中並顯示 hoverCard（viaEdge == true）
        let hoverView = ChatGraphView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        hoverView.big = true
        hoverView.themeOverride = "dark"
        hoverView.apply(GraphSnapshot(sessionID: UUID(), name: "C137", nodes: infos137, signature: 137, layout: .defaults))
        hoverView.simulateEdgeHover(toTitle: "派工工作二")
        let hoverDump = hoverView.dump()
        let hoverCard = hoverDump["hoverCard"] as? [String: Any]
        XCTAssertEqual(hoverCard?["visible"] as? Bool, true, "滑過彎曲派工線中點必須觸發工作卡")
        XCTAssertEqual(hoverCard?["viaEdge"] as? Bool, true, "應透過曲線 hitEdge 命中")
        XCTAssertEqual(hoverCard?["target"] as? String, "派工工作二")

        // (d) 巢狀子區（總指揮 → 區 → 子區 → 聊天室）：維持 0 交叉、外向與最小間距
        let subCenter = makeUUID(9600)
        let topA = makeUUID(9601), topB = makeUUID(9602)
        let subA1 = makeUUID(9603), subA2 = makeUUID(9604)
        var nestedInfos = [
            makeNode(id: subCenter, kind: .center, title: "主指揮", parent: nil),
            makeNode(id: topA, kind: .area, title: "研發區", parent: subCenter),
            makeNode(id: topB, kind: .area, title: "測試區", parent: subCenter),
            makeNode(id: subA1, kind: .area, title: "前端子區", parent: topA),
            makeNode(id: subA2, kind: .area, title: "後端子區", parent: topA)
        ]
        for k in 0..<4 {
            nestedInfos.append(makeNode(id: makeUUID(9610 + k), kind: .chat, title: "前端\(k)", parent: subA1))
            nestedInfos.append(makeNode(id: makeUUID(9620 + k), kind: .chat, title: "後端\(k)", parent: subA2))
            nestedInfos.append(makeNode(id: makeUUID(9630 + k), kind: .chat, title: "測試\(k)", parent: topB))
        }
        let nestedRes = ChatGraphView.computeSpreadLayout(infos: nestedInfos)
        verifyMinimumDistances(infos: nestedInfos, result: nestedRes)
        verifyOutwardNoRollback(infos: nestedInfos, result: nestedRes)
        verifyDisjointTopAreaSectors(infos: nestedInfos, result: nestedRes)
        XCTAssertEqual(countTreeEdgeCrossings(infos: nestedInfos, positions: nestedRes.positions), 0, "含巢狀子區的樹狀邊必須 0 交叉")
    }

    // MARK: - 6. 失敗路徑與舊版 state.json 設定相容升級

    func testFailurePathsAndLegacySettingsUpgrade() throws {
        // (a) 單一總指揮節點：置於 (0, 0)、不除以零、allNodesVisible == true
        let soloID = makeUUID(9801)
        let soloInfos = [makeNode(id: soloID, kind: .center, title: "孤獨總指揮", parent: nil)]
        let soloRes = ChatGraphView.computeSpreadLayout(infos: soloInfos)
        XCTAssertEqual(soloRes.positions[soloID], .zero)
        let soloDump = ChatGraphView.renderDumpForTest(infos: soloInfos, bounds: NSRect(x: 0, y: 0, width: 260, height: 320))
        XCTAssertEqual(soloDump["allNodesVisible"] as? Bool, true)

        // (b) 異常 graphLayout（0、負數、NaN、無窮大）與孤兒／自連／循環 parent 皆不崩潰且座標有限
        let badSettings = GraphLayoutSettings(commanderToArea: 0, areaToSubarea: -50, areaToChat: .nan, repulsion: .infinity)
        let sanitized = badSettings.sanitized()
        XCTAssertGreaterThan(sanitized.commanderToArea, 0)
        XCTAssertGreaterThan(sanitized.areaToSubarea, 0)
        XCTAssertGreaterThan(sanitized.areaToChat, 0)
        XCTAssertGreaterThan(sanitized.repulsion, 0)

        let cID = makeUUID(9810), aID = makeUUID(9811), bID = makeUUID(9812), orphanID = makeUUID(9813), selfID = makeUUID(9814)
        let brokenInfos = [
            makeNode(id: cID, kind: .center, title: "中心", parent: nil),
            makeNode(id: aID, kind: .area, title: "環A", parent: bID),
            makeNode(id: bID, kind: .area, title: "環B", parent: aID),
            makeNode(id: orphanID, kind: .chat, title: "孤兒", parent: makeUUID(99999)),
            makeNode(id: selfID, kind: .chat, title: "自連", parent: selfID)
        ]
        let brokenRes = ChatGraphView.computeSpreadLayout(infos: brokenInfos, settings: badSettings)
        for info in brokenInfos {
            let p = brokenRes.positions[info.id]!
            XCTAssertTrue(p.x.isFinite && p.y.isFinite, "異常拓撲下節點 \(info.title) 座標不得為 NaN／Inf")
        }

        // (c) 舊 state.json 的舊預設 (100,80,55,1700) 自動升級為 nil（跟隨新預設 145,115,85,2800），自訂值保留
        XCTAssertEqual(GraphLayoutSettings.defaults, GraphLayoutSettings(commanderToArea: 145, areaToSubarea: 115, areaToChat: 85, repulsion: 2800))
        let legacyJSON = """
        {"name":"OldChief","windows":[],"graphLayout":{"commanderToArea":100,"areaToSubarea":80,"areaToChat":55,"repulsion":1700}}
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(SessionLayout.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.graphLayout, "舊預設 (100,80,55,1700) 解碼時應自動升級為 nil 以跟隨新預設")

        let customJSON = """
        {"name":"CustomChief","windows":[],"graphLayout":{"commanderToArea":180,"areaToSubarea":120,"areaToChat":90,"repulsion":3200}}
        """.data(using: .utf8)!
        let decodedCustom = try JSONDecoder().decode(SessionLayout.self, from: customJSON)
        XCTAssertEqual(decodedCustom.graphLayout, GraphLayoutSettings(commanderToArea: 180, areaToSubarea: 120, areaToChat: 90, repulsion: 3200),
                       "使用者自訂的 graphLayout 數值必須保留")
    }
}
