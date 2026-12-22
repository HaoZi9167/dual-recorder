# Dual Recorder 修复进度备忘（响应豆包评审，2026-12-21）

> 本文件是跨轮次记忆锚点：已提交的历史、本轮已写的代码、当前编译错误、剩余待办。
> 项目：`/Users/lorizone/Documents/Dual Recorder`，仓库 `HaoZi9167/dual-recorder`（main，SSH）。

## 一、背景

用户转来 4 个豆包评审链接，要求「提出的问题都很有用，试着解决」：

1. `thread/xqhgw2M6sxkt7dn5O`：7 个静态审查问题（P0 退出守卫 / P0 无源可录 / P1 摄像头 720p / P1 签名 TCC / P1 麦克风权限 / P2 双音轨分享丢声 / P3 死代码+springStep 发散）。
2. `thread/xaQEkNx3cMTcaJyFq`：修改需求清单（5 硬伤 + 6 傻瓜化 + 可选加分 + 红线：不增加录制前决策）。
3. `thread/xazOXCk2V5ofW1bze`：**音频架构定论**——实时混音不可取（AVCapture 与 ScreenCaptureKit 时钟漂移→咔哒），改为**录后离线混音**；成品永远单音轨 mp4 48k 立体声；mic 0dB / 其他轨 -8dB；防削顶；混音失败把原始双轨文件移进输出目录并告知；不弹模态进度（控制条一行进度）；`captureSystemAudio` 默认 true；不要例外开关。
4. `thread/xbccwQ3Kvbm20jEbX`：两个小尾巴确认（删 CameraCapturer.swift 死代码并把 `.high` 搬进 Engine；springStep 加 clamp）。

## 二、历史已提交已推送（release 到 v1.2）

| 提交 | 内容 |
| --- | --- |
| `a050d3a` | 拖拽修复 + 关于窗口 |
| `d3efebb` | 录制慢放修复（挂钟 pts + renderTick 节流）+ v1.1 |
| `5ccc6e1` | README |
| `ec86dae` | 录制中分辨率变化 letterbox 不拉伸 |
| `007d6ee` | 状态栏 + ⌥⌘R 全局热键（后被重构） |
| `aa704f3` | 状态栏改为主菜单栏五个顶级菜单（输入源/摄像头/音频输入/布局/输出设置） |
| `d96e94d` | 补菜单分组小标题 |
| `1926c23` | 版本 1.2 + README 版本记录 |

Release：v1.0 / v1.1 / v1.2 已发布（含 zip）。当前 /Applications 装的是 v1.2（**不含本轮改动**）。

## 三、本轮已写代码（工作区未提交，等编译通过）

