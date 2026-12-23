# Dual Recorder — 双通道录屏

<p align="center"><img src="IconResources/Dual%20Recorder-iOS-Default-1024%401x.png" alt="Dual Recorder 图标" width="160"></p>

macOS 原生双通道录屏：屏幕与摄像头**同录一个文件**，按布局实时合成，录完离线混音，输出单个 `.mp4`。

## 演示截图

<p align="center">
  <img src="docs/assets/demo-1.webp" alt="演示截图 1：画中画布局——PowerPoint 窗口 + 摄像头小窗，录制中" width="720" loading="lazy"><br>
  <img src="docs/assets/demo-2.webp" alt="演示截图 2：画中画布局——壁纸窗口 + 摄像头小窗" width="720" loading="lazy"><br>
  <img src="docs/assets/demo-3.webp" alt="演示截图 3：外接设备录制——iPad" width="720" loading="lazy">
</p>

## 它能干什么

- **双通道单文件**：屏幕（主屏 / iPad / 窗口）与摄像头同录；麦克风、系统音频独立音轨，录完离线混音、视频不重编码，交付单个 `.mp4`
- **四种布局**：屏幕全屏 + 画中画、左右分屏、上下分屏、摄像头全屏；画中画自由拖拽、靠近角落自动磁吸
- **真暂停与分段**：暂停期间不写帧不写音频、计时冻结，成片时间轴自然跳过暂停区间；超 30 分钟自动分段，停止后逐段混音落盘
- **液态玻璃录制控件**：录制胶囊 + 圆形暂停钮同组渲染（`GlassEffectContainer`），`.interactive()` 原生按压反馈；状态瞬时切换，闲置态不渲染圆钮
- **输出可配置**：分辨率 / 帧率可调、默认跟随源（最高 4K）；编码默认 H.265、可切 H.264
- **交付可靠**：录前自检权限与源可用性；录制中退出守卫，不留半截文件
- **检查更新**：「关于」窗口直连 GitHub Releases

## 用了什么接口

| 能力 | 接口 / 框架 |
| --- | --- |
| 屏幕 / 设备屏幕 / 窗口采集，系统音频 | **ScreenCaptureKit**（`SCStream`） |
| USB 设备（iPad 等）画面 + 音频 muxed 流 | **AVFoundation** 设备采集会话 |
| 摄像头、麦克风 | **AVFoundation**（`AVCaptureSession`） |
| 录制编码 | **AVAssetWriter**（HEVC / H.264 视频轨 + 独立 AAC 音轨 → 临时 `.mov`） |
| 离线混音与最终封装 | **AVAssetReader** 解码音轨按 pts 窗口混音 → **AVAssetExportSession** passthrough 封装 `.mp4` |
| 实时合成（分屏 / 画中画 / 拖拽） | **Core Image**（`CIContext`）+ **Core Video** 像素缓冲池 |
| 检查更新 | **GitHub Releases API**（`api.github.com`） |
| 界面 | **AppKit**（NSView 合成画布、NSWindow、NSMenu） |

录制时间戳按挂钟生成并对渲染循环节流到设定帧率，保证输出视频播放速度恒为 1 倍速。

## 系统要求与权限

- macOS 27+
- 系统门槛取舍：依赖液态玻璃与 USB 设备 muxed 采集等新系统 API，明确不做旧版回退
- 首次运行需授予：屏幕录制、摄像头；开启麦克风 / 系统音频时另需对应权限
- 自签名构建：以自签证书 `DualRecorder Dev CodeSigning` 签名（未公证、无 Team Identifier）；
  首次打开右键 → 打开或在「系统设置 → 隐私与安全性」允许。签名身份跨重编译稳定，
  屏幕录制等权限无需重复勾选

## 安装与构建

- **安装**：Releases 页下载 `DualRecorder-vX.Y.zip`，解压后拖入「应用程序」
- **构建**：`cd DualRecorder && ./build.sh`（SwiftPM，产物在 `build/`）

## 许可

本项目采用 [GNU Affero General Public License v3.0（AGPLv3）](LICENSE) 开源发布：可自由使用、修改与再分发（含商用），再分发或经网络提供服务时须同样以 AGPLv3 开源并保留许可与声明。详见 [LICENSE](LICENSE)。

## 版本

- v2.3.1：跟随系统浅色 / 深色模式（移除强制 darkAqua；窗口背景、录制锁定灰、玻璃边框改自适应语义色，
  系统切换外观时窗口背景即时刷新；录制胶囊与预览画布保持 HUD 风格）；
  修复菜单栏「输入源」菜单当前选中项不打勾的问题（选中比较与底栏下拉同步，去前缀后比对裸 id）
- v2.3：底栏五个下拉框统一 pullsDown 分组样式（分组头 + 原生勾选 + 隐藏标题项，按钮标题恒从内存状态读取）；
  音频下拉框标题在系统音频开启时前置 SF Symbol 扬声器；修正输入源 / 摄像头菜单选中项不打勾
  （selectedSourceID 存裸 id、菜单项带前缀的比较错误）；输入源扫描改每秒 Task 循环并组合回调，
  修复列表不刷新与回调覆盖；下拉菜单打开期间跳过当轮扫描，展开不再停顿；源失效自动回退默认源并提示
- v2.2.1：开源许可定为 GNU AGPLv3；关于窗口写明开源标准（AGPLv3 链接）；无功能变更
- v2.2：修复暂停 / 分段导致烧录音频缺段——音频时间戳改按已写入帧数计算，
  与挂钟、暂停补偿解耦；分段切换重置音视频时间轴；混音按 pts 落位、封装取音视频较短时长；
  底栏菜单选中标记改原生勾选（修双勾），字段列标题改原生标签、清理自绘死代码，
  交互组件全部原生；全新 Icon Composer 图标（液态玻璃分层、G2 超椭圆圆角面板、深色模式变体），
  移除 icns 回退资源（最低系统 27）；图标素材归并到根级 IconResources
- v2.1：录制控件定稿——液态玻璃胶囊 + 圆钮同组容器、`.interactive()` 按压、瞬时状态切换；
  修复窗口失焦时暂停键暴露（闲置态条件渲染圆钮）；真暂停（帧/音频/计时全冻结）；
  画中画隐形门控（新帧触发）；录制计时改 `RunLoop .common`，拖窗/菜单跟踪期间不停跳
- v2.0：画中画小窗改 G2 超椭圆圆角 + 外发散柔阴影，出现时机改为**新帧触发**（慢出帧相机宁可晚不假）；
  录制胶囊改**原生液态玻璃胶囊按钮**（macOS 27 `.glass` bezel + `capsule` 轮廓），按压膨胀 / 高光 / 触发全由系统提供；
  修复小窗外残留手套光标、小窗阴影钉在首次位置、录制态底栏排版漂移等问题；底栏自动隐藏、拖拽唤醒
- v1.2：菜单栏新增输入源 / 摄像头 / 音频输入 / 布局 / 输出设置顶级菜单；全局录制热键 ⌥⌘R；录制中源分辨率变化（iPad 旋转）按原宽高比加黑边嵌入，不再拉伸
- v1.1：修复 60 / 30 帧录制输出慢放问题
- v1.0：首个公开版本
