import XCTest
@testable import Workbench

final class EffortArgTests: XCTestCase {
    func testNormalizeEffortAcceptsAllFiveLevels() {
        for e in ["low", "medium", "high", "xhigh", "max", " XHigh ", "MAX"] {
            XCTAssertNotNil(Store.normalizeEffort(e).value, e)
        }
        XCTAssertEqual(Store.normalizeEffort(" XHigh ").value, "xhigh")
    }

    func testNormalizeEffortRejectsUnknown() {
        for e in ["", "ultra", "extreme", "mid"] {
            XCTAssertNil(Store.normalizeEffort(e).value, e)
        }
        XCTAssertEqual(Store.normalizeEffort("ultra").error, "--effort 只接受 low、medium、high、xhigh、max")
    }
}