- **AudioMixdown.swift（新）**：录后离线混音。AVAssetReader 读各音轨按 pts 对齐到 1 秒窗口叠加；增益按声道数判定（1ch=mic 0dB，2ch=sys/muxed -8dB）；整窗峰值 >0.99 按比例压回；视频 passthrough 不重编码；输出 mp4 单音轨 48k AAC。`rawPCM` 为 internal 供 Engine 电平淡复用。
- **Engine.swift**：`captureSystemAudio = true`；`sessionPreset = .high`；选麦时 `requestAccess(.audio)` + 拒绝弹提示；`applyDefaultsOnce`（首次扫描默认主屏+内置摄像头+内置麦克风）；`preflight()`（无源/无首帧/3 秒无新帧/硬盘<20 分钟 → 阻断人话；麦克风无声 → 警告）；`writerStarted` 首帧到达才 `startWriting`；暂停/分段（`togglePause`/`rotateSegment`/`closeSegment`/`openNextSegment`，30 分钟自动分段定时器）；录制写**临时目录中间 mov**，`finalOutputURL` 记最终 mp4 名，`lastStopIsFinal` 区分分段/最终；`onMicLevel`（每 3 缓冲算 RMS）、`onCameraPreview`（0.2s 节流 CGImage）；`syncFinishRecordingIfActive`。
- **Recorder.swift**：`finish` 守卫 `writer.status != .writing` 时直接收尾不产坏文件；新增 `syncFinish(timeout:)` 退出兜底。
- **AppDelegate.swift**：`applicationShouldTerminate` 录制中拦截（停止录制并退出/取消）；`applicationWillTerminate` 调 syncFinish。
- **MainWindowController.swift**：`windowShouldClose` 录制中拦截；`pendingTerminate`/`pendingCloseAfterRecord` 在混音成功后消费；`handleFinished` 改为离线混音编排（进度→控制条、成功删临时+访达选中+通知、失败把临时 mov 移进输出目录+「音频未合并」通知）；`onCaptureError` 录制中先 stopRecording 保住已录部分；应用菜单加「暂停录制/继续录制」；`defaultOutputURL` 改 `.mp4`。
- **ControlBar.swift**：`toggleRecording` 先跑 preflight 阻断；无源时录制胶囊置灰；新增摄像头缩略图 `camThumb`、电平表 `LevelMeterView`、暂停按钮 `pauseButton`、混音进度 `mixLabel`；`syncSelectionTitles` 同步下拉标题（默认源自动选中后标题不空）；`setPaused/setMicLevel/setCameraThumb/setMixProgress`。
- **Models.swift**：`springStep` 速度限幅 ±1e4；`LayoutMode` 加分组 `section`（`.pip` = pip+cameraFull，`.split` = splitLR+splitTB，声明顺序改为 pip、cameraFull、splitLR、splitTB 使分组连续）；新增 `VideoCodec`（默认 `.h265`）与 `OutputSettingStore.codec` 持久化。
- **布局菜单分组 + 录制中组内切换（用户 12-21 追加需求）**：菜单栏「布局」与底栏布局下拉都加分组小标题「画中画」「分屏」；录制中**同组内**两种布局可切换（`it.isEnabled = !recording || mode.section == engine.layout.section`），跨组锁死；底栏 `layoutPopup` 改为 `rebuildLayoutMenu()` 动态构建（含小标题、勾选、组内启用规则），`setMenusEnabled` 不再整体禁用它。
- **H.265 默认编码（用户 12-21 追加需求）**：`Recorder.init` 加 `codec: VideoCodec = .h265` 参数，HEVC 用 `AVVideoCodecType.hevc` + 减半码率（`w*h*2.5`，下限 4Mbps）、不写 H.264 profile；H.264 分支保留原 profile。菜单入口：菜单栏「输出设置 → 视频编码」分组 + 底栏输出下拉「视频编码」分组，默认勾选 H.265；录制中禁用（编码器在 startWriting 时已定）。动作统一走 `ControlBar.statusPickCodec`。
- **删除** `CameraCapturer.swift`（124 行死代码，`.high` 已搬进 Engine）。

## 四、编译问题（已全部修掉，2026-12-21 构建通过）

修过的坑（留档防重犯）：

1. `NSApplication.TerminateReply` 的 case 是 `.terminateCancel/.terminateNow/.terminateLater`，没有 `.terminateProceed`。
2. `AVAsset.formatDescriptions` 是非可选 `[Any]`；元素强转 `as! CMFormatDescription`（编译器确认条件转换恒成立）。
3. 没有 `Thread.usleep`，用 `Thread.sleep(forTimeInterval:)`。
4. **离线混音最终方案**：不用 AVAudioConverter（其 inputBlock 只收 AVAudioBuffer，CMSampleBuffer 塞不进去）；改让 `AVAssetReaderTrackOutput` 用 outputSettings 直出 48kHz 立体声 float32 PCM（reader 内部做解码转换），自己只写 `readFloat` 取 interleaved Float。
5. C API 在 Swift 里的标签：`CMSampleBufferCreate(allocator:dataBuffer:dataReady:makeDataReadyCallback:refcon:formatDescription:sampleCount:sampleTimingEntryCount:sampleTimingArray:sampleSizeEntryCount:sampleSizeArray:sampleBufferOut:)`；`CMBlockBufferCreateEmpty(allocator:capacity:flags:blockBufferOut:)`（capacity 是 UInt32）；`CMBlockBufferReplaceDataBytes(with:blockBuffer:offsetIntoDestination:dataLength:)`；`CMBlockBufferGetDataPointer(_:atOffset:lengthAtOffsetOut:totalLengthOut:dataPointerOut:)`（dataPointerOut 是 `UnsafeMutablePointer<CChar>?`）；`CMSampleBufferGetDataBuffer(sb)` 只收一个参数、直接返回可空 buffer。
6. `UnsafeMutablePointer.withMemoryRebound` 必须带 `capacity:`。
7. inout 别名：同一结构体成员既当值传又当 `&inout` 传、或两个 `&chans[i].成员` 同传，都会报 invalid aliasing → carry 合成单个元组属性 `(data:pts:)`，循环里先 `var ch = chans[i]` 操作局部再写回。
8. `grep` 中文模式在这台机器上匹配不到输出（locale 问题），验证构建用 `grep 'error:'` + `tail -1`。

