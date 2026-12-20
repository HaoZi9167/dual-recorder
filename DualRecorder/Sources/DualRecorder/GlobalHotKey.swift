import AppKit
import Carbon.HIToolbox

/// Carbon 全局快捷键：不要求应用在前台，也不依赖辅助功能权限。
/// InstallEventHandler 只接受无捕获的 C 函数指针，回调用顶层全局函数 + 全局变量实现。
private var globalHotKeyHandler: (() -> Void)?

private func globalHotKeyCallback(_ next: EventHandlerCallRef?,
                                  _ event: EventRef?,
                                  _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    DispatchQueue.main.async { globalHotKeyHandler?() }
    return noErr
}

enum GlobalHotKey {
    private static var ref: EventHotKeyRef?

    static func install(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        globalHotKeyHandler = handler
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), globalHotKeyCallback, 1, &eventType, nil, nil)
        RegisterEventHotKey(keyCode, modifiers,
                            EventHotKeyID(signature: OSType(0x44524B59), id: 1),
                            GetApplicationEventTarget(), 0, &ref)
    }
}