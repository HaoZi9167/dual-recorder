import AppKit

/// 自定义「关于」窗口：图标、名称、版本，以及检查更新按钮。
/// 检查更新走 GitHub Releases API（仓库为公开仓库，无需认证）。
final class AboutWindowController: NSWindowController {
    static var shared: AboutWindowController?

    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let updateButton = NSButton(title: "检查更新", target: nil, action: nil)

    convenience init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 320),
                           styleMask: [.titled, .closable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.title = "关于 Dual Recorder"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.isReleasedWhenClosed = false
        win.center()
        self.init(window: win)
        buildUI()
    }

    private func buildUI() {
        guard let window, let content = window.contentView else { return }
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(icon)

        let name = NSTextField(labelWithString: "Dual Recorder")
        name.font = .systemFont(ofSize: 17, weight: .semibold)
        name.alignment = .center
        name.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(name)

        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let version = NSTextField(labelWithString: "版本 \(shortVersion)（\(build)）")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        version.alignment = .center
        version.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(version)

        // 开源标准声明（GPLv3），点击跳转仓库 LICENSE
        let license = NSButton()
        license.isBordered = false
        license.attributedTitle = NSAttributedString(
            string: "开源许可：GNU AGPL v3.0（或更高版本）",
            attributes: [.foregroundColor: NSColor.linkColor,
                         .font: NSFont.systemFont(ofSize: 12)])
        license.target = self
        license.action = #selector(openLicense)
        license.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(license)

        updateButton.target = self
        updateButton.action = #selector(checkUpdates)
        updateButton.bezelStyle = .rounded
        updateButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(updateButton)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 3
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            icon.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 44),
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalToConstant: 96),

            name.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            name.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 14),

            version.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            version.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 4),

            license.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            license.topAnchor.constraint(equalTo: version.bottomAnchor, constant: 4),

            updateButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            updateButton.topAnchor.constraint(equalTo: license.bottomAnchor, constant: 14),

            statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusLabel.topAnchor.constraint(equalTo: updateButton.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])
    }

    @objc private func checkUpdates() {
        statusLabel.stringValue = "正在检查…（GitHub Releases）"
        updateButton.isEnabled = false
        let repo = "HaoZi9167/dual-recorder"
        let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                self.updateButton.isEnabled = true
                guard error == nil, let data else {
                    self.statusLabel.stringValue = "检查失败：\(error?.localizedDescription ?? "网络错误")"
                    return
                }
                guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    self.statusLabel.stringValue = "检查失败：响应解析错误"
                    return
                }
                guard let tag = obj["tag_name"] as? String else {
                    // 仓库还没有任何 Release（API 返回 404 Not Found）
                    self.statusLabel.stringValue = "GitHub 上还没有发布 Release，暂无可检查的版本"
                    return
                }
                let latest = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
                if Self.isNewer(latest, than: current) {
                    self.statusLabel.stringValue = "发现新版本 \(latest)（当前 \(current)）"
                    let alert = NSAlert()
                    alert.messageText = "发现新版本 \(latest)"
                    alert.informativeText = "当前版本 \(current)。要前往 GitHub Releases 下载吗？"
                    alert.addButton(withTitle: "打开下载页")
                    alert.addButton(withTitle: "好")
                    if alert.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(URL(string: "https://github.com/\(repo)/releases/latest")!)
                    }
                } else {
                    self.statusLabel.stringValue = "已是最新版本 \(current)"
                }
            }
        }.resume()
    }

    @objc private func openLicense() {
        NSWorkspace.shared.open(URL(string: "https://github.com/HaoZi9167/dual-recorder/blob/main/LICENSE")!)
    }

    /// 逐段数字比较版本号（忽略非数字后缀），newer > current 返回 true。
    static func isNewer(_ newer: String, than current: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(whereSeparator: { !($0.isNumber) }).compactMap { Int($0) }
        }
        let a = parts(newer), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
