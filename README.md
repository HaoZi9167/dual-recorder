# Dual Recorder — 双通道录屏

macOS 原生双通道录屏应用：屏幕与摄像头**同时录制**，按所选布局实时合成为一路画面，最终输出单个 H.264 + AAC 的 `.mov` 文件。

## 它能干什么

- **双通道录制**：屏幕（主屏幕 / 经 USB 连接的 iPad 等设备屏幕 / 指定窗口）与摄像头（内置 / 外接）同时录进一个文件
- **四种布局**：屏幕全屏 + 画中画、左右分屏、上下分屏、摄像头全屏
- **画中画交互**：自由拖拽、靠近角落自动磁吸；拖拽坐标按视频源分辨率重映射，源分辨率变化（如 iPad 横竖屏切换）不错位
- **输出可配置**：分辨率与帧率可调，默认跟随视频源（最高 4K）
- **音频按需开启**：麦克风、系统音频独立开关；USB 设备源自带 muxed 音频轨
- **检查更新**：「关于」窗口直连 GitHub Releases，有新版一键跳转下载页

## 用了什么接口

| 能力 | 接口 / 框架 |
| --- | --- |
| 屏幕 / 设备屏幕 / 窗口采集，系统音频 | **ScreenCaptureKit**（`SCStream`） |
| USB 设备（iPad 等）画面 + 音频 muxed 流 | **AVFoundation** 设备采集会话 |
| 摄像头、麦克风 | **AVFoundation**（`AVCaptureSession`） |
| 编码与封装 | **AVAssetWriter**（H.264 视频轨 + AAC 音频轨 → `.mov`） |
| 实时合成（分屏 / 画中画 / 拖拽） | **Core Image**（`CIContext`）+ **Core Video** 像素缓冲池 |
| 检查更新 | **GitHub Releases API**（`api.github.com`） |
| 界面 | **AppKit**（NSView 合成画布、NSWindow、NSMenu） |

录制时间戳按挂钟生成并对渲染循环节流到设定帧率，保证输出视频播放速度恒为 1 倍速。

## 系统要求与权限

- macOS 27+
- 首次运行需授予：屏幕录制、摄像头；开启麦克风 / 系统音频时另需对应权限

## 安装与构建

- **安装**：Releases 页下载 `DualRecorder-vX.Y.zip`，解压后拖入「应用程序」
- **构建**：`cd DualRecorder && ./build.sh`（SwiftPM，产物在 `build/`）

## 版本

- v1.1：修复 60 / 30 帧录制输出慢放问题
- v1.0：首个公开版本