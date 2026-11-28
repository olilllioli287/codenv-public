import Foundation
import XCTest
@testable import Workbench

final class StoreOpGuardTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testStoreOpRequiresValidIsolatedStateDir() throws {
        let root = try makeTempDir("storeop-guard")
        let fakeFormal = root.appendingPathComponent("formal/AI 工作台", isDirectory: true)
        let isolated = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeFormal, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)

        let symToFormal = root.appendingPathComponent("sym-formal")
        try FileManager.default.createSymbolicLink(at: symToFormal, withDestinationURL: fakeFormal)
        let symToIso = root.appendingPathComponent("sym-iso")
        try FileManager.default.createSymbolicLink(at: symToIso, withDestinationURL: isolated)

        // 1. 沒帶 --state-dir 的 --store-op 必拒絕
        let missing = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--store-op", "0.1:archive:0:1"],
            formalSupportDir: fakeFormal
        )
        if case .rejected = missing {} else { XCTFail("沒帶 --state-dir 使用 --store-op 必須拒絕") }

        // 2. --store-op= 寫法缺 --state-dir 亦必拒絕
        let eqMissing = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--store-op=0.1:archive:0:1"],
            formalSupportDir: fakeFormal
        )
        if case .rejected = eqMissing {} else { XCTFail("--store-op= 沒帶 --state-dir 必須拒絕") }

        // 3. 無效 --state-dir（缺值、空字串、全空白、'-' 開頭、--state-dir=、symlink、指向正式目錄／子目錄／.. 穿越／混帶多個）皆必拒絕
        let invalidArgLists: [[String]] = [
            ["codenv", "--state-dir", "--store-op", "0.1:archive:0:1"],
            ["codenv", "--store-op", "0.1:archive:0:1", "--state-dir"],
            ["codenv", "--state-dir", "", "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", "   ", "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", "-bad", "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir=\(isolated.path)", "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", fakeFormal.path, "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", fakeFormal.appendingPathComponent("sub").path, "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", root.appendingPathComponent("state/../formal/AI 工作台").path, "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", symToFormal.path, "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", symToIso.path, "--store-op", "0.1:archive:0:1"],
            ["codenv", "--state-dir", isolated.path, "--state-dir", fakeFormal.path, "--store-op", "0.1:archive:0:1"],
        ]
        for args in invalidArgLists {
            let res = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fakeFormal)
            if case .rejected = res {} else {
                XCTFail("應拒絕非法啟動參數：\(args)")
            }
            XCTAssertFalse(
                AppDelegate.isolatedTestRun(args, "測試", formalSupportDir: fakeFormal),
                "isolatedTestRun 必須同步拒絕非法 --state-dir：\(args)"
            )
        }

        // 4. 一般正常啟動（無 --store-op、無 --state-dir）必須放行
        let normal = TestHarnessStateDirGuard.validateLaunchArguments(["codenv"], formalSupportDir: fakeFormal)
        if case .allowed(let dir) = normal {
            XCTAssertNil(dir)
        } else {
            XCTFail("一般正常啟動應放行：\(normal)")
        }

        // 5. 合法隔離 --state-dir 搭配 --store-op 必須放行
        let validArgs = ["codenv", "--state-dir", isolated.path, "--store-op", "0.5:select-session:Demo"]
        let validRes = TestHarnessStateDirGuard.validateLaunchArguments(validArgs, formalSupportDir: fakeFormal)
        if case .allowed(let dir) = validRes {
            XCTAssertEqual(dir?.standardizedFileURL.path, isolated.standardizedFileURL.path)
        } else {
            XCTFail("合法隔離 --state-dir 搭配 --store-op 應放行：\(validRes)")
        }
        XCTAssertTrue(AppDelegate.isolatedTestRun(validArgs, "測試", formalSupportDir: fakeFormal))
    }
}
