import XCTest
@testable import Workbench

/// 閒置回收（releaseBackgroundIdle）的候選名單：總指揮與區長不收，一般成員照舊。
final class ChiefIdleReleaseTests: XCTestCase {
    func testChiefsAreNeverIdleReleaseCandidatesButMembersStay() {
        let commander = UUID(), areaLead = UUID(), member = UUID(), member2 = UUID()
        let sessions = [
            SessionLayout(name: "總指揮", windows: [], groups: [UUID()], chief: commander),
            SessionLayout(name: "區A", windows: [], groups: [UUID()], chief: areaLead),
            SessionLayout(name: "沒有 chief", windows: [], groups: [UUID()], chief: nil),
        ]
        let kept = Workspace.excludingChiefs([commander, areaLead, member, member2], sessions: sessions)
        XCTAssertEqual(kept, [member, member2], "總指揮與區長不能被閒置計時收掉，一般成員照舊會被收")
        XCTAssertEqual(Workspace.excludingChiefs([member], sessions: []), [member])
    }
}
