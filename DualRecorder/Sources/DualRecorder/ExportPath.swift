import Foundation

/// 导出目录（默认下载文件夹），用户可通过底栏 📁 按钮更改，选择会持久化
enum ExportPath {
    private static let key = "exportDirectory"

    static var directory: URL {
        get {
            // 兼容历史脏数据：曾以字符串 "~" 前缀存过相对路径，统一展开成绝对路径。
            let raw = UserDefaults.standard.url(forKey: key)
                ?? UserDefaults.standard.string(forKey: key).flatMap { URL(string: $0) }
            if let raw {
                let expanded = (raw.path as NSString).expandingTildeInPath
                let absolute = (expanded as NSString).isAbsolutePath
                    ? expanded
                    : NSHomeDirectory() + "/" + expanded
                return URL(fileURLWithPath: absolute, isDirectory: true)
            }
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
        }
        set {
            let absolute = URL(fileURLWithPath: (newValue.path as NSString).expandingTildeInPath, isDirectory: true)
            UserDefaults.standard.set(absolute, forKey: key)
            NSLog("ExportPath.directory set to: %@", absolute.path)
        }
    }
}