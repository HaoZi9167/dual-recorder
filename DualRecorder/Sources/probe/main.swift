import AVFoundation
import ScreenCaptureKit
import CoreGraphics

@main
struct Probe {
    static func main() async {
        print("=== 显示器 (SCShareableContent) ===")
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            for d in content.displays {
                print("  displayID=\(d.displayID) \(d.width)x\(d.height)\(d.displayID == mainID ? "  [主屏]" : "")")
            }
            print("=== 窗口（前 25 个）===")
            for w in content.windows.prefix(25) {
                let app = w.owningApplication?.applicationName ?? "?"
                print("  [\(app)] \(w.title ?? "(无标题)")  \(Int(w.frame.width))x\(Int(w.frame.height))")
            }
        } catch {
            print("  枚举失败: \(error)")
        }

        print("=== 摄像头 ===")
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        for d in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices {
            print("  [\(d.deviceType.rawValue)] \(d.localizedName)")
        }
        print("=== 麦克风 ===")
        for d in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices {
            print("  [\(d.deviceType.rawValue)] \(d.localizedName)")
        }
    }
}
