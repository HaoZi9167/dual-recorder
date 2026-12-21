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
/// 圆钮圆心恒等于闲置胶囊左端圆角圆心（trailing−150pt），任何状态不移动。
/// 过渡：两枚玻璃常驻不增删，状态切换用同一条 spring 同时驱动胶囊宽度、
/// 圆钮透明度与缩放（锚定圆心）——圆钮从胶囊左端"长"出/缩回，连续不硬切
/// （glassEffectID 形变在本宿主配置下不生效，实测切换生硬）。
/// 命中区：Button 的标签内垫 Color.clear 撑满 frame，使整块玻璃可点；
/// 闲置态圆钮 allowsHitTesting(false)，不挡胶囊左缘点击。
struct RecordControl: View {
    @ObservedObject var model: RecordControlModel

    static let capsuleRed = Color(red: 0.93, green: 0.28, blue: 0.23)

    var body: some View {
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

            // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红；常驻但闲置态隐去。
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
            .padding(.trailing, 106)
            .opacity(model.isRecording ? 1 : 0)
            .scaleEffect(model.isRecording ? 1 : 0.35, anchor: .center)
            .allowsHitTesting(model.isRecording)
        }
        .frame(width: 172, height: 44, alignment: .trailing)
        // 同一条 spring 驱动宽度/透明度/缩放：起录圆钮长出、停止缩回，连续不硬切。
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.isRecording)
        .animation(.easeOut(duration: 0.18), value: model.isPaused)
    }
}