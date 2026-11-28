import Foundation
import XCTest
@testable import Workbench

final class CodeLabRefTypingTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codelab-ref-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testSameCanonicalFileWithSymlink() throws {
        let dir = try makeTempDir()
        let realFile = dir.appendingPathComponent("sort.cpp")
        try "int main() {}\n".write(to: realFile, atomically: true, encoding: .utf8)
        let linkFile = dir.appendingPathComponent("alias.cpp")
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        let otherFile = dir.appendingPathComponent("other.cpp")
        try "int x = 1;\n".write(to: otherFile, atomically: true, encoding: .utf8)

        XCTAssertTrue(CodeLabView.isSameCanonicalFile(realFile.path, linkFile.path))
        XCTAssertTrue(CodeLabView.isSameCanonicalFile(realFile.path, dir.appendingPathComponent("./sort.cpp").path))
        XCTAssertFalse(CodeLabView.isSameCanonicalFile(realFile.path, otherFile.path))
    }

    func testValidateRefFileChecksAllGuards() throws {
        let dir = try makeTempDir()
        let curFile = dir.appendingPathComponent("work.cpp")
        let refFile = dir.appendingPathComponent("ref.cpp")
        let linkToCur = dir.appendingPathComponent("work-link.cpp")
        let binFile = dir.appendingPathComponent("bad.bin")
        let bigFile = dir.appendingPathComponent("huge.txt")
        let missingFile = dir.appendingPathComponent("missing.cpp")

        try "int main() { return 0; }\n".write(to: curFile, atomically: true, encoding: .utf8)
        try "// 範本\nint main() { return 0; }\n".write(to: refFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: linkToCur, withDestinationURL: curFile)
        // 含非法 UTF-8 與非法 Big5 byte 序列（0x80 0xFF 0xFE 0x00）
        try Data([0x80, 0xFF, 0xFE, 0x81, 0x00, 0xFF]).write(to: binFile)
        try Data(repeating: 0x61, count: Int(CodeLabView.maxOpenBytes) + 1).write(to: bigFile)

        // 右邊沒開檔
        XCTAssertEqual(try? CodeLabView.validateRefFile(at: refFile.path, currentFile: nil).get().text, nil)
        if case .failure(let err) = CodeLabView.validateRefFile(at: refFile.path, currentFile: nil) {
            XCTAssertEqual(err, .noCurrentFile)
        } else { XCTFail("expected noCurrentFile") }

        // 與右邊同檔（含 symlink）
        if case .failure(let err) = CodeLabView.validateRefFile(at: curFile.path, currentFile: curFile.path) {
            XCTAssertEqual(err, .sameAsCurrentFile)
        } else { XCTFail("expected sameAsCurrentFile") }
        if case .failure(let err) = CodeLabView.validateRefFile(at: linkToCur.path, currentFile: curFile.path) {
            XCTAssertEqual(err, .sameAsCurrentFile)
        } else { XCTFail("expected sameAsCurrentFile for symlink") }

        // 不存在
        if case .failure(let err) = CodeLabView.validateRefFile(at: missingFile.path, currentFile: curFile.path) {
            XCTAssertEqual(err, .notFound)
        } else { XCTFail("expected notFound") }

        // 超過 2 MB
        if case .failure(let err) = CodeLabView.validateRefFile(at: bigFile.path, currentFile: curFile.path) {
            XCTAssertEqual(err, .tooLarge(CodeLabView.maxOpenBytes + 1))
        } else { XCTFail("expected tooLarge") }

        // 二進位／無法解碼
        if case .failure(let err) = CodeLabView.validateRefFile(at: binFile.path, currentFile: curFile.path) {
            XCTAssertEqual(err, .unreadableEncoding)
        } else { XCTFail("expected unreadableEncoding") }

        // 正常 UTF-8 檔
        let ok = try CodeLabView.validateRefFile(at: refFile.path, currentFile: curFile.path).get()
        XCTAssertEqual(ok.big5, false)
        XCTAssertTrue(ok.text.contains("// 範本"))
    }

    func testValidateRefClipboardText() {
        if case .failure(let err) = CodeLabView.validateRefClipboardText(nil) {
            XCTAssertEqual(err, .emptyClipboard)
        } else { XCTFail("expected emptyClipboard for nil") }

        if case .failure(let err) = CodeLabView.validateRefClipboardText("") {
            XCTAssertEqual(err, .emptyClipboard)
        } else { XCTFail("expected emptyClipboard for empty") }

        let huge = String(repeating: "a", count: Int(CodeLabView.maxOpenBytes) + 1)
        if case .failure(let err) = CodeLabView.validateRefClipboardText(huge) {
            XCTAssertEqual(err, .tooLarge(CodeLabView.maxOpenBytes + 1))
        } else { XCTFail("expected tooLarge for >2MB clipboard") }

        let ok = try? CodeLabView.validateRefClipboardText("int a = 1;").get()
        XCTAssertEqual(ok, "int a = 1;")
    }
}
