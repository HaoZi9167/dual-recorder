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
        // 状态切换时视图真正增删（而非同视图改宽度）：glassEffectID 的形变
        // 只发生在「旧带 ID 视图消失 + 新带 ID 视图出现」的同一事务里——
        // 起录：闲置胶囊(带ID) 形变成 圆钮(带ID)，计时胶囊以材质过渡浮现；
        // 停止：反向，圆钮形变融回闲置胶囊。
        GlassEffectContainer(spacing: 0) {
            ZStack(alignment: .trailing) {
                if !model.isRecording {
                    // 闲置胶囊：右端固定 150pt；持有形变 ID 作为形变端点。
                    Button(action: { model.onTap?() }) {
                        ZStack {
                            Color.clear
                            Text(model.elapsedText)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .frame(width: 150, height: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)).interactive(), in: .capsule)
                    .glassEffectID(Self.knobID, in: morphNS)
                } else {
                    // 计时胶囊：无 ID（形变端点让给圆钮），以玻璃材质过渡浮现/消隐。
                    Button(action: { model.onTap?() }) {
                        ZStack {
                            Color.clear
                            Text(model.elapsedText)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .frame(width: 98, height: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)).interactive(), in: .capsule)
                    .glassEffectTransition(.materialize)
                    // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红；持有形变 ID。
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
            // 状态切换用 spring：形变/材质过渡都有流畅的回弹曲线。
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: model.isRecording)
            .animation(.easeOut(duration: 0.18), value: model.isPaused)
        }
    }
}
