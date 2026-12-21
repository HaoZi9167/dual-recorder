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

/// 【实验版】glassEffectID 形变排查用：闲置胶囊与圆钮同处 GlassEffectContainer(spacing: 0)
/// 且共享 glassEffectID；状态切换为视图真增删（if/else），事务由本地镜像 rec +
/// withAnimation(spring) 注入；计时胶囊无 ID、.transition(.opacity)。
/// 已知症状（macOS 27 + NSHostingView 宿主）：形变事务后宿主渲染冻结，
/// 胶囊不渲染只剩圆钮残影、胶囊点击失效；与 .interactive() 无关（有无均复现）。
struct RecordControl: View {
    @ObservedObject var model: RecordControlModel
    @State private var rec = false
    @Namespace private var morphNS

    static let capsuleRed = Color(red: 0.93, green: 0.28, blue: 0.23)
    static let knobID = "dualrecorder.recordKnob"

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            ZStack(alignment: .trailing) {
                if rec {
                    // 计时胶囊：无 ID（形变端点让给圆钮）。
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
                    .transition(.opacity)

                    // 圆形暂停钮：持有形变 ID。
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
                    .glassEffect(.regular.tint(Color.clear).interactive(), in: .circle)
                    .glassEffectID(Self.knobID, in: morphNS)
                    .padding(.trailing, 106)
                } else {
                    // 闲置胶囊：持有形变 ID 作为形变端点。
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
                }
            }
            .frame(width: 172, height: 44, alignment: .trailing)
            .animation(.easeOut(duration: 0.18), value: model.isPaused)
        }
        .frame(width: 172, height: 44, alignment: .trailing)
        .onChange(of: model.isRecording) { _, newValue in
            // 把 spring 注入视图增删事务：glassEffectID 形变据此流动。
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                rec = newValue
            }
        }
        .onAppear { rec = model.isRecording }
    }
}