## 五、本轮（2026-12-21 凌晨）已完成

1. **录像收尾强引用修复**：`Recorder.finish` 原来 `queue.async { [weak self] ... }`，串行队列块执行时 Recorder 已无强引用 → `finishWriting` 永不执行 → `.mov` 缺 moov 头 → 混音读源 0 轨 → 回退坏文件。改 `[self]` 强引用后 raw 正常落轨（探针验证 audio/video 轨齐全）。
2. **混音改两阶段**（AudioMixdown.swift 重写）：
   - 第 1 步：音轨解码成 48kHz 立体声 float PCM，1 秒窗按 pts 对齐叠加（麦克风 0dB / 其余 -8dB，单窗峰值 0.99 限幅），编码 AAC 写临时 `.m4a`；
   - 第 2 步：`AVMutableComposition`（原始视频轨 + 混音轨）→ `AVAssetExportSession` **passthrough** 封装 `.mp4`，视频零重编码；纯视频（无音轨）只封装视频。
   - 关键结论：`.mp4` 的 `AVAssetWriterInput(mediaType:.video, outputSettings:nil)` **canAdd 恒 false**（"passthrough 需要 format hint"），给了 hint 又要求未压缩帧——**AVAssetWriter 做不了 mp4 视频 passthrough**，必须走 ExportSession passthrough preset。
3. **默认源**：启动自动选主屏幕；摄像头、麦克风默认「不使用」（菜单加「不使用摄像头」项、标题同步）；系统音频默认开。
4. 录制中布局菜单禁用态刷新、电平表横置、导出路径归一化（波浪号/相对路径展开）、下拉标题同步修复等均已落地并实测。
5. 离线验证探针（合成 raw 调 `AudioMixdown.mix`）确认：单音轨源 → 1 视频 + 1 音频 mp4、hvc1、时长吻合；纯视频源 → 仅视频 mp4。
6. **底栏下拉不可见修复**：底栏五个下拉在 macOS 27 上「AX 有坐标、菜单能弹、像素不画」。排查矩阵：layer 加非 nil backgroundColor 能画；rect 式 `draw(in:)` 文字不可靠；点式 `draw(at:)` 始终可靠。最终把 ControlBar 整体重写为**单一自绘 NSView**：`layout()` 纯计算列矩形（不用 NSStackView/子视图约束），`drawRect` 画标签/下拉框/标题/箭头/电平表/暂停/录制胶囊，`mouseDown` 命中测试后 `NSMenu.popUp` 弹菜单；动作选择器、菜单栏复用入口、标题同步逻辑全部保留。实测：五列 + 标题 + 胶囊齐全，点击弹菜单带勾选。

## 六、明早验收清单（屏幕锁着没跑的项）

1. 开麦克风录 6 秒 → 停止 → `~/Downloads` 出单个 `.mp4`，探针看 1 视频(hvc1) + 1 音频、时长 ≈ 录制时长、QuickTime 可开可听。
2. 暂停 → 分段落盘 → 继续 → 停止，两文件都在且可开。
3. 录制中 ⌘Q → 退出守卫弹窗 → 停止并退出 → 文件可开。
4. 录制中布局菜单：跨组置灰、组内可切；电平表录制中显示、停止隐藏。
5. H.264 开关切一次录一段可播。
6. 发 v1.3 Release（Info.plist 1.3/4 + tag + zip + gh release）——**等用户确认再发**。

## 七、新踩的坑（SDK 27 / macOS 27）

