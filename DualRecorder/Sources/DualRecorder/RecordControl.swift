import SwiftUI
import Combine

/// 底栏录制控件状态：由 ControlBar 同步引擎状态，视图只读。
@MainActor
final class RecordControlModel: ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsedText = "●  录制"
    var onTap: (() -> Void)?
    var onPauseTap: (() -> Void)?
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
        ZStack(alignment: .trailing) {
            // 胶囊：右端固定；录制时向左缩短到圆钮右缘 + 8pt 空隙。
            Button(action: { model.onTap?() }) {
                Text(model.elapsedText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: model.isRecording ? 98 : 150, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)), in: .capsule)
            // 闲置（含混音进度）时持有形变 ID：停止录制瞬间圆钮形变融回胶囊。
            .modifier(RecordKnobID(active: !model.isRecording, space: morphNS))

            // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红。
            if model.isRecording {
                Button(action: { model.onPauseTap?() }) {
                    Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Self.capsuleRed)
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                // 玻璃先包住 44×44 按钮（圆盘与符号同心），再用 padding 定位。
                .glassEffect(.regular.tint(Color.clear), in: .circle)
                .glassEffectID(Self.knobID, in: morphNS)
                .padding(.trailing, 106)
            }
        }
        .frame(width: 172, height: 44, alignment: .trailing)
        .animation(.easeOut(duration: 0.18), value: model.isRecording)
        .animation(.easeOut(duration: 0.18), value: model.isPaused)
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
