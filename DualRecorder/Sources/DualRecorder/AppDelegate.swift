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
}
