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
/// 命中区：Button 的标签内垫 Color.clear 撑满 frame，使整块玻璃可点
/// （实测裸 Text/Image 标签的命中区会缩到文字/符号附近）；
/// 按压反馈由 Button 按压状态 + .interactive() 玻璃提供。
struct RecordControl: View {
    @ObservedObject var model: RecordControlModel
    @Namespace private var morphNS

    static let capsuleRed = Color(red: 0.93, green: 0.28, blue: 0.23)
    static let knobID = "dualrecorder.recordKnob"

    var body: some View {
        // GlassEffectContainer：让圆钮与胶囊作为一组玻璃统一渲染/形变。
        // spacing 0：关闭邻近玻璃自动合并（否则 8pt 间隙会被桥接成 peanut），
        // 但保留 glassEffectID 的形变通道。
        GlassEffectContainer(spacing: 0) {
            ZStack(alignment: .trailing) {
                // 胶囊：右端固定；录制时向左缩短到圆钮右缘 + 8pt 空隙。
                Button(action: { model.onTap?() }) {
                    ZStack {
                        Color.clear
                        Text(model.elapsedText)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(width: model.isRecording ? 98 : 150, height: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)).interactive(), in: .capsule)
                // 闲置（含混音进度）时持有形变 ID：停止录制瞬间圆钮形变融回胶囊。
                .modifier(RecordKnobID(active: !model.isRecording, space: morphNS))

                // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红。
                if model.isRecording {
                    Button(action: { model.onPauseTap?() }) {
                        ZStack {
                            Color.clear
                            Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Self.capsuleRed)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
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