1. `AVMutableComposition` 没有 `createMutableTrack` / `insertMutableTrack`；用 `addMutableTrack(withMediaType:preferredTrackID:)` + `track.insertTimeRange(_:of:at:)`（throws）。
2. `AVAssetWriter` 对 `.mp4` 视频 passthrough：`outputSettings:nil` canAdd false；非 nil 又拒收压缩帧。passthrough 封装只能 `AVAssetExportSession(presetName: AVAssetExportPresetPassthrough)`。
3. `CMAudioFormatDescriptionCreate` 的 Swift 标签顺序：`allocator:asbd:layoutSize:layout:magicCookieSize:magicCookie:extensions:formatDescriptionOut:`。
4. `CMSampleBufferCreate` 标签：`makeDataReadyCallback:refcon:`（没有 `sampleBufferData:`）。
5. 读 block 数据用 `CMBlockBufferCopyDataBytes` + 自分配字节数组最稳；`CMBlockBufferGetDataPointer` 的 out 参数类型绕。
6. `AudioMixdown.mix` 的 completion 派发到主线程：离线探针里主线程 `sem.wait()` 会死锁，要用 RunLoop 驱动。
7. macOS 27 主窗口里 NSStackView + 原生控件（NSPopUpButton/NSTextField）合成不可靠：AX 有 bounds、菜单能弹，但像素完全不画；嵌套自绘子视图同样不画（连录制胶囊都消失过一次）。可画的组合：layer 设非 nil backgroundColor、或自绘 NSView 单视图 drawRect。文字用点式 `draw(at:)`，别用 rect 式 `draw(in:)`。
8. 构建链陷阱再确认：`./build.sh | grep error; ./build.sh | tail -1 && 安装链` 在构建失败时仍会执行安装链（tail 退出码 0），装成旧包——安装前必须独立确认「✅ 构建完成」。

## 八、固定流程备忘

- 构建安装：`cd DualRecorder && ./build.sh` → `rm -rf /Applications/DualRecorder.app && ditto build/DualRecorder.app /Applications/DualRecorder.app && touch` → lsregister -f → quit 旧进程 → `open` → sleep 4。
- 主窗口标题：`Dual Recorder — 双通道录屏`；录像是 `~/Downloads`（实际输出目录 ExportPath，默认 Downloads）。
- 约束：全中文输出；审批禁用（不请求 sandbox 升级/系统输入）；cua 元素 id 每次重读树后变；`cua_run_code` 顶层禁 return。

## 九、底栏液态玻璃重做（2026-12-21 下午，用户回滚指令后重做）

用户反馈原生控件路线渲染崩坏（整个程序不显示窗口/选框空框/录制按钮 null），要求先
`git` 回滚验证再改。回滚 `f3b362a` 自绘版验证窗口正常后，按新设计重做：

1. **整条底栏 = 液态玻璃**：`NSGlassEffectView`（`Glass.wrapper`）铺满底栏作背景兄弟节点；
   视频画布约束直接到底（`canvas.bottom = content.bottom`），玻璃透出模糊画面到窗口底。
2. **鼠标静止 2 秒自动隐藏**：MainWindowController 加本地事件监视器（mouseMoved/拖拽）唤醒；
   录制中不隐藏。隐藏后视频直通窗口底。
3. **列标题在选框上方**：CaptionStrip 最上层子视图自绘（玻璃子视图会盖住 ControlBar 自身
   draw，故标题单独放最上层视图，hitTest 返回 nil 不拦鼠标）。
4. **字段控件改原生 NSButton + 原生 NSMenu**：NSPopUpButton 在本窗口连内容带箭头都不画
   （layer 0.97 白底也救不回）；NSButton（layer 非白底 + attributedTitle）内容可靠。点击
   `NSMenu.popUp` 弹原生菜单；选择后 attributedTitle 同步（修复「选了摄像头标题不变」）。
5. **录制胶囊**：`isBordered = false` 去掉默认 bezel 的矩形遮罩；标题 `●  录制` / `●  m:ss`
   —— 修复 `String(format: "●  %@", Int)` 把 Int 喂给 %@ 显示成 `(null)` 的 bug（改 `%d:%02d`）。
6. **菜单首行标题不可选**：五个菜单的标题行 `isEnabled = false`（灰显、不响应点击）。
7. **摄像头小窗（PiP）出现/消失动画**：Engine 加 `pipAnim/pipAnimTarget`（renderTick 每帧向
   目标收敛约 0.25s），Compositor `cameraScale` 绕小窗中心缩放；进度归零彻底停画，修复
   「不使用摄像头后小窗停在最后一帧」。selectCamera 不再立即清 `_cameraFrame`（动画需要旧帧）。
8. **录制中可切摄像头**：setMenusEnabled 里摄像头按钮与摄像头菜单保持可用（布局本就可切）；
   实测录制中切到 MacBook Air 相机：字段标题更新、小窗进合成画面、文件有效（70s mp4）。
