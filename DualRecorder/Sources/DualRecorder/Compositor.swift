import CoreImage
import CoreVideo
import Metal

/// 把「屏幕帧 + 摄像头帧」按布局合成为一帧输出（Core Image / Metal 加速）
final class Compositor {
    private let ciContext: CIContext
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    init() {
        let device = MTLCreateSystemDefaultDevice()!
        ciContext = CIContext(mtlDevice: device)
    }

    struct Output {
        let pixelBuffer: CVPixelBuffer
        let width: Int
        let height: Int
    }

    func composite(screen: CVPixelBuffer?, camera: CVPixelBuffer?,
                   layout: LayoutMode, corner: Corner,
                   outWidth: Int, outHeight: Int, mirrorCamera: Bool = false,
                   cameraScale: CGFloat = 1) -> Output? {
        guard outWidth > 0, outHeight > 0 else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
        // 黑色画布只作背景层；注意 composited(over:) 的语义是「接收者叠在参数之上」，
        // 必须写成 画面.composited(over: 背景)，写反会得到纯黑输出。
        var result = CIImage(color: CIColor.black).cropped(to: canvas)

        switch layout {
        case .pip:
            if let screen {
                let placed = fit(ciImage(from: screen), to: canvas)
                result = placed.composited(over: result)
            }
            if let camera, cameraScale > 0.01 {
                let pipState = PiPPosition.current()
                var pipRect = pipRect(canvas: canvas, normalized: pipState.position,
                                      scale: pipState.widthScale)
                // 出现/消失动画：绕小窗中心缩放（0 消失 → 1 完全出现）。
                if cameraScale < 1 {
                    pipRect = CGRect(x: pipRect.midX - pipRect.width * cameraScale / 2,
                                     y: pipRect.midY - pipRect.height * cameraScale / 2,
                                     width: pipRect.width * cameraScale,
                                     height: pipRect.height * cameraScale)
                }
                let cameraImage = ciImage(from: camera)
                let source = mirrorCamera ? mirrored(cameraImage) : cameraImage
                let placed = fillCrop(source, to: pipRect)
                result = rounded(placed, rect: pipRect).composited(over: result)
            }
        case .splitLR, .splitTB:
            let screenRect = mainRect(layout: layout, canvas: canvas)
            let cameraRect = cameraRect(layout: layout, canvas: canvas)
            if let screen {
                let placed = fit(ciImage(from: screen), to: screenRect)
                result = placed.composited(over: result)
            }
            if let camera {
                let cameraImage = ciImage(from: camera)
                let source = mirrorCamera ? mirrored(cameraImage) : cameraImage
                let placed = fillCrop(source, to: cameraRect)
                result = placed.composited(over: result)
            }
        case .cameraFull:
            if let camera {
                let cameraImage = ciImage(from: camera)
                let source = mirrorCamera ? mirrored(cameraImage) : cameraImage
                let placed = fillCrop(source, to: canvas)
                result = placed.composited(over: result)
            }
            if let screen {
                let pipState = PiPPosition.current()
                let pipRect = pipRect(canvas: canvas, normalized: pipState.position,
                                      scale: pipState.widthScale)
                let placed = fillCrop(ciImage(from: screen), to: pipRect)
                result = rounded(placed, rect: pipRect).composited(over: result)
            }
        }

        guard let out = pixelBuffer(width: outWidth, height: outHeight) else { return nil }
        // 显式按 sRGB 渲染，与采集源声明的 colorSpaceName = .sRGB 一致；
        // 不传 nil，避免 Core Image 按工作空间隐式转换造成偏色/饱和度过高。
        ciContext.render(result, to: out, bounds: canvas, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return Output(pixelBuffer: out, width: outWidth, height: outHeight)
    }

    // MARK: - 布局计算

    private func mainRect(layout: LayoutMode, canvas: CGRect) -> CGRect {
        switch layout {
        case .pip, .cameraFull:
            return canvas
        case .splitLR:
            return CGRect(x: 0, y: 0, width: canvas.width / 2, height: canvas.height)
        case .splitTB:
            return CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height / 2)
        }
    }

