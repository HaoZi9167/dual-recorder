import AppKit
import CoreMediaIO

final class AppDelegate: NSObject, NSApplicationDelegate {
    var windowController: MainWindowController? { mainWindowController }
    var mainWindowController: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        enableScreenCaptureDevices()
        let wc = MainWindowController()
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        mainWindowController = wc
        NSApp.activate(ignoringOtherApps: true)
    }

    /// QuickRecorder 同款初始化：向 CoreMediaIO 声明本进程需要看到
    /// screen capture 类采集设备（含 USB iOS 设备的 AVFoundation muxed 源）。
    /// 必须在任何 AVCaptureDevice.DiscoverySession / ScreenCaptureKit 之前设置。
    private func enableScreenCaptureDevices() {
        var allow: UInt32 = 1
        var prop = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil,
                                                UInt32(MemoryLayout<UInt32>.size), &allow)
        NSLog("DualRecorder: CMIO allowScreenCaptureDevices -> %d", status)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    /// 退出守卫：录制中拦 ⌘Q / 退出菜单，先停录保住文件。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let wc = mainWindowController, wc.engineIsRecording {
            let alert = NSAlert()
            alert.messageText = "正在录制中"
            alert.informativeText = "退出会先停止录制并整理文件，已录部分会保留。"
            alert.addButton(withTitle: "停止录制并退出")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                wc.requestTerminateAfterRecording()
            }
            return .terminateCancel
        }
        return .terminateNow
    }

    /// 兜底：任何退出路径都同步写完进行中的文件。
    func applicationWillTerminate(_ notification: Notification) {
        mainWindowController?.syncFinishRecordingNow()
    }
}
