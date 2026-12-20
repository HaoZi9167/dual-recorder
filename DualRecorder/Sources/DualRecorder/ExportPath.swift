import Foundation

/// 导出目录（默认下载文件夹），用户可通过底栏 📁 按钮更改，选择会持久化
enum ExportPath {
    private static let key = "exportDirectory"

    static var directory: URL {
        get {
            if let stored = UserDefaults.standard.url(forKey: key) {
                return stored
            }
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}