    private func cameraRect(layout: LayoutMode, canvas: CGRect) -> CGRect {
        switch layout {
        case .splitLR:
            return CGRect(x: canvas.width / 2, y: 0, width: canvas.width / 2, height: canvas.height)
        case .splitTB:
            return CGRect(x: 0, y: canvas.height / 2, width: canvas.width, height: canvas.height / 2)
        case .pip, .cameraFull:
            return canvas
        }
    }

    /// 画中画小窗矩形（CI 坐标：原点左下）。normalized 为左上原点的归一化位置。
    private func pipRect(canvas: CGRect, normalized: CGPoint, scale: CGFloat = 0.26) -> CGRect {
        let w = canvas.width * scale
        let h = w * 9.0 / 16.0
        let margin = canvas.width * 0.02
        // 可移动范围（CI 坐标左下角为原点）
        let minX = margin
        let maxX = max(minX, canvas.width - w - margin)
        let minY = margin
        let maxY = max(minY, canvas.height - h - margin)
        let nx = min(max(normalized.x, 0), 1)
        let ny = min(max(normalized.y, 0), 1)
        let x = minX + (maxX - minX) * nx
        // 归一化 y 原点在左上：0=顶部 → CI 的 maxY，1=底部 → CI 的 minY
        let y = maxY - (maxY - minY) * ny
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - 图像工具

    private func ciImage(from buffer: CVPixelBuffer) -> CIImage {
        CIImage(cvPixelBuffer: buffer)
    }

    /// 等比缩放并居中（允许留黑边）
    private func fit(_ image: CIImage, to rect: CGRect) -> CIImage {
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: rect.midX - w / 2, y: rect.midY - h / 2))
    }

    /// 等比缩放并裁剪填满目标区域（画中画用）
    private func fillCrop(_ image: CIImage, to rect: CGRect) -> CIImage {
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: rect.midX - w / 2, y: rect.midY - h / 2))
            .cropped(to: rect)
    }

    /// 水平镜像摄像头画面（以图像宽度为轴翻转，extent 保持在原位置）。
    private func mirrored(_ image: CIImage) -> CIImage {
        let e = image.extent
        return image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: e.maxX + e.minX, ty: 0))
    }

    /// 圆角画中画：用 Core Image 内置的 CIRoundedRectangleGenerator 生成圆角遮罩，
    /// 把摄像头画面遮罩成圆角后通过 CIBlendWithMask 叠到黑色/圆角遮罩上。
    /// 注意：必须用真实存在的滤镜名（CIRoundedRectGenerator/CIRoundedRectangle 都不存在，
    /// 返回 nil 会让整个 PIP 图层消失）。
    private func rounded(_ image: CIImage, rect: CGRect) -> CIImage {
        let radius = min(rect.width, rect.height) * 0.08
        guard let generator = CIFilter(name: "CIRoundedRectangleGenerator") else { return image }
        generator.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
        generator.setValue(radius, forKey: "inputRadius")
        generator.setValue(CIColor.white, forKey: "inputColor")
        guard let mask = generator.outputImage else { return image }
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: mask,
            kCIInputBackgroundImageKey: CIImage(color: CIColor.clear).cropped(to: rect),
        ])
    }

    // MARK: - 像素缓冲池

    private func pixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            let attrs: [String: Any] = [
                // 缺 width/height 键时 CVPixelBufferPoolCreate 会直接失败，
                // 导致每帧合成为空（预览与录像都没有视频轨）
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                // 合成输出用全范围 BGRA：屏幕帧本身就是全范围 sRGB，
                // 若直接渲进 video-range YUV，转换矩阵与 range 标签不匹配，
                // 回放时对比度/饱和度会被拉高（画面发艳）。
                // YUV 转换交给 H.264 编码器内部标准路径完成。
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
                  let p = newPool else { return nil }
            pool = p
            poolWidth = width
            poolHeight = height
        }
        var pb: CVPixelBuffer?
        guard let p = pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &pb) == kCVReturnSuccess else {
            return nil
        }
        return pb
    }
}