9. 新踩坑：**约束不能在 addSubview 之前激活**（recordBtn 先约束后 addSubview 会卡死主线程，
   表现为「程序不显示窗口、主线程空闲、无崩溃」）；NSLog 在此环境 stderr 不可靠，打点用
   FileHandle.standardError.write；cua 坐标点击/drag 前必须刚截过图（SCREENSHOT_REQUIRED）。

## 十、画中画小窗 G2 圆角与原生录制胶囊（2026-12-22）

1. **小窗圆角改 G2 超椭圆 + 外发光阴影**（Compositor.swift）：`rounded()` 用超椭圆指数 n=4.5、
   每角 24 段采样画遮罩（半径 = min(w,h)*0.14），阴影 = 方形剪影扩 pad=blurR*3 后
   CIGaussianBlur（blurR = min*0.16）+ CIColorMatrix 调 alpha 0.28；遮罩/阴影按尺寸缓存，
   **缓存命中必须补 origin 平移**（曾因此阴影钉在首次位置）。预览与录像共用同一路径。
2. **录制胶囊演进**：自绘容器（hitTest 收点击 + mouseUp 触发）→ 按压反馈用 layer transform
   无效（NSGlassEffectView 是系统托管层，不跟父层变换）→ 最终改为**完全原生 NSButton**：
   `bezelStyle = .glass` + `borderShape = .capsule`（均 macOS 26 新增），按压膨胀/高光/mouseUp
   触发全由系统跟踪提供；标题走 attributedTitle 自绘白字，bezelColor 恒红。
3. 现象备忘：窗口非活动（失焦）时 macOS 会把玻璃 bezel 的 tint 去饱和变灰，回前台恢复红——
   原生语义，不是 bug；录制源选含本窗口的屏幕时画布出现无限镜像递归，属正常反馈。

## 十一、2.0 发布（2026-12-22）

1. 光标修复：`mouseMoved` 用 `.set()` 换的手套不会自动恢复，离开小窗命中区
   显式 `NSCursor.arrow.set()` 换回箭头。
2. 自签验证：`codesign -dvv` Authority=DualRecorder Dev CodeSigning、
   TeamIdentifier=not set；spctl accepted（override=security disabled）。
3. 已发布 GitHub Release `v2.0.0`（含更新说明与 `DualRecorder-2.0.0.zip` 资产），
   提交 `dd848f4`。

## 十二、真暂停与圆形暂停按钮（2026-12-22）

1. 旧暂停语义是「收尾当前分段并离线导出」，用户观感为「点暂停=中断录制并导出、
   且仍显示录制中、停不下来」（closeSegment 后 recorder=nil，stopRecording 守卫失败）。
   改为真冻结：暂停期间渲染循环不写帧、Recorder.enqueueAudio 门控不写音频、
   分段计时器暂停；pts 挂钟计算使暂停区间在成片时间轴自然跳过。
2. 录制胶囊左侧新增液态玻璃圆形暂停按钮（`.glass` + `borderShape = .circle`、白色 bezel、
   pause.fill / play.fill 符号）：圆心 = 原胶囊左端圆角圆心（trailing-150pt）、半径 22pt = 胶囊圆角；
   停止胶囊宽度约束 150→128 右端固定。菜单「暂停录制」补 ⌘P 快捷键。

## 十三、录制控件改 SwiftUI 液态玻璃（2026-12-22）

1. ControlBar 的录制胶囊+暂停圆钮改为 SwiftUI（RecordControl.swift，NSHostingView 嵌入）：
   胶囊与圆钮共用 .glassEffectID，停止录制瞬间圆钮形变融回胶囊；圆钮圆心恒为
   闲置胶囊左端圆角圆心（trailing−150pt），录制态胶囊缩到 98pt 与圆钮留 8pt 间隙。
2. 圆钮底=系统玻璃默认色（.regular.tint(Color.clear)，深色环境深/浅色环境浅），
   符号=pause.fill / play.fill、胶囊同红；图标与玻璃圆盘同心（.glassEffect 须在
   .padding 定位之前套用，否则圆盘会 inscribe 进含 padding 的大框导致符号与圆盘分离）。
3. 邻近玻璃会被系统液态玻璃合并染红：圆钮显式 tint .clear 保持中性。
4. 无相机源时 CanvasView.pipLayout 返回 nil，隐形画中画不再可拖。

## 十四、录制控件几何与质感收尾（2026-12-22）

1. 圆钮圆心对齐闲置胶囊左圆角圆心：宿主视图已内缩 22pt，padding 需 106 而非 128
   （圆心距容器右缘 = padding + 半径）。实测圆心与闲置左圆角圆心差 3px 内。
