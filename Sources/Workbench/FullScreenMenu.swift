import AppKit

/// 「顯示方式」選單裡的「進入全螢幕」（⌃ ⌘ F）。抽成獨立檔，單元測試可以直接檢查標題、快捷鍵與 action。
/// action 是系統的 NSWindow.toggleFullScreen(_:)；主視窗要有 .fullScreenPrimary（MainWindow.swift）才進得去全螢幕。
enum FullScreenMenu {
    static func makeItem() -> NSMenuItem {
        let item = NSMenuItem(title: L("進入全螢幕"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        item.keyEquivalentModifierMask = [.command, .control]
        return item
    }
}
