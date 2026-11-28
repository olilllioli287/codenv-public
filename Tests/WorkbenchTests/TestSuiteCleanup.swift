import Foundation

/// 測試用 suite 收尾：removePersistentDomain 之後 plist 空檔仍會留在 ~/Library/Preferences，這裡一併刪掉（只刪自己建立的 suite）。
func removeTestSuiteFile(_ suite: String) {
    UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/\(suite).plist")
    try? FileManager.default.removeItem(at: url)
}