2. 胶囊玻璃 tint 用 capsuleRed.opacity(0.85)：满饱和 tint 会把液态玻璃渲染成实色平涂，
   降饱和后恢复玻璃深浅渐变。
3. 圆钮 tint .clear 保持系统默认底色（深色环境深/浅色环境浅），符号红色 pause/play.fill。

## 十五、录制控件命中区终修（2026-12-22）

1. SwiftUI Button 在 NSHostingView 中裸 Text/Image 标签命中区会缩到文字/符号附近；
   解法：标签内垫 Color.clear + .contentShape 撑满 frame，整块玻璃可点，
   同时 Button 按压状态恢复，.interactive() 玻璃按压反馈随之恢复。
2. 删除 RecordHostView 区域判定子类（不再需要）；ControlBar 回用 NSHostingView。
3. 实测：闲置左缘起录、圆钮左缘暂停（计时冻结）、恢复、停止全链路正常。

## 十六、起停形变动画重构（2026-12-22）

1. 状态切换改为视图真增删：glassEffectID 形变只在「旧带 ID 视图消失 + 同 ID 新视图
   出现」的同一事务发生。起录＝闲置胶囊(带ID)形变成圆钮(带ID)、计时胶囊以
   .glassEffectTransition(.materialize) 浮现；停止＝反向融回。
2. 状态事务动画改 spring(response: 0.38, dampingFraction: 0.82)。
3. 教训：screencapture 视频抽帧验证受底栏自动隐藏/窗口位移干扰，坐标换算易错；
   形变手感以实机为准。

## 十七、过渡改常驻弹簧驱动（2026-12-22）

用户实测玻璃形变方案切换仍生硬。改为：两枚玻璃常驻不增删，
同一条 spring(0.35/0.8) 驱动胶囊宽度 + 圆钮透明度/缩放（锚定圆心）；
闲置态圆钮 allowsHitTesting(false)。删 GlassEffectContainer/glassEffectID/materialize。

## 十八、命中优先终版（2026-12-22）

用户报"停止点不了"：glassEffectID 形变 + .interactive() 组合下 Button 命中失效
（录制态胶囊不可点/不可见）。回退为常驻视图布局（胶囊宽度 + 圆钮透明度/缩放
同 spring 连续插值），两枚玻璃仍同处 GlassEffectContainer(spacing: 0)（同组），
放弃 ID 形变交接保命中可靠。实测起录/暂停/恢复/停止全链路正常（含导出文件确认）。

## 十九、视觉/命中分层修复形变命中（2026-12-22，外部排查结论）

豆包结论：① glassEffectID 形变会把被销毁视图 snapshot 成不接收事件的残影层，
压在新生视图上方吃点击；② 圆钮 padding 的透明占位框（22→172）在 GlassEffectContainer
+ glassEffect 下被合进玻璃层、命中按整框算，盖住停止胶囊。
修法：视觉层（GlassEffectContainer + 纯玻璃 + ID 形变）整层 allowsHitTesting(false)；
命中层固定几何 Color.clear + contentShape + onTapGesture 置顶（圆钮手势在 padding 前）；
rec 直读模型不再双份真相；.animation(value:) 注入形变事务。
实测：起录/暂停/暂停态停止/回闲置全链路通过，圆钮与胶囊均正常渲染。
顺手清理：删死代码 RecordCapsuleView/CapsuleTitleView；ToastView 补 hitTest nil；
录制计时 timer 改 RunLoop .common 模式（拖窗/菜单跟踪期间不停跳）。

## 二十、定稿：弃形变、原生 .interactive() 按压（2026-12-22）

用户定稿：去掉 glassEffectID 形变交接，恢复常驻视图布局 + 原生 .interactive()
按压反馈（Button 玻璃自吃事件，按压涟漪/悬停高亮原生可用）。过渡仍为 spring 驱动
的宽度/透明度/缩放连续插值；两枚玻璃保持 GlassEffectContainer(spacing: 0) 同组。
glassEffectID 形变路线最终结论：NSHostingView 宿主下形变事务会留下不接收事件的
残影层压住新视图、且 padding 占位框被合进玻璃层吃命中（外部排查证实），
分层视觉/命中虽能救点击但视觉层吃不到事件、.interactive() 失效——鱼与熊掌，
按用户决策取命中与原生按压，舍形变。

