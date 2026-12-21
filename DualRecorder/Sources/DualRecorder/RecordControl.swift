import SwiftUI
import Combine

/// 底栏录制控件状态：由 ControlBar 同步引擎状态，视图只读。
@MainActor
final class RecordControlModel: ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsedText = "●  录制"
    /// 按压目标（"capsule"/"knob"/""）：命中层同步，视觉层读它做按压缩放反馈。
    @Published var pressed = ""
    var onTap: (() -> Void)?
    var onPauseTap: (() -> Void)?
}

/// 录制胶囊 + 圆形暂停钮（SwiftUI 液态玻璃）。
/// 视觉层与命中层彻底分离（外部排查结论）：
/// - 视觉层：GlassEffectContainer 内纯玻璃视图 + 共享 glassEffectID 形变，
///   整层 .allowsHitTesting(false)——形变残影/玻璃层再也吃不到事件；
/// - 命中层：固定几何 Color.clear + contentShape + onTapGesture 永远在最上层，
///   命中区由几何决定，与玻璃形变状态完全解耦；
///   圆钮手势写在 padding 之前（否则命中范围被 padding 撑成 150×44 吃掉胶囊）。
/// 圆钮圆心恒等于闲置胶囊左端圆角圆心（trailing−150pt），任何状态不移动。
struct RecordControl: View {
    @ObservedObject var model: RecordControlModel
    @Namespace private var morphNS

    static let capsuleRed = Color(red: 0.93, green: 0.28, blue: 0.23)
    static let knobID = "dualrecorder.recordKnob"

    private var rec: Bool { model.isRecording }

    var body: some View {
        ZStack(alignment: .trailing) {
            // ── ① 纯视觉层：只负责玻璃与形变，永不接收事件。
            GlassEffectContainer(spacing: 8) {
                ZStack(alignment: .trailing) {
                    if rec {
                        // 计时胶囊：无 ID（形变端点让给圆钮），材质淡入淡出。
                        Text(model.elapsedText)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 98, height: 44)
                            .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)), in: .capsule)
                            .scaleEffect(model.pressed == "capsule" ? 0.94 : 1)
                            .transition(.opacity)

                        // 圆形暂停钮：系统玻璃默认底色，符号用胶囊同红；持有形变 ID。
                        Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Self.capsuleRed)
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular.tint(Color.clear), in: .circle)
                            .scaleEffect(model.pressed == "knob" ? 0.9 : 1)
                            .glassEffectID(Self.knobID, in: morphNS)
                            .padding(.trailing, 106)
                    } else {
                        // 闲置胶囊：持有形变 ID 作为形变端点。
                        Text(model.elapsedText)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 150, height: 44)
                            .glassEffect(.regular.tint(Self.capsuleRed.opacity(0.85)), in: .capsule)
                            .scaleEffect(model.pressed == "capsule" ? 0.94 : 1)
                            .glassEffectID(Self.knobID, in: morphNS)
                    }
                }
                .frame(width: 172, height: 44, alignment: .trailing)
            }
            .frame(width: 172, height: 44, alignment: .trailing)
            .allowsHitTesting(false)   // ★ 玻璃/形变/残影永不接收事件

            // ── ② 命中层：固定几何，永远存在、永远在最上层。
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .onTapGesture { model.onPauseTap?() }   // 手势在 padding 之前
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in if model.pressed != "knob" { model.pressed = "knob" } }
                            .onEnded { _ in model.pressed = "" }
                    )
                    .padding(.trailing, 106)
                    .allowsHitTesting(rec)

                Color.clear
                    .frame(width: rec ? 98 : 150, height: 44)
                    .contentShape(Capsule())
                    .onTapGesture { model.onTap?() }
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in if model.pressed != "capsule" { model.pressed = "capsule" } }
                            .onEnded { _ in model.pressed = "" }
                    )
            }
            .frame(width: 172, height: 44, alignment: .trailing)
        }
        .frame(width: 172, height: 44, alignment: .trailing)
        // 形变事务曲线：spring 注入 rec 增删。
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: rec)
        .animation(.interactiveSpring(), value: model.pressed)
        .animation(.easeOut(duration: 0.18), value: model.isPaused)
    }
}