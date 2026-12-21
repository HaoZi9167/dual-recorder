import SwiftUI
import Combine
import AppKit

/// 底栏录制控件状态：由 ControlBar 同步引擎状态，视图只读。
@MainActor
final class RecordControlModel: ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsedText = "●  录制"
    /// 按压目标（"capsule"/"knob"/""）：命中判定在 RecordHostView，
    /// 按压反馈（interactiveSpring 缩放缓动）由 SwiftUI 侧读此状态渲染。
    @Published var pressed = ""
    var onTap: (() -> Void)?
    var onPauseTap: (() -> Void)?
}

/// NSHostingView 子类：实测 SwiftUI Button 在 hosting view 里命中区会缩到
/// 文字/符号附近（contentShape 也救不回来），点击改由本层接管：
/// 按模型状态做区域判定（录制态先判圆钮圆域，再判胶囊矩形），整块玻璃可点。
@MainActor
final class RecordHostView: NSHostingView<RecordControl> {
    weak var model: RecordControlModel?

    /// 返回按下的区域名；不在任何命中区返回 ""。
    private func region(at point: NSPoint) -> String {
        guard let model else { return "" }
        let maxX = bounds.maxX
        if model.isRecording {
            let dx = point.x - (maxX - 128)
            let dy = point.y - bounds.midY
            if dx * dx + dy * dy <= 26 * 26 { return "knob" }
        }
        let w: CGFloat = model.isRecording ? 98 : 150
        if point.x >= maxX - w, point.x <= maxX, point.y >= bounds.minY, point.y <= bounds.maxY {
            return "capsule"
        }
        return ""
    }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        let region = self.region(at: convert(event.locationInWindow, from: nil))
        model.pressed = region
        // 转发给 SwiftUI：.interactive() 玻璃的按压反馈依赖宿主视图收到
        // 完整按下/抬起周期；Button 已移除，super 不会重复触发动作。
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard let model, !model.pressed.isEmpty else { return }
        // 在命中区内松开才算一次点击（拖出去松开取消），与原生控件一致。
        let region = self.region(at: convert(event.locationInWindow, from: nil))
        let target = model.pressed
        model.pressed = ""
        guard region == target else { return }
        if target == "knob" { model.onPauseTap?() } else { model.onTap?() }
        super.mouseUp(with: event)
    }
}

/// 录制胶囊 + 圆形暂停钮（SwiftUI 液态玻璃）：
/// 圆钮与闲置胶囊共用 .glassEffectID，停止录制时圆钮形变融回胶囊；
/// 圆钮圆心恒等于闲置胶囊左端圆角圆心（trailing−150pt），任何状态不移动。
struct RecordControl: View {
    @ObservedObject var model: RecordControlModel
    @Namespace private var morphNS

    static let capsuleRed = Color(red: 0.93, green: 0.28, blue: 0.23)
    static let knobID = "dualrecorder.recordKnob"

    var body: some View {
        // GlassEffectContainer：让圆钮与胶囊作为一组玻璃统一渲染/形变，
        // 间距在容器内由系统处理；两枚玻璃都开 interactive 按压反馈。
        // spacing 0：关闭邻近玻璃自动合并（否则 8pt 间隙会被桥接成 peanut），
        // 但保留 glassEffectID 的形变通道。
        // 点击不走 SwiftUI Button（命中区缺陷），由 RecordHostView 区域判定接管。
        GlassEffectContainer(spacing: 0) {
            ZStack(alignment: .trailing) {
                // 胶囊：右端固定；录制时向左缩短到圆钮右缘 + 8pt 空隙。
                Text(model.elapsedText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: model.isRecording ? 98 : 150, height: 44)
                    .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)).interactive(), in: .capsule)
                // 闲置（含混音进度）时持有形变 ID：停止录制瞬间圆钮形变融回胶囊。
                .modifier(RecordKnobID(active: !model.isRecording, space: morphNS))

                // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红。
                if model.isRecording {
                    Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Self.capsuleRed)
                        .frame(width: 44, height: 44)
                    // 玻璃先包住 44×44（圆盘与符号同心），再用 padding 定位。
                    .glassEffect(.regular.tint(Color.clear).interactive(), in: .circle)
                    .glassEffectID(Self.knobID, in: morphNS)
                    .padding(.trailing, 106)
                }
            }
            .frame(width: 172, height: 44, alignment: .trailing)
            .animation(.easeOut(duration: 0.18), value: model.isRecording)
            .animation(.easeOut(duration: 0.18), value: model.isPaused)
        }
    }
}

/// 条件挂载 .glassEffectID：同一形变 ID 在圆钮与闲置胶囊之间交接。
private struct RecordKnobID: ViewModifier {
    let active: Bool
    let space: Namespace.ID
    func body(content: Content) -> some View {
        if active {
            content.glassEffectID(RecordControl.knobID, in: space)
        } else {
            content
        }
    }
}