## 二十一、定稿二：删全部过渡动画，只留 .interactive()（2026-12-22）

用户定稿：状态切换瞬时完成，删除 spring/opacity/scale 全部过渡插值；
按压反馈仅靠 .interactive()。常驻双视图 + GlassEffectContainer(spacing: 0) 不变。
实测起录/停止瞬时切换、渲染与命中正常。

## 二十一、定稿二：无过渡动画 + 闲置态条件渲染圆钮（2026-12-22）

用户定稿：状态切换瞬时完成，删除 spring/opacity/scale 全部过渡插值，
按压反馈仅靠 .interactive()。另修失焦暴露：窗口失焦时 opacity 0 的玻璃层
仍会露出圆钮符号，改为非录制态 if 条件渲染彻底移除圆钮视图。
实测：失焦闲置红 0、录制态圆钮+胶囊正常、失焦录制态胶囊灰显符号保留。

## 二十二、2.1 发布（2026-12-22）

版本号 2.1(4)；产物 DualRecorder-2.1.0.dmg / .zip；tag v2.1.0。
本版变更：录制控件定稿（液态玻璃胶囊 + 圆钮同组容器、.interactive() 按压、
瞬时状态切换、闲置态条件渲染圆钮修失焦暴露）；真暂停/计时冻结；PiP 隐形门控；
计时 timer RunLoop .common；死代码清理。

## 二十三、烧录音频缺段修复（2026-12-22）

1. 根因：音频 pts 用挂钟计算，暂停补偿/分段切换后产生负时间戳，写入器整段丢弃。
   改按**已写入帧数**推算音频 pts，与挂钟、暂停补偿彻底解耦。
2. 分段切换重置音视频时间轴，新分段音画对齐；离线混音改为按 pts 落位到输出缓冲；
   封装取音视频较短时长，音频偏短不再抛错降级为无音轨。

## 二十四、原生控件收尾与图标重做（2026-12-23）

1. 底栏菜单选中标记改原生勾选（修双勾）；字段列标题改原生 NSTextField 标签；
   删除无引用自绘控件，交互组件全部原生。
2. 图标改 Icon Composer 工程（`.icon` + actool 编 `Assets.car`）：液态玻璃分层、
   面板层 G2 超椭圆圆角矩形（n=4.5、半径 140，与画中画遮罩同曲线）、深色模式变体；
   删除非 Icon Composer 产出的 icns 回退资源（最低系统 27，不再需要）。
3. 目录归并：删除旧图标包，分层素材移入根级 `IconResources/`，build.sh 同步改路径。

## 二十五、2.1.1 / 2.1.2 试发布后撤回（2026-12-23）

音频修复与图标曾以 2.1.1、2.1.2 两个补丁版发布；用户判定这些修复值得一个中版本号，
撤回该两个 release 与本地 zip/dmg 产物，内容并入 2.2 一次发布。

## 二十六、2.2 发布与静态官网（2026-12-23）

1. 版本号 2.2(7)；release `v2.2`（dmg + zip），说明按「音频修复 / 界面与控件 / 图标」
   汇总 v2.1 以来全部改进；README 同步 v2.2 条目。
2. GitHub Pages 静态官网：`docs/index.html`（main 分支 /docs 构建），
   https://haozi9167.github.io/dual-recorder/ ；功能卡片、安装权限、版本亮点；
   下载按钮默认指向 v2.2，页内脚本拉 releases/latest 自动跟随最新版；
   下载按钮下小字入口点击弹窗讲「未知开发者」三种解法。
3. 仓库简介更新为纯产品能力描述；公开代码与文档中第三方项目字样清除；
   含该清理的提交说明曾提及清理对象，按要求改写说明并 force-push 重写 main 历史。

## 二十七、开源许可与 2.2.1（2026-12-23）

1. 许可两次修正后定稿：PolyForm Noncommercial 1.0.0 发布后撤回；改 GPLv3 发布后
   再撤回——上游参考项目实为 **AGPL**，本项目随之改用 **GNU AGPLv3**
   （根级 `LICENSE` 为官方全文 + 版权头，含「或更高版本」声明）；README 许可节同步改写。
2. 关于窗口（AboutWindow.swift）增开源标准声明行「开源许可：GNU AGPL v3.0（或更高版本）」，
   点击跳转仓库 LICENSE。
3. 版本号 2.2.1(8)；无功能变更，重新发布 release `v2.2.1`（dmg + zip）。
