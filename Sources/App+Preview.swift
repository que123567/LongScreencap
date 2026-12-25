import Cocoa
import UniformTypeIdentifiers

// 预览窗全局只有一个，缩放模式、编辑状态与控件引用集中维护。
private enum PreviewZoom: Int { case fitWidth = 0, actual = 1, double = 2, custom = 3 }
private var previewZoom: PreviewZoom = .fitWidth
private var previewCustomScale: CGFloat = 0.5
private weak var previewCanvas: PreviewCanvasView?
private weak var previewZoomControl: NSSegmentedControl?
private weak var previewFormatPopup: NSPopUpButton?
private weak var previewSaveButton: NSButton?
private weak var previewCopyButton: NSButton?
private weak var previewTrimButton: NSButton?
private weak var previewMosaicButton: NSButton?
private weak var previewUndoButton: NSButton?
private weak var previewRedoButton: NSButton?
private weak var previewContextBanner: AdaptiveEffectView?
private weak var previewContextLabel: NSTextField?
private weak var previewContextResetBtn: NSButton?
private weak var previewSegmentPrevBtn: NSButton?
private weak var previewSegmentNextBtn: NSButton?
private weak var previewSegmentLabel: NSTextField?
private weak var previewSegmentContainer: NSView?
private weak var previewDragChip: DragExportChip?
private var previewToolbarDelegate: PreviewToolbarDelegate?
private var previewUndoStacks: [Int: [SegmentEdits]] = [:]
private var previewRedoStacks: [Int: [SegmentEdits]] = [:]
private var previewLoadToken: UInt64 = 0
private var previewLoadedSegmentIndex: Int?
private var previewLoadingSegment = false
private var previewActiveSaveCount = 0
private var previewTempDragURL: URL?
private var previewTempDragVersion: UInt64 = 0
private var previewTempDragCachedVersion: UInt64 = 0
private var previewTempDragTask: Task<Void, Never>?
private var previewLastPreparedDragToken: UInt64 = 0
private var previewLastPreparedDragSegment: Int = 0
private var previewLastPreparedDragIsFullPDF = false

/// 预览窗口原生快捷键支持（⌘C 复制、⌘S 保存、⌘Z/⌘⇧Z 撤销重做、⌘+/⌘-/⌘0 缩放、⌘↑/⌘↓/Home/End 首尾秒跳、←/→ 切段、两级 Esc）。
private final class PreviewPanel: NSPanel {
    var onCopy: (() -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onZoomStep: ((Int) -> Void)?
    var onZoomReset: (() -> Void)?
    var onSegmentStep: ((Int) -> Void)?
    var onScrollJump: ((Bool) -> Void)? // true = 跳顶部, false = 跳底部
    var onPageScroll: ((Bool) -> Void)? // true = 向上翻页, false = 向下翻页
    var onEscapeStep: (() -> Bool)?
    var onEscapeClose: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            if event.keyCode == 126 { onScrollJump?(true); return true }
            if event.keyCode == 125 { onScrollJump?(false); return true }
            if let ch = event.charactersIgnoringModifiers?.lowercased() {
                switch ch {
                case "c": onCopy?(); return true
                case "z": onUndo?(); return true
                case "=", "+": onZoomStep?(1); return true
                case "-": onZoomStep?(-1); return true
                case "0": onZoomReset?(); return true
                default: break
                }
            }
        } else if flags == [.command, .shift], let ch = event.charactersIgnoringModifiers?.lowercased(), ch == "z" {
            onRedo?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.isEmpty {
            switch event.keyCode {
            case 123: onSegmentStep?(-1); return
            case 124: onSegmentStep?(1); return
            case 115: onScrollJump?(true); return  // Home
            case 119: onScrollJump?(false); return // End
            case 116: onPageScroll?(true); return  // PageUp
            case 121, 49: onPageScroll?(false); return // PageDown / Space
            default: break
            }
        } else if flags == .shift && event.keyCode == 49 {
            onPageScroll?(true)
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if onEscapeStep?() == true { return }
        onEscapeClose?()
        orderOut(nil)
    }
}

/// 生成与原图局部明暗色调自然融合的不可逆大块像素化脱敏贴图（仅 `cols × rows` 极小尺寸，供 CALayer `.nearest` 放大与导出烘焙共用）。
fileprivate func makePixelatedMosaicPatch(from base: CGImage, normRect: CGRect) -> CGImage? {
    let origW = base.width
    let origH = base.height
    guard origW > 0, origH > 0 else { return nil }
    let x0 = min(origW - 1, max(0, Int((normRect.minX * CGFloat(origW)).rounded())))
    let y0 = min(origH - 1, max(0, Int((normRect.minY * CGFloat(origH)).rounded())))
    let w = min(origW - x0, max(1, Int((normRect.width * CGFloat(origW)).rounded())))
    let h = min(origH - y0, max(1, Int((normRect.height * CGFloat(origH)).rounded())))
    let cropRect = CGRect(x: x0, y: y0, width: w, height: h)
    guard let sub = base.cropping(to: cropRect) else { return nil }

    let block = max(16, origW / 52)
    let cols = max(1, Int(ceil(Double(w) / Double(block))))
    let rows = max(1, Int(ceil(Double(h) / Double(block))))
    let bytesPerRow = cols * 4
    var buf = [UInt8](repeating: 0, count: rows * bytesPerRow)
    let cs = CGColorSpaceCreateDeviceRGB()

    let ok: Bool = buf.withUnsafeMutableBytes { raw in
        guard let baseAddr = raw.baseAddress,
              let ctx = CGContext(
                data: baseAddr,
                width: cols,
                height: rows,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: cols, height: rows))
        return true
    }
    guard ok else { return nil }

    // 邻格轻度横向柔化混合，彻底抹除单字符高对比残余轮廓，同时保持与周围深/浅色底色浑然一体。
    if cols > 1 {
        let src = buf
        for r in 0..<rows {
            for c in 0..<cols {
                let left = max(0, c - 1)
                let right = min(cols - 1, c + 1)
                let iSelf = r * bytesPerRow + c * 4
                let iLeft = r * bytesPerRow + left * 4
                let iRight = r * bytesPerRow + right * 4
                for ch in 0..<3 {
                    let mixed = (Int(src[iLeft + ch]) + Int(src[iSelf + ch]) * 2 + Int(src[iRight + ch]) + 2) / 4
                    buf[iSelf + ch] = UInt8(min(255, max(0, mixed)))
                }
                buf[iSelf + 3] = 255
            }
        }
    } else {
        for i in stride(from: 3, to: buf.count, by: 4) { buf[i] = 255 }
    }

    return buf.withUnsafeMutableBytes { raw -> CGImage? in
        guard let baseAddr = raw.baseAddress,
              let ctx = CGContext(
                data: baseAddr,
                width: cols,
                height: rows,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        return ctx.makeImage()
    }
}

/// 可交互的长图画布：底层用原生 NSImageView 硬件直出渲染，上层使用轻量 CALayer 按需绘制
/// 头尾裁剪暗幕/手柄与自适应像素化马赛克块，不分配覆盖整张超长图的软件绘制后备纹理，彻底杜绝白屏。
final class PreviewCanvasView: NSView {
    private enum DragAction { case none, trimTop, trimBottom, mosaic }
    private struct MosaicRectKey: Hashable {
        let x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat
        init(_ r: CGRect) {
            self.x = r.origin.x; self.y = r.origin.y
            self.w = r.size.width; self.h = r.size.height
        }
    }

    private let imageView: NSImageView
    private let overlayHost: NSView
    private var mosaicPatchCache: [MosaicRectKey: CGImage] = [:]
    private var preDragEditsSnapshot: SegmentEdits?
    private var lastDragRebuildTime: TimeInterval = 0

    var cgImage: CGImage? {
        didSet {
            mosaicPatchCache.removeAll()
            imageView.image = cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            rebuildOverlayLayers()
        }
    }

    var trimMode = false { didSet { rebuildOverlayLayers() } }
    var mosaicMode = false { didSet { rebuildOverlayLayers() } }
    var isInteractionEnabled = true
    var canTrimTop = true { didSet { rebuildOverlayLayers() } }
    var canTrimBottom = true { didSet { rebuildOverlayLayers() } }

    /// 归一化（0...0.45）的顶部与底部裁剪比例（均以图片顶/底边缘向内计算）。
    var topTrimRatio: CGFloat = 0
    var bottomTrimRatio: CGFloat = 0
    /// 归一化（0...1，左上原点）的马赛克区域列表，缩放不变形且与导出坐标一致。
    var mosaicRects: [CGRect] = []
    var onWillCommitEdit: ((SegmentEdits) -> Void)?
    var onEditChanged: (() -> Void)?
    var onLockedTrimTapped: ((String) -> Void)?
    var onMagnifyDelta: ((CGFloat) -> Void)?
    var onMosaicDeletedFeedback: (() -> Void)?

    private var dragAction: DragAction = .none
    private var mosaicStart: NSPoint = .zero
    private var activeMosaicRect: CGRect?

    override init(frame frameRect: NSRect) {
        imageView = NSImageView(frame: NSRect(origin: .zero, size: frameRect.size))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]

        overlayHost = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        overlayHost.autoresizingMask = [.width, .height]
        overlayHost.wantsLayer = true
        overlayHost.layer?.backgroundColor = NSColor.clear.cgColor
        overlayHost.layer?.isOpaque = false

        super.init(frame: frameRect)
        addSubview(imageView)
        addSubview(overlayHost)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        overlayHost.frame = bounds
        rebuildOverlayLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        imageView.layer?.borderColor = NSColor.separatorColor.cgColor
        rebuildOverlayLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        imageView.wantsLayer = true
        imageView.layer?.borderWidth = 1
        imageView.layer?.borderColor = NSColor.separatorColor.cgColor
        rebuildOverlayLayers()
    }

    var edits: SegmentEdits {
        SegmentEdits(topTrimRatio: topTrimRatio, bottomTrimRatio: bottomTrimRatio, mosaicRects: mosaicRects)
    }

    func applyEdits(_ edits: SegmentEdits) {
        topTrimRatio = canTrimTop ? edits.topTrimRatio : 0
        bottomTrimRatio = canTrimBottom ? edits.bottomTrimRatio : 0
        mosaicRects = edits.mosaicRects
        activeMosaicRect = nil
        dragAction = .none
        rebuildOverlayLayers()
    }

    func resetEdits() {
        applyEdits(SegmentEdits())
    }

    override func magnify(with event: NSEvent) {
        guard isInteractionEnabled else { return }
        onMagnifyDelta?(event.magnification)
    }

    private func hitTestMosaicIndex(at p: NSPoint) -> Int? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        for (idx, norm) in mosaicRects.enumerated().reversed() {
            let h = norm.height * bounds.height
            let r = CGRect(
                x: norm.minX * bounds.width,
                y: bounds.height - (norm.minY * bounds.height) - h,
                width: norm.width * bounds.width,
                height: h
            ).insetBy(dx: -3, dy: -3)
            if r.contains(p) { return idx }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractionEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.width > 1, bounds.height > 1 else { return }

        if trimMode {
            let topLineY = (1 - topTrimRatio) * bounds.height
            let bottomLineY = bottomTrimRatio * bounds.height
            if abs(p.y - topLineY) <= 18 {
                if canTrimTop {
                    preDragEditsSnapshot = edits
                    dragAction = .trimTop
                } else {
                    onLockedTrimTapped?("多段接缝已锁定防断层，仅首段可裁切顶部")
                }
                return
            }
            if abs(p.y - bottomLineY) <= 18 {
                if canTrimBottom {
                    preDragEditsSnapshot = edits
                    dragAction = .trimBottom
                } else {
                    onLockedTrimTapped?("多段接缝已锁定防断层，仅末段可裁切底部")
                }
                return
            }
        }

        if mosaicMode {
            preDragEditsSnapshot = edits
            dragAction = .mosaic
            mosaicStart = p
            activeMosaicRect = CGRect(origin: p, size: .zero)
            rebuildOverlayLayers()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragAction != .none, bounds.width > 1, bounds.height > 1 else { return }
        autoscroll(with: event)
        let p = convert(event.locationInWindow, from: nil)
        let clampedX = min(max(0, p.x), bounds.width)
        let clampedY = min(max(0, p.y), bounds.height)

        switch dragAction {
        case .trimTop:
            let maxTop = max(0, 0.90 - bottomTrimRatio)
            topTrimRatio = min(maxTop, max(0, (bounds.height - clampedY) / bounds.height))
        case .trimBottom:
            let maxBottom = max(0, 0.90 - topTrimRatio)
            bottomTrimRatio = min(maxBottom, max(0, clampedY / bounds.height))
        case .mosaic:
            let x = min(mosaicStart.x, clampedX)
            let y = min(mosaicStart.y, clampedY)
            activeMosaicRect = CGRect(x: x, y: y, width: abs(clampedX - mosaicStart.x), height: abs(clampedY - mosaicStart.y))
        case .none:
            break
        }
        let now = CACurrentMediaTime()
        if now - lastDragRebuildTime >= 0.014 {
            lastDragRebuildTime = now
            rebuildOverlayLayers()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let priorSnapshot = preDragEditsSnapshot
        preDragEditsSnapshot = nil

        if dragAction == .mosaic {
            let dragDist = hypot(p.x - mosaicStart.x, p.y - mosaicStart.y)
            if dragDist < 6, let hitIdx = hitTestMosaicIndex(at: p) {
                if let snap = priorSnapshot { onWillCommitEdit?(snap) }
                let removed = mosaicRects.remove(at: hitIdx)
                mosaicPatchCache.removeValue(forKey: MosaicRectKey(removed))
                activeMosaicRect = nil
                dragAction = .none
                rebuildOverlayLayers()
                onEditChanged?()
                onMosaicDeletedFeedback?()
                return
            }
            if let rect = activeMosaicRect, rect.width >= 8, rect.height >= 6, bounds.width > 1, bounds.height > 1 {
                if let snap = priorSnapshot { onWillCommitEdit?(snap) }
                let norm = CGRect(
                    x: rect.minX / bounds.width,
                    y: (bounds.height - rect.maxY) / bounds.height,
                    width: rect.width / bounds.width,
                    height: rect.height / bounds.height
                )
                mosaicRects.append(norm)
                onEditChanged?()
            }
        } else if dragAction == .trimTop || dragAction == .trimBottom {
            if let snap = priorSnapshot, snap != edits {
                onWillCommitEdit?(snap)
                onEditChanged?()
            }
        }
        activeMosaicRect = nil
        dragAction = .none
        rebuildOverlayLayers()
    }

    private func makePixelatedMosaicLayer(frame: CGRect, norm: CGRect) -> CALayer {
        let layer = CALayer()
        layer.frame = frame
        layer.cornerRadius = 4
        layer.masksToBounds = true
        if let base = cgImage {
            let key = MosaicRectKey(norm)
            let patch: CGImage?
            if let cached = mosaicPatchCache[key] {
                patch = cached
            } else if let created = makePixelatedMosaicPatch(from: base, normRect: norm) {
                mosaicPatchCache[key] = created
                patch = created
            } else {
                patch = nil
            }
            layer.contents = patch
            layer.magnificationFilter = .nearest
        }
        if layer.contents == nil {
            layer.backgroundColor = NSColor.darkGray.withAlphaComponent(0.92).cgColor
        }
        layer.borderWidth = mosaicMode ? 1.0 : 0.5
        layer.borderColor = (mosaicMode
            ? NSColor.controlAccentColor.withAlphaComponent(0.65)
            : NSColor.white.withAlphaComponent(0.24)).cgColor
        return layer
    }

    private func makeActiveMosaicSelectionLayer(frame: CGRect) -> CALayer {
        let layer = CALayer()
        layer.frame = frame
        layer.cornerRadius = 4
        layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        layer.borderWidth = 1.5
        layer.borderColor = NSColor.controlAccentColor.cgColor
        return layer
    }

    private func makeBadgeLayer(text: String, bgColor: NSColor, textColor: NSColor, origin: CGPoint) -> CALayer {
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let ts = (text as NSString).size(withAttributes: attrs)
        let w = ts.width + 14
        let h = ts.height + 5

        let bg = CALayer()
        bg.frame = CGRect(x: origin.x, y: origin.y, width: w, height: h)
        bg.backgroundColor = bgColor.cgColor
        bg.cornerRadius = h / 2

        let tl = CATextLayer()
        tl.string = text
        tl.font = font
        tl.fontSize = 10.5
        tl.foregroundColor = textColor.cgColor
        tl.alignmentMode = .center
        tl.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        tl.frame = CGRect(x: 0, y: 2, width: w, height: ts.height + 1)
        bg.addSublayer(tl)
        return bg
    }

    /// 用轻量 CALayer 增量重建所有编辑/标注层，空态直接隐藏 overlayHost（零合成开销）。
    private func rebuildOverlayLayers() {
        guard let rootLayer = overlayHost.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        rootLayer.sublayers?.forEach { $0.removeFromSuperlayer() }

        let needsOverlay = trimMode || topTrimRatio > 0.001 || bottomTrimRatio > 0.001 || !mosaicRects.isEmpty || activeMosaicRect != nil
        overlayHost.isHidden = !needsOverlay
        guard needsOverlay, bounds.width > 1, bounds.height > 1 else { return }

        // 1. 自适应底色大块像素化马赛克层
        if !mosaicRects.isEmpty || activeMosaicRect != nil {
            for norm in mosaicRects {
                let h = norm.height * bounds.height
                let r = CGRect(
                    x: norm.minX * bounds.width,
                    y: bounds.height - (norm.minY * bounds.height) - h,
                    width: norm.width * bounds.width,
                    height: h
                )
                rootLayer.addSublayer(makePixelatedMosaicLayer(frame: r, norm: norm))
            }
            if let active = activeMosaicRect, active.width > 2, active.height > 2 {
                rootLayer.addSublayer(makeActiveMosaicSelectionLayer(frame: active))
            }
        }

        // 2. 头尾裁剪暗幕与蓝色拖拽手柄
        let topLineY = (1 - topTrimRatio) * bounds.height
        let bottomLineY = bottomTrimRatio * bounds.height
        if topTrimRatio > 0.001 {
            let curtain = CALayer()
            curtain.frame = CGRect(x: 0, y: topLineY, width: bounds.width, height: bounds.height - topLineY)
            curtain.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            rootLayer.addSublayer(curtain)
        }
        if bottomTrimRatio > 0.001 {
            let curtain = CALayer()
            curtain.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bottomLineY)
            curtain.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            rootLayer.addSublayer(curtain)
        }
        if trimMode {
            let totalPx = cgImage?.height ?? 0
            let addTrimHandle: (CGFloat, String, Bool) -> Void = { y, text, unlocked in
                let lineColor = unlocked ? NSColor.controlAccentColor : NSColor.secondaryLabelColor.withAlphaComponent(0.55)
                let bar = CALayer()
                bar.frame = CGRect(x: 0, y: y - 1, width: self.bounds.width, height: 2)
                bar.backgroundColor = lineColor.cgColor
                rootLayer.addSublayer(bar)

                let badgeBg = unlocked ? NSColor.controlAccentColor : NSColor.black.withAlphaComponent(0.68)
                let badge = self.makeBadgeLayer(text: text, bgColor: badgeBg, textColor: .white, origin: .zero)
                badge.frame.origin = CGPoint(
                    x: (self.bounds.width - badge.frame.width) / 2,
                    y: min(max(2, y - badge.frame.height / 2), self.bounds.height - badge.frame.height - 2)
                )
                rootLayer.addSublayer(badge)
            }
            let topLabel = canTrimTop
                ? "↕ 裁切顶部 (\(Int((topTrimRatio * CGFloat(totalPx)).rounded())) px)"
                : "接缝已锁定（仅首段可裁顶）"
            let bottomLabel = canTrimBottom
                ? "↕ 裁切底部 (\(Int((bottomTrimRatio * CGFloat(totalPx)).rounded())) px)"
                : "接缝已锁定（仅末段可裁底）"
            addTrimHandle(topLineY, topLabel, canTrimTop)
            addTrimHandle(bottomLineY, bottomLabel, canTrimBottom)
        }
    }
}

/// 2×3 拖拽抓手圆点视图，提供明确的“可抓起拖动”视觉暗示。
private final class DragGripDotsView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 8, height: 14) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.tertiaryLabelColor.setFill()
        let dot: CGFloat = 2.0
        let xs: [CGFloat] = [1.0, 5.0]
        let ys: [CGFloat] = [2.0, 6.0, 10.0]
        for x in xs {
            for y in ys {
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: dot, height: dot)).fill()
            }
        }
    }
}

/// 底栏新版原生「拖到其他应用」拖拽手柄：带抓手圆点、实时长图迷你缩略图、小手光标与单击引导 Popover。
final class DragExportChip: NSView, NSDraggingSource {
    var onPrepareDragFile: (() -> URL?)?
    var onDragCompleted: (() -> Void)?
    var isDragEnabled = true {
        didSet {
            alphaValue = isDragEnabled ? 1.0 : 0.45
        }
    }

    private let borderLayer = CAShapeLayer()
    private let thumbView = NSImageView()
    private let label = NSTextField(labelWithString: "拖到其他应用")
    private var thumbnailImage: NSImage?
    private var isHovered = false
    private var mouseDownPoint: NSPoint = .zero
    private var didStartDrag = false
    private var guidePopover: NSPopover?
    private var guideDismissWork: DispatchWorkItem?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        setAccessibilityLabel("按住拖到其他应用发送长图")
        toolTip = "按住不放，拖到微信、飞书、Notion 或桌面直接发图"

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1.25
        layer?.addSublayer(borderLayer)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let grip = DragGripDotsView(frame: .zero)
        grip.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(grip)

        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 3
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.borderWidth = 0.5
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            thumbView.widthAnchor.constraint(equalToConstant: 16),
            thumbView.heightAnchor.constraint(equalToConstant: 20),
        ])
        stack.addArrangedSubview(thumbView)

        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .labelColor
        stack.addArrangedSubview(label)

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    func updateThumbnail(_ image: NSImage?) {
        thumbnailImage = image
        thumbView.image = image
        updateColors()
    }

    func setTitle(_ text: String) {
        label.stringValue = text
    }

    override func layout() {
        super.layout()
        borderLayer.frame = bounds
        let insetRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        borderLayer.path = CGPath(roundedRect: insetRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isHovered {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.16 : 0.08).cgColor
            borderLayer.strokeColor = NSColor.controlAccentColor.cgColor
            borderLayer.lineDashPattern = nil
        } else {
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.controlBackgroundColor).cgColor
            borderLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
            borderLayer.lineDashPattern = [4, 3]
        }
        thumbView.layer?.backgroundColor = (thumbnailImage == nil
            ? NSColor.controlAccentColor.withAlphaComponent(0.18)
            : NSColor.clear).cgColor
        thumbView.layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.14)).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        guard isDragEnabled else { return }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragEnabled, !didStartDrag else { return }
        let cur = convert(event.locationInWindow, from: nil)
        if hypot(cur.x - mouseDownPoint.x, cur.y - mouseDownPoint.y) < 4 { return }

        dismissGuidePopover()
        didStartDrag = true
        guard let url = onPrepareDragFile?() else {
            didStartDrag = false
            NSCursor.openHand.set()
            return
        }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let preview = makeDragPreviewImage(fileName: url.lastPathComponent)
        item.setDraggingFrame(NSRect(origin: .zero, size: preview.size), contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.openHand.set()
        if !didStartDrag {
            showGuidePopover()
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        didStartDrag = false
        NSCursor.arrow.set()
        if operation != [] {
            onDragCompleted?()
        }
    }

    private func showGuidePopover() {
        dismissGuidePopover()
        let vc = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 236, height: 64))

        let title = NSTextField(labelWithString: "按住不放并向外拖动")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false

        let body = NSTextField(wrappingLabelWithString: "直接拖进微信、飞书、Notion 或桌面松手即可发图，无需先保存。")
        body.font = .systemFont(ofSize: 11)
        body.textColor = .secondaryLabelColor
        body.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(title)
        container.addSubview(body)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            title.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])
        vc.view = container

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = vc
        popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        guidePopover = popover

        let work = DispatchWorkItem { [weak self] in self?.dismissGuidePopover() }
        guideDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
    }

    private func dismissGuidePopover() {
        guideDismissWork?.cancel()
        guideDismissWork = nil
        guidePopover?.performClose(nil)
        guidePopover = nil
    }

    /// 生成拖拽跟随卡片：迷你长图缩略图 + 文件名，视觉反馈远优于通用文件图标。
    private func makeDragPreviewImage(fileName: String) -> NSImage {
        let size = NSSize(width: 210, height: 38)
        return NSImage(size: size, flipped: false) { rect in
            let cardRect = rect.insetBy(dx: 1, dy: 1)
            let bgPath = NSBezierPath(roundedRect: cardRect, xRadius: 9, yRadius: 9)
            NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
            bgPath.fill()
            NSColor.controlAccentColor.setStroke()
            bgPath.lineWidth = 1.5
            bgPath.stroke()

            let thumbRect = NSRect(x: 8, y: 6, width: 20, height: 26)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: thumbRect, xRadius: 3, yRadius: 3).addClip()
            if let thumb = self.thumbnailImage {
                thumb.draw(in: thumbRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                NSColor.controlAccentColor.withAlphaComponent(0.25).setFill()
                thumbRect.fill()
            }
            NSGraphicsContext.restoreGraphicsState()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
            let displayName = fileName.count > 24 ? String(fileName.prefix(23)) + "…" : fileName
            (displayName as NSString).draw(in: NSRect(x: 35, y: 11, width: 166, height: 16), withAttributes: attrs)
            return true
        }
    }
}

/// 预览窗口原生 NSToolbar 代理（统一标题栏风格）。
@MainActor
private final class PreviewToolbarDelegate: NSObject, NSToolbarDelegate {
    static let segItemID = NSToolbarItem.Identifier("segments")
    static let zoomItemID = NSToolbarItem.Identifier("zoom")
    static let toolsItemID = NSToolbarItem.Identifier("tools")

    let segmentView: NSView
    let zoomControl: NSSegmentedControl
    let toolsView: NSView

    init(segmentView: NSView, zoomControl: NSSegmentedControl, toolsView: NSView) {
        self.segmentView = segmentView
        self.zoomControl = zoomControl
        self.toolsView = toolsView
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.segItemID, .flexibleSpace, Self.zoomItemID, .flexibleSpace, Self.toolsItemID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.zoomItemID, .flexibleSpace, Self.toolsItemID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.segItemID:
            item.view = segmentView
            item.label = "分段"
        case Self.zoomItemID:
            item.view = zoomControl
            item.label = "缩放"
        case Self.toolsItemID:
            item.view = toolsView
            item.label = "编辑工具"
        default:
            return nil
        }
        return item
    }
}

/// 在后台线程应用头尾裁剪与马赛克打码，生成最终导出/复制用 CGImage。
/// 无编辑时原样返回 `base`；有编辑但渲染失败时返回 `nil`（绝不静默回退未脱敏原图）。
func renderEditedImage(_ base: CGImage, topTrimRatio: CGFloat, bottomTrimRatio: CGFloat, mosaicRects: [CGRect]) -> CGImage? {
    let hasTrim = topTrimRatio > 0.001 || bottomTrimRatio > 0.001
    let hasMosaic = !mosaicRects.isEmpty
    guard hasTrim || hasMosaic else { return base }

    let origW = base.width
    let origH = base.height
    guard origW > 0, origH > 0 else { return nil }
    let cropTop = min(origH - 1, max(0, Int((CGFloat(origH) * topTrimRatio).rounded())))
    let cropBottom = min(origH - cropTop - 1, max(0, Int((CGFloat(origH) * bottomTrimRatio).rounded())))
    let outH = max(1, origH - cropTop - cropBottom)

    let primaryCS = base.colorSpace ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: origW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: primaryCS, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        ?? CGContext(data: nil, width: origW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    guard let ctx else {
        return nil
    }

    // CoreGraphics 原点在左下角：将原图按裁剪偏移绘入目标画布
    let drawRect = CGRect(x: 0, y: -CGFloat(cropBottom), width: CGFloat(origW), height: CGFloat(origH))
    ctx.draw(base, in: drawRect)

    // 烘焙不可逆像素化脱敏块（mosaicRects 为原图左上原点归一化坐标；任一打码块生成失败均中止导出，绝不泄漏原图）
    if hasMosaic {
        ctx.interpolationQuality = .none
        for norm in mosaicRects {
            guard let patch = makePixelatedMosaicPatch(from: base, normRect: norm) else {
                return nil
            }
            let x0 = Int((norm.minX * CGFloat(origW)).rounded())
            let yTop = Int((norm.minY * CGFloat(origH)).rounded()) - cropTop
            let w = max(1, Int((norm.width * CGFloat(origW)).rounded()))
            let h = max(1, Int((norm.height * CGFloat(origH)).rounded()))
            let cgY = outH - yTop - h
            let fullRect = CGRect(x: x0, y: cgY, width: w, height: h)
            guard fullRect.intersects(CGRect(x: 0, y: 0, width: origW, height: outH)) else { continue }
            ctx.draw(patch, in: fullRect)
        }
    }
    return ctx.makeImage()
}

// 大图编码在后台线程执行，避免阻塞主线程（供分段封存与导出共用）。
func encodePNG(_ image: CGImage, to url: URL) -> Bool {
    encodeImage(image, format: .png, to: url)
}

func encodeImage(_ image: CGImage, format: ExportFormat, to url: URL) -> Bool {
    if format == .pdf {
        return encodeMultiPagePDF(images: [image], to: url)
    }
    let typeID: CFString = (format == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier) as CFString
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, typeID, 1, nil) else { return false }
    if format == .jpeg {
        let options = [kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
    } else {
        CGImageDestinationAddImage(destination, image, nil)
    }
    return CGImageDestinationFinalize(destination)
}

/// 流式按段写入多页 PDF：每段在独立 autoreleasepool 内按需加载、分页绘制并立即释放，
/// 避免满配多段长图同时驻留内存导致数 GB 峰值；任一段加载、渲染或裁剪失败均中止并清理不完整文件。
func encodeMultiPagePDFStreaming(segmentCount: Int, to url: URL, loadSegment: (Int) -> CGImage?) -> Bool {
    guard segmentCount > 0,
          let consumer = CGDataConsumer(url: url as CFURL) else { return false }
    var dummyBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    guard let pdf = CGContext(consumer: consumer, mediaBox: &dummyBox, nil) else { return false }

    var wroteAnyPage = false
    for idx in 0..<segmentCount {
        let segmentOK: Bool = autoreleasepool {
            guard let img = loadSegment(idx), img.width > 0, img.height > 0 else {
                return false
            }
            let w = img.width
            let h = img.height
            let pagePixelH = max(w, Int((Double(w) * 1.414).rounded()))
            var yOffset = 0
            while yOffset < h {
                let sliceH = min(pagePixelH, h - yOffset)
                let cropRect = CGRect(x: 0, y: yOffset, width: w, height: sliceH)
                guard let slice = img.cropping(to: cropRect) else {
                    return false
                }
                let pageW: CGFloat = 595
                let pageH = pageW * CGFloat(sliceH) / CGFloat(w)
                var box = CGRect(x: 0, y: 0, width: pageW, height: pageH)
                pdf.beginPage(mediaBox: &box)
                pdf.draw(slice, in: box)
                pdf.endPage()
                wroteAnyPage = true
                yOffset += sliceH
            }
            return true
        }
        if !segmentOK {
            pdf.closePDF()
            try? FileManager.default.removeItem(at: url)
            return false
        }
    }
    pdf.closePDF()
    if !wroteAnyPage {
        try? FileManager.default.removeItem(at: url)
        return false
    }
    return true
}

/// 将一张或多张超长图按 A4 比例（高≈宽×1.414）自动分页导出为清晰多页 PDF。
func encodeMultiPagePDF(images: [CGImage], to url: URL) -> Bool {
    encodeMultiPagePDFStreaming(segmentCount: images.count, to: url) { images[$0] }
}

private func encodePNGData(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
}

/// 保存弹窗底部的格式切换附件视图，切换时即时联动扩展名与提示文案。
@MainActor
private final class SaveFormatAccessory: NSObject {
    let view: NSView
    private(set) var format: ExportFormat
    private weak var panel: NSSavePanel?
    private let onFormatChanged: (ExportFormat, NSSavePanel) -> Void

    init(initial: ExportFormat, panel: NSSavePanel, onFormatChanged: @escaping (ExportFormat, NSSavePanel) -> Void) {
        self.format = initial
        self.panel = panel
        self.onFormatChanged = onFormatChanged

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 38))
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "保存格式：")
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor

        let seg = NSSegmentedControl(labels: ["JPEG（高清）", "PNG（无损）", "PDF（多页）"], trackingMode: .selectOne, target: nil, action: nil)
        seg.selectedSegment = initial == .jpeg ? 0 : (initial == .png ? 1 : 2)
        seg.controlSize = .regular

        stack.addArrangedSubview(label)
        stack.addArrangedSubview(seg)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        self.view = container
        super.init()
        seg.target = self
        seg.action = #selector(changed(_:))
    }

    @objc private func changed(_ sender: NSSegmentedControl) {
        let next: ExportFormat = sender.selectedSegment == 1 ? .png : (sender.selectedSegment == 2 ? .pdf : .jpeg)
        guard next != format, let panel else { return }
        format = next
        onFormatChanged(next, panel)
    }
}

// 结果合成、原生 Toolbar 预览、头尾裁剪、打码、拖拽出图与保存。
extension App: NSWindowDelegate {
    func stitchImage() -> CGImage? {
        if let cached = cachedStitchedImage { return cached }
        let allParts = stitcher.allParts()
        guard !allParts.isEmpty, totalHeight > 0, let result = stitchParts(allParts) else { return nil }
        cachedStitchedImage = result
        return result
    }

    func updatePreviewSaveButtonTitle() {
        let fmt = exportFormat.shortLabel
        let count = segmentCount
        let prefix = deliveryState == .saved ? "再次保存" : "保存"
        if exportFormat == .pdf {
            previewSaveButton?.title = "\(prefix) PDF…"
        } else {
            previewSaveButton?.title = count > 1 ? "\(prefix) \(count) 段 \(fmt)…" : "\(prefix) \(fmt)…"
        }
        previewFormatPopup?.selectItem(withTag: exportFormat == .jpeg ? 0 : (exportFormat == .png ? 1 : 2))
        updatePreviewDragChipLabel()
    }

    func updatePreviewDragChipLabel() {
        let count = segmentCount
        if exportFormat == .pdf {
            previewDragChip?.setTitle(count > 1 ? "拖出完整 PDF" : "拖出 PDF")
            previewDragChip?.toolTip = count > 1
                ? "按住拖到微信、飞书或桌面，直接导出合并后的多页 PDF"
                : "按住拖到微信、飞书或桌面，直接导出多页 PDF"
        } else if count > 1 {
            previewDragChip?.setTitle("拖出第 \(currentSegmentIndex + 1)/\(count) 段")
            previewDragChip?.toolTip = "按住拖出当前第 \(currentSegmentIndex + 1) 段 \(exportFormat.shortLabel) 图片"
        } else {
            previewDragChip?.setTitle("拖到其他应用")
            previewDragChip?.toolTip = "按住不放，拖到微信、飞书、Notion 或桌面直接发图"
        }
    }

    func markSegmentDelivered(_ index: Int) {
        deliveredSegments.insert(index)
        if deliveryState != .saved && (segmentCount <= 1 || deliveredSegments.count >= segmentCount) {
            deliveryState = .delivered
        }
        updatePreviewMetaLabels()
        buildStatusMenu()
    }

    func markAllSegmentsDelivered(asSaved: Bool = false) {
        if segmentCount > 0 {
            deliveredSegments = Set(0..<segmentCount)
        }
        if asSaved {
            deliveryState = .saved
            dismissFloatingThumbnail(silent: true)
        } else if deliveryState != .saved {
            deliveryState = .delivered
        }
        updatePreviewSaveButtonTitle()
        updatePreviewMetaLabels()
        buildStatusMenu()
    }

    func retainTempDragFile(_ url: URL) {
        if !recentTempDragURLs.contains(url) {
            recentTempDragURLs.append(url)
        }
        // 保留最近 12 个已拖出或预编码临时文件，防止微信/飞书异步读盘期间切段或重截导致源文件被删。
        while recentTempDragURLs.count > 12 {
            let oldest = recentTempDragURLs.removeFirst()
            if oldest != previewTempDragURL {
                try? FileManager.default.removeItem(at: oldest)
            }
        }
    }

    func sanitizedEdits(for index: Int, count: Int, from map: [Int: SegmentEdits]) -> SegmentEdits {
        var edit = map[index] ?? SegmentEdits()
        if count > 1 {
            if index > 0 { edit.topTrimRatio = 0 }
            if index + 1 < count { edit.bottomTrimRatio = 0 }
        }
        return edit
    }

    func targetPreviewScreen() -> NSScreen? {
        if !captureScreenFrame.isEmpty {
            let center = NSPoint(x: captureScreenFrame.midX, y: captureScreenFrame.midY)
            if let hit = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return hit
            }
            if let overlap = NSScreen.screens.first(where: { $0.frame.intersects(captureScreenFrame) }) {
                return overlap
            }
        }
        return NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func previewCanvasColor() -> NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(srgbRed: 0.11, green: 0.115, blue: 0.125, alpha: 1)
            }
            return NSColor(srgbRed: 0.91, green: 0.92, blue: 0.94, alpha: 1)
        }
    }

    /// 读取指定分段（0-based）的 CGImage：已落盘分段按需从临时 PNG 解码，末段复用内存缓存。
    func loadSegmentImage(at index: Int) -> CGImage? {
        if index >= 0 && index < sealedSegments.count {
            let url = sealedSegments[index].fileURL
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        return stitchImage()
    }

    private func updatePreviewMetaLabels() {
        guard let canvas = previewCanvas, let img = canvas.cgImage else { return }
        let trimTopPx = Int((canvas.topTrimRatio * CGFloat(img.height)).rounded())
        let trimBottomPx = Int((canvas.bottomTrimRatio * CGFloat(img.height)).rounded())
        let effH = max(1, img.height - trimTopPx - trimBottomPx)
        let isEdited = trimTopPx > 0 || trimBottomPx > 0 || !canvas.mosaicRects.isEmpty
        let count = segmentCount
        let editSuffix = isEdited ? " · 已编辑" : ""
        let sizeText = count > 1
            ? "第 \(currentSegmentIndex + 1)/\(count) 段 · \(img.width) × \(effH) px\(editSuffix)"
            : "\(img.width) × \(effH) px\(editSuffix)"

        let statusDesc: String
        switch deliveryState {
        case .saved:
            statusDesc = "✓ 已保存"
        case .delivered:
            statusDesc = "✓ 已复制/拖出"
        case .unexported:
            if count > 1 && !deliveredSegments.isEmpty {
                statusDesc = "已导出 \(deliveredSegments.count)/\(count) 段"
            } else {
                statusDesc = stopReason.isEmpty ? "待导出" : stopReason
            }
        }
        // 将尺寸与状态迁入 macOS 原生统一标题栏 subtitle，彻底释放底栏横向空间。
        previewWindow?.subtitle = "\(sizeText)  ·  \(statusDesc)"
        previewSizeLabel?.stringValue = sizeText
        previewReasonLabel?.stringValue = statusDesc
        updatePreviewUndoRedoButtons()
        updatePreviewContextBanner()
    }

    func resetPreviewUndoHistory() {
        previewUndoStacks.removeAll()
        previewRedoStacks.removeAll()
        updatePreviewUndoRedoButtons()
    }

    private func recordUndoSnapshot(_ snapshot: SegmentEdits) {
        var stack = previewUndoStacks[currentSegmentIndex] ?? []
        stack.append(snapshot)
        if stack.count > 40 { stack.removeFirst() }
        previewUndoStacks[currentSegmentIndex] = stack
        previewRedoStacks[currentSegmentIndex] = []
        updatePreviewUndoRedoButtons()
    }

    private func updatePreviewUndoRedoButtons() {
        let canUndo = !(previewUndoStacks[currentSegmentIndex]?.isEmpty ?? true)
        let canRedo = !(previewRedoStacks[currentSegmentIndex]?.isEmpty ?? true)
        previewUndoButton?.isHidden = !canUndo && !canRedo
        previewUndoButton?.isEnabled = canUndo
        previewRedoButton?.isHidden = !canRedo
        previewRedoButton?.isEnabled = canRedo
    }

    @objc private func undoPreviewEdit() {
        guard let canvas = previewCanvas, !previewLoadingSegment,
              var stack = previewUndoStacks[currentSegmentIndex],
              let prev = stack.popLast() else { return }
        previewUndoStacks[currentSegmentIndex] = stack
        var redo = previewRedoStacks[currentSegmentIndex] ?? []
        redo.append(canvas.edits)
        previewRedoStacks[currentSegmentIndex] = redo
        canvas.applyEdits(prev)
        handlePreviewEditChanged()
    }

    @objc private func redoPreviewEdit() {
        guard let canvas = previewCanvas, !previewLoadingSegment,
              var redo = previewRedoStacks[currentSegmentIndex],
              let next = redo.popLast() else { return }
        previewRedoStacks[currentSegmentIndex] = redo
        var undo = previewUndoStacks[currentSegmentIndex] ?? []
        undo.append(canvas.edits)
        previewUndoStacks[currentSegmentIndex] = undo
        canvas.applyEdits(next)
        handlePreviewEditChanged()
    }

    @objc private func resetActiveToolEdits() {
        guard let canvas = previewCanvas, !previewLoadingSegment else { return }
        if canvas.trimMode && (canvas.topTrimRatio > 0.001 || canvas.bottomTrimRatio > 0.001) {
            recordUndoSnapshot(canvas.edits)
            canvas.applyEdits(SegmentEdits(topTrimRatio: 0, bottomTrimRatio: 0, mosaicRects: canvas.mosaicRects))
            handlePreviewEditChanged()
        } else if canvas.mosaicMode && !canvas.mosaicRects.isEmpty {
            recordUndoSnapshot(canvas.edits)
            canvas.applyEdits(SegmentEdits(topTrimRatio: canvas.topTrimRatio, bottomTrimRatio: canvas.bottomTrimRatio, mosaicRects: []))
            handlePreviewEditChanged()
        }
    }

    @objc private func exitActivePreviewToolMode() {
        previewCanvas?.trimMode = false
        previewCanvas?.mosaicMode = false
        previewTrimButton?.state = .off
        previewMosaicButton?.state = .off
        updatePreviewContextBanner()
    }

    private func updatePreviewContextBanner() {
        guard let banner = previewContextBanner, let canvas = previewCanvas else { return }
        if canvas.trimMode {
            let canTop = canvas.canTrimTop
            let canBottom = canvas.canTrimBottom
            if !canTop && !canBottom {
                previewContextLabel?.stringValue = "当前为中间分段（首尾拼接接缝已锁定防断层），请切至首段或末段裁剪"
            } else if !canBottom {
                previewContextLabel?.stringValue = "✂ 首段裁剪：拖动顶部蓝线修剪（底边接缝已锁定） · ⌘Z 撤销 · Esc 完成"
            } else if !canTop {
                previewContextLabel?.stringValue = "✂ 末段裁剪：拖动底部蓝线修剪（顶边接缝已锁定） · ⌘Z 撤销 · Esc 完成"
            } else {
                previewContextLabel?.stringValue = "✂ 拖动图片顶/底部蓝线修剪头尾 · ⌘Z 撤销 · Esc 完成"
            }
            previewContextResetBtn?.title = "重置裁剪"
            previewContextResetBtn?.isHidden = (canvas.topTrimRatio <= 0.001 && canvas.bottomTrimRatio <= 0.001)
            banner.isHidden = false
        } else if canvas.mosaicMode {
            previewContextLabel?.stringValue = "▓ 拖框涂抹像素化打码 · 单击已有打码块可删除 · ⌘Z 撤销 · Esc 完成"
            previewContextResetBtn?.title = "清空打码"
            previewContextResetBtn?.isHidden = canvas.mosaicRects.isEmpty
            banner.isHidden = false
        } else {
            banner.isHidden = true
        }
    }

    private func scrollPreviewJump(toTop: Bool) {
        guard let scroll = previewScroll, let canvas = previewCanvas else { return }
        let clip = scroll.contentView
        let targetY = toTop ? max(0, canvas.frame.maxY - clip.bounds.height) : 0
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        scroll.reflectScrolledClipView(clip)
    }

    private func scrollPreviewByPage(up: Bool) {
        guard let scroll = previewScroll, let canvas = previewCanvas else { return }
        let clip = scroll.contentView
        let pageDelta = max(120, clip.bounds.height * 0.86)
        let maxY = max(0, canvas.frame.height - clip.bounds.height)
        let nextY = up ? min(maxY, clip.bounds.origin.y + pageDelta) : max(0, clip.bounds.origin.y - pageDelta)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: nextY))
        scroll.reflectScrolledClipView(clip)
    }

    @objc private func openInSystemPreview() {
        guard let url = prepareTempDragFile() else { return }
        if shouldMarkSaved(saveToken: previewLastPreparedDragToken, currentToken: captureSaveToken) {
            if previewLastPreparedDragIsFullPDF {
                markAllSegmentsDelivered(asSaved: false)
            } else {
                markSegmentDelivered(previewLastPreparedDragSegment)
            }
        }
        NSWorkspace.shared.open(url)
    }

    @objc func showPreview() {
        guard hasCapture, segmentCount > 0 else { return }
        dismissFloatingThumbnail(silent: true)
        let targetScreen = targetPreviewScreen()
        let visibleFrame = targetScreen?.visibleFrame
        if previewWindow == nil {
            let width: CGFloat, height: CGFloat
            if let vf = visibleFrame {
                width = max(680, min(880, vf.width - 40))
                height = max(480, min(1020, vf.height - 48))
            } else {
                width = 820; height = 820
            }
            let panel = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            panel.title = "截图预览"
            panel.toolbarStyle = .unified
            panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: min(680, width), height: min(460, height))
            panel.delegate = self
            panel.onCopy = { [weak self] in self?.copyToClipboard() }
            panel.onUndo = { [weak self] in self?.undoPreviewEdit() }
            panel.onRedo = { [weak self] in self?.redoPreviewEdit() }
            panel.onZoomStep = { [weak self] delta in self?.stepPreviewZoom(delta) }
            panel.onZoomReset = { [weak self] in self?.setPreviewZoom(.fitWidth) }
            panel.onSegmentStep = { [weak self] delta in self?.stepPreviewSegment(delta) }
            panel.onScrollJump = { [weak self] toTop in self?.scrollPreviewJump(toTop: toTop) }
            panel.onPageScroll = { [weak self] up in self?.scrollPreviewByPage(up: up) }
            panel.onEscapeStep = { [weak self] in
                guard let self, let canvas = previewCanvas else { return false }
                if canvas.trimMode || canvas.mosaicMode {
                    self.exitActivePreviewToolMode()
                    return true
                }
                return false
            }
            panel.onEscapeClose = { [weak self] in self?.notifyPreviewHidden() }

            // 1. 构建原生 NSToolbar 顶栏控件
            let segStack = NSStackView()
            segStack.orientation = .horizontal
            segStack.alignment = .centerY
            segStack.spacing = 4
            let prevBtn = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "上一段")!, target: self, action: #selector(prevPreviewSegment))
            prevBtn.bezelStyle = .texturedRounded
            prevBtn.controlSize = .small
            let segLabel = NSTextField(labelWithString: "1/1")
            segLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
            segLabel.textColor = .labelColor
            let nextBtn = NSButton(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "下一段")!, target: self, action: #selector(nextPreviewSegment))
            nextBtn.bezelStyle = .texturedRounded
            nextBtn.controlSize = .small
            segStack.addArrangedSubview(prevBtn)
            segStack.addArrangedSubview(segLabel)
            segStack.addArrangedSubview(nextBtn)

            let zoom = NSSegmentedControl(labels: ["适应宽度", "100%", "200%"], trackingMode: .selectOne, target: self, action: #selector(zoomChanged(_:)))
            zoom.selectedSegment = 0
            zoom.controlSize = .small
            zoom.setAccessibilityLabel("预览缩放模式")

            let toolsStack = NSStackView()
            toolsStack.orientation = .horizontal
            toolsStack.alignment = .centerY
            toolsStack.spacing = 6

            let trimBtn = NSButton(title: "裁剪", target: self, action: #selector(toggleTrimMode))
            trimBtn.bezelStyle = .texturedRounded
            trimBtn.setButtonType(.pushOnPushOff)
            trimBtn.controlSize = .small
            trimBtn.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)
            trimBtn.imagePosition = .imageLeading
            trimBtn.toolTip = "拖动上下蓝线裁切多余的顶部或底部"
            trimBtn.setAccessibilityLabel("头尾裁剪模式")

            let mosaicBtn = NSButton(title: "打码", target: self, action: #selector(toggleMosaicMode))
            mosaicBtn.bezelStyle = .texturedRounded
            mosaicBtn.setButtonType(.pushOnPushOff)
            mosaicBtn.controlSize = .small
            mosaicBtn.image = NSImage(systemSymbolName: "checkerboard.rectangle", accessibilityDescription: nil)
            mosaicBtn.imagePosition = .imageLeading
            mosaicBtn.toolTip = "在长图上拖框遮挡敏感信息（⌘Z 撤销）"
            mosaicBtn.setAccessibilityLabel("马赛克打码模式")

            let undoBtn = NSButton(image: NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "撤销")!, target: self, action: #selector(undoPreviewEdit))
            undoBtn.bezelStyle = .texturedRounded
            undoBtn.controlSize = .small
            undoBtn.isHidden = true
            undoBtn.toolTip = "撤销上一步裁剪或打码（⌘Z）"

            let redoBtn = NSButton(image: NSImage(systemSymbolName: "arrow.uturn.forward", accessibilityDescription: "重做")!, target: self, action: #selector(redoPreviewEdit))
            redoBtn.bezelStyle = .texturedRounded
            redoBtn.controlSize = .small
            redoBtn.isHidden = true
            redoBtn.toolTip = "重做（⌘⇧Z）"

            toolsStack.addArrangedSubview(trimBtn)
            toolsStack.addArrangedSubview(mosaicBtn)
            toolsStack.addArrangedSubview(undoBtn)
            toolsStack.addArrangedSubview(redoBtn)

            let tbDelegate = PreviewToolbarDelegate(segmentView: segStack, zoomControl: zoom, toolsView: toolsStack)
            let toolbar = NSToolbar(identifier: "LongScreencapPreviewToolbar")
            toolbar.displayMode = .iconOnly
            toolbar.delegate = tbDelegate
            panel.toolbar = toolbar
            previewToolbarDelegate = tbDelegate

            let content = panel.contentView!

            // 2. 中性灰对比画布
            let scroll = NSScrollView(frame: content.bounds)
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = true
            scroll.backgroundColor = previewCanvasColor()
            scroll.translatesAutoresizingMaskIntoConstraints = false

            let canvas = PreviewCanvasView(frame: .zero)
            canvas.onWillCommitEdit = { [weak self] snap in
                self?.recordUndoSnapshot(snap)
            }
            canvas.onEditChanged = { [weak self] in
                self?.handlePreviewEditChanged()
            }
            canvas.onLockedTrimTapped = { [weak self] tip in
                self?.showToast(tip, symbol: "lock.fill", duration: 2.2)
            }
            canvas.onMagnifyDelta = { [weak self] delta in
                self?.applyTrackpadMagnification(delta: delta)
            }
            canvas.onMosaicDeletedFeedback = { [weak self] in
                self?.showToast("已移除该处打码（⌘Z 可恢复）", symbol: "arrow.uturn.backward", duration: 1.6)
            }
            scroll.documentView = canvas
            content.addSubview(scroll)

            // 2.5 裁剪/打码激活时悬停在画布顶部的上下文操作胶囊（不随长图滚走）
            let ctxBanner = AdaptiveEffectView(frame: .zero)
            ctxBanner.material = .hudWindow
            ctxBanner.blendingMode = .withinWindow
            ctxBanner.state = .active
            ctxBanner.wantsLayer = true
            ctxBanner.layer?.cornerRadius = 15
            ctxBanner.layer?.masksToBounds = true
            ctxBanner.layer?.borderWidth = 1
            ctxBanner.updateAdaptiveBorder()
            ctxBanner.isHidden = true
            ctxBanner.translatesAutoresizingMaskIntoConstraints = false

            let ctxStack = NSStackView()
            ctxStack.orientation = .horizontal
            ctxStack.alignment = .centerY
            ctxStack.spacing = 8
            ctxStack.translatesAutoresizingMaskIntoConstraints = false
            ctxBanner.addSubview(ctxStack)
            NSLayoutConstraint.activate([
                ctxStack.leadingAnchor.constraint(equalTo: ctxBanner.leadingAnchor, constant: 12),
                ctxStack.trailingAnchor.constraint(equalTo: ctxBanner.trailingAnchor, constant: -10),
                ctxStack.topAnchor.constraint(equalTo: ctxBanner.topAnchor, constant: 5),
                ctxStack.bottomAnchor.constraint(equalTo: ctxBanner.bottomAnchor, constant: -5),
            ])

            let ctxLabel = NSTextField(labelWithString: "")
            ctxLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            ctxLabel.textColor = .labelColor
            ctxStack.addArrangedSubview(ctxLabel)

            let ctxResetBtn = NSButton(title: "重置", target: self, action: #selector(resetActiveToolEdits))
            ctxResetBtn.bezelStyle = .rounded
            ctxResetBtn.controlSize = .small
            ctxStack.addArrangedSubview(ctxResetBtn)

            let ctxDoneBtn = NSButton(title: "完成", target: self, action: #selector(exitActivePreviewToolMode))
            ctxDoneBtn.bezelStyle = .rounded
            ctxDoneBtn.controlSize = .small
            ctxDoneBtn.bezelColor = .controlAccentColor
            ctxStack.addArrangedSubview(ctxDoneBtn)

            content.addSubview(ctxBanner)

            let divider = NSBox()
            divider.boxType = .separator
            divider.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(divider)

            // 4. 宽敞清爽的底栏（尺寸状态已迁入窗口标题栏 subtitle，底栏不再互相挤压）
            let footer = NSStackView(); footer.orientation = .horizontal; footer.alignment = .centerY; footer.spacing = 8
            footer.translatesAutoresizingMaskIntoConstraints = false

            let sizeLabel = NSTextField(labelWithString: "")
            let reasonLabel = NSTextField(labelWithString: "")

            let dragChip = DragExportChip(frame: .zero)
            dragChip.onPrepareDragFile = { [weak self] in self?.prepareTempDragFile() }
            dragChip.onDragCompleted = { [weak self] in
                guard let self else { return }
                guard shouldMarkSaved(saveToken: previewLastPreparedDragToken, currentToken: self.captureSaveToken) else { return }
                if previewLastPreparedDragIsFullPDF {
                    self.markAllSegmentsDelivered(asSaved: false)
                } else {
                    self.markSegmentDelivered(previewLastPreparedDragSegment)
                }
            }

            let openPreviewB = NSButton(title: "系统预览打开", target: self, action: #selector(openInSystemPreview))
            openPreviewB.bezelStyle = .rounded
            openPreviewB.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
            openPreviewB.imagePosition = .imageLeading
            openPreviewB.toolTip = "在 macOS「预览」中打开以添加箭头、文字批注或系统分享"

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let discardB = NSButton(title: "放弃", target: self, action: #selector(discardWithConfirmation))
            discardB.bezelStyle = .rounded
            discardB.setAccessibilityLabel("放弃当前截图")

            let recaptureB = NSButton(title: "重截", target: self, action: #selector(startNewCaptureWithConfirmation))
            recaptureB.bezelStyle = .rounded
            recaptureB.toolTip = "重新框选（未导出长图将先确认）"
            recaptureB.setAccessibilityLabel("重新框选截图")

            let copyB = NSButton(title: "复制", target: self, action: #selector(copyToClipboard))
            copyB.bezelStyle = .rounded
            copyB.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
            copyB.imagePosition = .imageLeading
            copyB.keyEquivalent = "c"
            copyB.keyEquivalentModifierMask = [.command]
            copyB.setAccessibilityLabel("复制长图到剪贴板")

            let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
            formatPopup.controlSize = .regular
            formatPopup.setAccessibilityLabel("选择导出格式")
            for (title, tag) in [("JPEG", 0), ("PNG", 1), ("PDF", 2)] {
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                it.tag = tag
                formatPopup.menu?.addItem(it)
            }
            formatPopup.target = self
            formatPopup.action = #selector(previewFormatChanged(_:))

            let saveB = NSButton(title: "保存 JPEG…", target: self, action: #selector(save))
            saveB.bezelStyle = .rounded
            saveB.bezelColor = .controlAccentColor
            saveB.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
            saveB.imagePosition = .imageLeading
            saveB.keyEquivalent = "s"
            saveB.keyEquivalentModifierMask = [.command]
            saveB.setAccessibilityLabel("保存截图")

            footer.addArrangedSubview(dragChip)
            footer.addArrangedSubview(openPreviewB)
            footer.addArrangedSubview(spacer)
            footer.addArrangedSubview(discardB)
            footer.addArrangedSubview(recaptureB)
            footer.addArrangedSubview(copyB)
            footer.addArrangedSubview(formatPopup)
            footer.addArrangedSubview(saveB)
            content.addSubview(footer)

            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
                ctxBanner.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                ctxBanner.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 10),
                ctxBanner.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -32),
                divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                divider.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
                footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
                footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
                footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            ])
            if let vf = visibleFrame {
                panel.setFrameOrigin(NSPoint(x: vf.midX - width / 2, y: vf.midY - height / 2))
            } else {
                panel.center()
            }
            previewWindow = panel
            previewCanvas = canvas
            previewScroll = scroll
            previewSizeLabel = sizeLabel
            previewReasonLabel = reasonLabel
            previewZoomControl = zoom
            previewFormatPopup = formatPopup
            previewSaveButton = saveB
            previewCopyButton = copyB
            previewTrimButton = trimBtn
            previewMosaicButton = mosaicBtn
            previewUndoButton = undoBtn
            previewRedoButton = redoBtn
            previewContextBanner = ctxBanner
            previewContextLabel = ctxLabel
            previewContextResetBtn = ctxResetBtn
            previewSegmentContainer = segStack
            previewSegmentPrevBtn = prevBtn
            previewSegmentNextBtn = nextBtn
            previewSegmentLabel = segLabel
            previewDragChip = dragChip
        }

        if previewWindow?.isVisible == true, previewCanvas?.cgImage != nil {
            updatePreviewSaveButtonTitle()
            updatePreviewMetaLabels()
            previewWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        if let panel = previewWindow, let vf = visibleFrame, !panel.isVisible {
            let targetW = max(680, min(880, vf.width - 40))
            let targetH = max(480, min(1020, vf.height - 48))
            let newOrigin = NSPoint(x: vf.midX - targetW / 2, y: vf.midY - targetH / 2)
            panel.setFrame(NSRect(origin: newOrigin, size: NSSize(width: targetW, height: targetH)), display: false)
        }

        previewZoom = .fitWidth
        previewZoomControl?.selectedSegment = 0
        previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
        previewCopyButton?.isEnabled = true
        previewTrimButton?.state = .off
        previewMosaicButton?.state = .off
        previewCanvas?.trimMode = false
        previewCanvas?.mosaicMode = false
        updatePreviewContextBanner()
        updatePreviewSaveButtonTitle()

        let clamped = min(max(0, currentSegmentIndex), max(0, segmentCount - 1))
        previewWindow?.contentView?.layoutSubtreeIfNeeded()
        displayPreviewSegment(at: clamped)
        previewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func syncCurrentSegmentEdits() {
        guard let canvas = previewCanvas, !previewLoadingSegment, previewLoadedSegmentIndex == currentSegmentIndex else { return }
        let edits = canvas.edits
        if edits.isEmpty {
            segmentEdits.removeValue(forKey: currentSegmentIndex)
        } else {
            segmentEdits[currentSegmentIndex] = edits
        }
    }

    private func handlePreviewEditChanged() {
        syncCurrentSegmentEdits()
        captureSaveToken &+= 1
        deliveredSegments.remove(currentSegmentIndex)
        if deliveryState != .unexported {
            deliveryState = .unexported
        }
        updatePreviewSaveButtonTitle()
        updatePreviewMetaLabels()
        buildStatusMenu()
        scheduleDragFilePrewarm()
    }

    private func notifyPreviewHidden() {
        if hasUnsavedCapture {
            showToast("已暂存到菜单栏（见顶部图标蓝点），随时可继续保存", symbol: "menubar.rectangle", duration: 2.8)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSPanel === previewWindow else { return }
        notifyPreviewHidden()
    }

    func refreshPreviewDragStateAfterFormatChange() {
        updatePreviewDragChipLabel()
        if previewWindow != nil, hasCapture {
            scheduleDragFilePrewarm()
        }
    }

    @objc private func previewFormatChanged(_ sender: NSPopUpButton) {
        let tag = sender.selectedTag()
        exportFormat = tag == 1 ? .png : (tag == 2 ? .pdf : .jpeg)
        UserDefaults.standard.set(exportFormat.rawValue, forKey: "exportFormat")
        updatePreviewSaveButtonTitle()
        refreshPreviewDragStateAfterFormatChange()
        buildStatusMenu()
    }

    @objc private func toggleTrimMode() {
        let on = previewTrimButton?.state == .on
        previewCanvas?.trimMode = on
        if on {
            previewMosaicButton?.state = .off
            previewCanvas?.mosaicMode = false
            autoScrollToNearestTrimLineIfHidden()
        }
        updatePreviewContextBanner()
    }

    /// 用户在长图腰部点击「裁剪」时，若顶/底裁切线均不在当前可视视口内，自动平滑滚向最近的可裁切端，消除“点了没反应”的困惑。
    private func autoScrollToNearestTrimLineIfHidden() {
        guard let scroll = previewScroll, let canvas = previewCanvas, canvas.bounds.height > 1 else { return }
        let visible = scroll.contentView.bounds
        let topLineY = (1 - canvas.topTrimRatio) * canvas.bounds.height
        let bottomLineY = canvas.bottomTrimRatio * canvas.bounds.height
        let topVisible = canvas.canTrimTop && visible.insetBy(dx: 0, dy: 12).contains(NSPoint(x: visible.midX, y: topLineY))
        let bottomVisible = canvas.canTrimBottom && visible.insetBy(dx: 0, dy: 12).contains(NSPoint(x: visible.midX, y: bottomLineY))
        guard !topVisible && !bottomVisible else { return }

        if canvas.canTrimTop && canvas.canTrimBottom {
            let distTop = abs(topLineY - visible.midY)
            let distBottom = abs(bottomLineY - visible.midY)
            scrollPreviewJump(toTop: distTop <= distBottom)
        } else if canvas.canTrimTop {
            scrollPreviewJump(toTop: true)
        } else if canvas.canTrimBottom {
            scrollPreviewJump(toTop: false)
        }
    }

    @objc private func toggleMosaicMode() {
        let on = previewMosaicButton?.state == .on
        previewCanvas?.mosaicMode = on
        if on {
            previewTrimButton?.state = .off
            previewCanvas?.trimMode = false
        }
        updatePreviewContextBanner()
    }

    private func applyPreviewImage(_ image: CGImage, at index: Int) {
        guard let scroll = previewScroll, let canvas = previewCanvas else { return }
        let count = segmentCount
        canvas.canTrimTop = (index == 0)
        canvas.canTrimBottom = (index + 1 >= count)
        let restoredEdits = sanitizedEdits(for: index, count: count, from: segmentEdits)
        canvas.cgImage = image
        canvas.applyEdits(restoredEdits)
        canvas.isInteractionEnabled = true
        updatePreviewUndoRedoButtons()

        updatePreviewMetaLabels()
        layoutPreview()
        // 非翻转坐标：滚动到长图最顶部（canvas.frame.maxY）
        let topY = max(0, canvas.frame.maxY - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: topY))
        scroll.reflectScrolledClipView(scroll.contentView)

        previewDragChip?.updateThumbnail(makeChipThumbnail(from: image))
        scheduleDragFilePrewarm()
    }

    /// 截取长图顶部区域生成轻量迷你缩略图，供底栏「拖到其他应用」手柄展示。
    private func makeChipThumbnail(from image: CGImage) -> NSImage {
        let cropH = min(image.height, max(1, Int(Double(image.width) * 1.25)))
        let sub = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: cropH)) ?? image
        return NSImage(cgImage: sub, size: NSSize(width: 32, height: 40))
    }

    private func displayPreviewSegment(at index: Int) {
        guard previewScroll != nil, previewCanvas != nil else { return }
        currentSegmentIndex = index
        let count = segmentCount
        let isMulti = count > 1
        if let toolbar = previewWindow?.toolbar {
            let existingIdx = toolbar.items.firstIndex { $0.itemIdentifier == PreviewToolbarDelegate.segItemID }
            if isMulti && existingIdx == nil {
                toolbar.insertItem(withItemIdentifier: PreviewToolbarDelegate.segItemID, at: 0)
            } else if !isMulti, let idx = existingIdx {
                toolbar.removeItem(at: idx)
            }
        }
        previewSegmentContainer?.isHidden = !isMulti
        if isMulti {
            previewSegmentLabel?.stringValue = "\(index + 1)/\(count) 段"
            previewSegmentPrevBtn?.isEnabled = index > 0
            previewSegmentNextBtn?.isEnabled = index + 1 < count
            previewCopyButton?.title = "复制本段"
        } else {
            previewCopyButton?.title = "复制"
        }
        updatePreviewSaveButtonTitle()

        previewLoadToken &+= 1
        let token = previewLoadToken
        // 切段即刻失效拖拽缓存，避免解码完成前拖出上一段图片。
        previewTempDragVersion &+= 1
        previewTempDragTask?.cancel()

        if index >= 0 && index < sealedSegments.count {
            let seg = sealedSegments[index]
            previewLoadingSegment = true
            previewCanvas?.isInteractionEnabled = false
            previewCopyButton?.isEnabled = false
            previewDragChip?.isDragEnabled = false
            previewSizeLabel?.stringValue = "第 \(index + 1)/\(count) 段 · \(seg.width) × \(seg.height)（加载中…）"
            let url = seg.fileURL
            Task.detached(priority: .userInitiated) {
                let decoded: CGImage?
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    decoded = CGImageSourceCreateImageAtIndex(src, 0, nil)
                } else {
                    decoded = nil
                }
                await MainActor.run { [weak self] in
                    guard let self, previewLoadToken == token else { return }
                    previewLoadingSegment = false
                    if let decoded {
                        previewLoadedSegmentIndex = index
                        previewCopyButton?.isEnabled = true
                        previewDragChip?.isDragEnabled = true
                        self.applyPreviewImage(decoded, at: index)
                    } else {
                        previewLoadedSegmentIndex = nil
                        previewCanvas?.cgImage = nil
                        previewDragChip?.updateThumbnail(nil)
                        previewCopyButton?.isEnabled = false
                        previewDragChip?.isDragEnabled = false
                        previewSizeLabel?.stringValue = "第 \(index + 1)/\(count) 段 · 读取失败"
                        self.showToast("第 \(index + 1) 段临时文件读取失败", symbol: "exclamationmark.triangle")
                    }
                }
            }
            return
        }

        previewLoadingSegment = false
        if let image = stitchImage() {
            previewLoadedSegmentIndex = index
            previewCopyButton?.isEnabled = true
            previewDragChip?.isDragEnabled = true
            applyPreviewImage(image, at: index)
        } else {
            previewLoadedSegmentIndex = nil
            previewCanvas?.cgImage = nil
            previewDragChip?.updateThumbnail(nil)
            previewCopyButton?.isEnabled = false
            previewDragChip?.isDragEnabled = false
            previewSizeLabel?.stringValue = "当前分段合成失败（内存不足）"
        }
    }

    @objc private func prevPreviewSegment() { stepPreviewSegment(-1) }
    @objc private func nextPreviewSegment() { stepPreviewSegment(1) }

    private func stepPreviewSegment(_ delta: Int) {
        guard segmentCount > 1 else { return }
        let next = min(segmentCount - 1, max(0, currentSegmentIndex + delta))
        if next != currentSegmentIndex {
            syncCurrentSegmentEdits()
            // 编辑层在目标分段图像异步解码完成后于 applyPreviewImage 中原子套用，杜绝旧图闪现下一段马赛克。
            displayPreviewSegment(at: next)
        }
    }

    private func setPreviewZoom(_ mode: PreviewZoom) {
        previewZoom = mode
        if mode.rawValue <= 2 {
            previewZoomControl?.selectedSegment = mode.rawValue
        } else {
            previewZoomControl?.selectedSegment = -1
        }
        layoutPreview(keepPosition: true)
    }

    private func currentEffectivePreviewScale(for img: CGImage) -> CGFloat {
        let dpr = max(1.0, previewWindow?.backingScaleFactor ?? targetPreviewScreen()?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let nativeScale = 1.0 / dpr
        switch previewZoom {
        case .fitWidth:
            let availW = max(80, (previewScroll?.contentSize.width ?? 760) - 28)
            return min(nativeScale, max(0.05, availW / CGFloat(img.width)))
        case .actual:
            return nativeScale
        case .double:
            return 2.0 / dpr
        case .custom:
            return min(3.0 / dpr, max(0.05, previewCustomScale))
        }
    }

    private func applyTrackpadMagnification(delta: CGFloat) {
        guard let img = previewCanvas?.cgImage, img.width > 0 else { return }
        let dpr = max(1.0, previewWindow?.backingScaleFactor ?? targetPreviewScreen()?.backingScaleFactor ?? 2.0)
        let base = currentEffectivePreviewScale(for: img)
        previewCustomScale = min(3.0 / dpr, max(0.08, base * (1.0 + delta)))
        previewZoom = .custom
        previewZoomControl?.selectedSegment = -1
        layoutPreview(keepPosition: true)
    }

    private func stepPreviewZoom(_ delta: Int) {
        let baseIdx = previewZoom == .custom ? 1 : previewZoom.rawValue
        let next = min(2, max(0, baseIdx + delta))
        if let mode = PreviewZoom(rawValue: next) { setPreviewZoom(mode) }
    }

    /// 按当前缩放模式重排画布；引入显示器 backingScaleFactor，使 100% 对应真实 Retina 1:1 像素，且适应宽度不将窄图放大虚化。
    func layoutPreview(keepPosition: Bool = false) {
        guard let scroll = previewScroll, let canvas = previewCanvas,
              let img = canvas.cgImage, img.width > 0, img.height > 0 else { return }
        let clip = scroll.contentView
        var fraction: CGFloat = 0
        if keepPosition {
            let range = canvas.frame.height - clip.bounds.height
            fraction = range > 0 ? clip.bounds.origin.y / range : 0
        }
        let scale = currentEffectivePreviewScale(for: img)
        let imgW = (CGFloat(img.width) * scale).rounded()
        let imgH = (CGFloat(img.height) * scale).rounded()
        let xOrigin: CGFloat = imgW < scroll.contentSize.width ? floor((scroll.contentSize.width - imgW) / 2) : 0
        let yOrigin: CGFloat = imgH < scroll.contentSize.height ? floor((scroll.contentSize.height - imgH) / 2) : 0
        canvas.frame = CGRect(x: xOrigin, y: yOrigin, width: imgW, height: imgH)
        if keepPosition {
            let range = canvas.frame.height - clip.bounds.height
            let y = range > 0 ? min(max(0, fraction * range), range) : 0
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard notification.object as? NSPanel === previewWindow else { return }
        layoutPreview(keepPosition: true)
    }

    @objc func zoomChanged(_ sender: NSSegmentedControl) {
        previewZoom = PreviewZoom(rawValue: sender.selectedSegment) ?? .fitWidth
        layoutPreview(keepPosition: true)
    }

    func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSPanel === previewWindow, previewZoom == .fitWidth else { return }
        layoutPreview(keepPosition: true)
    }

    func clearResult() {
        dismissFloatingThumbnail(silent: true)
        floatingThumbCachedURL = nil
        floatingThumbCachedFormat = nil
        clearSealedSegments()
        stitchSession.reset(); cachedStitchedImage = nil; stopReason = ""
        segmentEdits.removeAll()
        resetPreviewUndoHistory()
        captureSaveToken &+= 1
        deliveryState = .unexported
        deliveredSegments.removeAll()
        previewLoadToken &+= 1
        previewLoadingSegment = false
        previewLoadedSegmentIndex = nil
        previewTempDragTask?.cancel()
        previewTempDragTask = nil
        previewTempDragVersion &+= 1
        previewTempDragCachedVersion = 0
        // 不立即删除已拖出的临时文件，交由 recentTempDragURLs 延迟淘汰与退出时统一清理，防止接收端异步读盘落空。
        previewTempDragURL = nil
        previewDragChip?.isDragEnabled = true
        previewDragChip?.updateThumbnail(nil)
        previewCanvas?.cgImage = nil
        previewCanvas?.resetEdits()
        previewWindow?.orderOut(nil)
        buildStatusMenu()
    }

    /// 较长未保存截图点击放弃前给轻量确认，避免误触丢失半分钟滚动成果。
    @objc func discardWithConfirmation() {
        guard hasCapture else { return }
        if hasUnsavedCapture && overallTotalHeight > 3000 {
            let alert = NSAlert()
            alert.messageText = "确定放弃当前截图？"
            let segDesc = segmentCount > 1 ? "共 \(segmentCount) 段、" : ""
            alert.informativeText = "已截取 \(segDesc)\(overallTotalHeight) px 高度，放弃后无法恢复。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "放弃截图")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        discard()
    }

    /// 后台防抖预编码拖拽临时文件，避免开始拖动瞬间阻塞主线程造成掉帧；支持真实单段/多段 PDF 导出。
    private func scheduleDragFilePrewarm() {
        previewTempDragVersion &+= 1
        let version = previewTempDragVersion
        previewTempDragTask?.cancel()
        guard !previewLoadingSegment, previewLoadedSegmentIndex == currentSegmentIndex,
              let base = previewCanvas?.cgImage else { return }
        syncCurrentSegmentEdits()
        let count = segmentCount
        let segIdx = currentSegmentIndex
        let saveTok = captureSaveToken
        let fmt = exportFormat
        // 超多段（>3 段）PDF 体积大，留到实际起拖时按需流式生成，避免每次打码都在后台全量解码写盘。
        if fmt == .pdf && count > 3 { return }

        let editsSnapshot = segmentEdits
        let curEdit = sanitizedEdits(for: segIdx, count: count, from: editsSnapshot)
        let sealedSnapshot = sealedSegments
        let tailSnapshot = (fmt == .pdf && count > 1 && !stitcher.isEmpty) ? stitchImage() : nil

        previewTempDragTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 260_000_000)
            guard !Task.isCancelled else { return }
            let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let suffix = (fmt != .pdf && count > 1) ? String(format: "_%02d", segIdx + 1) : ""
            let uniqueTag = String(UUID().uuidString.prefix(4))
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("LongScreencap \(formatter.string(from: Date()))\(suffix)-\(uniqueTag).\(fmt.fileExtension)")

            let ok: Bool
            if fmt == .pdf && count > 1 {
                let expectedCount = sealedSnapshot.count + (tailSnapshot == nil ? 0 : 1)
                guard expectedCount == count else { return }
                ok = encodeMultiPagePDFStreaming(segmentCount: expectedCount, to: url) { idx in
                    var segEdit = editsSnapshot[idx] ?? SegmentEdits()
                    if idx > 0 { segEdit.topTrimRatio = 0 }
                    if idx + 1 < expectedCount { segEdit.bottomTrimRatio = 0 }
                    let rawImg: CGImage?
                    if idx < sealedSnapshot.count {
                        if let src = CGImageSourceCreateWithURL(sealedSnapshot[idx].fileURL as CFURL, nil) {
                            rawImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
                        } else {
                            rawImg = nil
                        }
                    } else {
                        rawImg = tailSnapshot
                    }
                    guard let rawImg else { return nil }
                    return segEdit.isEmpty
                        ? rawImg
                        : renderEditedImage(rawImg, topTrimRatio: segEdit.topTrimRatio, bottomTrimRatio: segEdit.bottomTrimRatio, mosaicRects: segEdit.mosaicRects)
                }
            } else {
                guard let finalImg = renderEditedImage(base, topTrimRatio: curEdit.topTrimRatio, bottomTrimRatio: curEdit.bottomTrimRatio, mosaicRects: curEdit.mosaicRects) else { return }
                ok = encodeImage(finalImg, format: fmt, to: url)
            }
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if version == previewTempDragVersion {
                    previewTempDragURL = url
                    previewTempDragCachedVersion = version
                    previewLastPreparedDragToken = saveTok
                    previewLastPreparedDragSegment = segIdx
                    previewLastPreparedDragIsFullPDF = (fmt == .pdf)
                    self.retainTempDragFile(url)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// 为原生「拖到其他应用」返回临时文件：优先命中后台预编码缓存，支持真实单/多段 PDF 与当前分段图片。
    private func prepareTempDragFile() -> URL? {
        guard !previewLoadingSegment, previewLoadedSegmentIndex == currentSegmentIndex else {
            showToast("分段加载中，请稍候再拖拽", symbol: "hourglass")
            return nil
        }
        syncCurrentSegmentEdits()
        let count = segmentCount
        let segIdx = currentSegmentIndex
        let fmt = exportFormat
        if previewTempDragCachedVersion == previewTempDragVersion,
           let cached = previewTempDragURL,
           FileManager.default.fileExists(atPath: cached.path) {
            previewLastPreparedDragToken = captureSaveToken
            previewLastPreparedDragSegment = segIdx
            previewLastPreparedDragIsFullPDF = (fmt == .pdf)
            retainTempDragFile(cached)
            return cached
        }

        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let suffix = (fmt != .pdf && count > 1) ? String(format: "_%02d", segIdx + 1) : ""
        let uniqueTag = String(UUID().uuidString.prefix(4))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongScreencap \(formatter.string(from: Date()))\(suffix)-\(uniqueTag).\(fmt.fileExtension)")

        let editsSnapshot = segmentEdits
        if fmt == .pdf && count > 1 {
            let sealedSnapshot = sealedSegments
            let tailImage = stitcher.isEmpty ? nil : stitchImage()
            let expectedCount = sealedSnapshot.count + (tailImage == nil ? 0 : 1)
            guard expectedCount == count else { return nil }
            let ok = encodeMultiPagePDFStreaming(segmentCount: expectedCount, to: url) { idx in
                var segEdit = editsSnapshot[idx] ?? SegmentEdits()
                if idx > 0 { segEdit.topTrimRatio = 0 }
                if idx + 1 < expectedCount { segEdit.bottomTrimRatio = 0 }
                let rawImg: CGImage?
                if idx < sealedSnapshot.count {
                    if let src = CGImageSourceCreateWithURL(sealedSnapshot[idx].fileURL as CFURL, nil) {
                        rawImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
                    } else {
                        rawImg = nil
                    }
                } else {
                    rawImg = tailImage
                }
                guard let rawImg else { return nil }
                return segEdit.isEmpty
                    ? rawImg
                    : renderEditedImage(rawImg, topTrimRatio: segEdit.topTrimRatio, bottomTrimRatio: segEdit.bottomTrimRatio, mosaicRects: segEdit.mosaicRects)
            }
            guard ok else { return nil }
        } else {
            guard let base = previewCanvas?.cgImage ?? stitchImage() else { return nil }
            let curEdit = sanitizedEdits(for: segIdx, count: count, from: editsSnapshot)
            guard let finalImg = renderEditedImage(base, topTrimRatio: curEdit.topTrimRatio, bottomTrimRatio: curEdit.bottomTrimRatio, mosaicRects: curEdit.mosaicRects),
                  encodeImage(finalImg, format: fmt, to: url) else { return nil }
        }

        previewTempDragURL = url
        previewTempDragCachedVersion = previewTempDragVersion
        previewLastPreparedDragToken = captureSaveToken
        previewLastPreparedDragSegment = segIdx
        previewLastPreparedDragIsFullPDF = (fmt == .pdf)
        retainTempDragFile(url)
        return url
    }

    /// 后台编码 PNG 写入系统剪贴板（自动应用当前头尾裁剪与马赛克打码）。
    @objc func copyToClipboard() {
        guard hasCapture else { setStatus("没有可复制的截图。"); return }
        guard !previewLoadingSegment else {
            showToast("分段加载中，请稍候再复制", symbol: "hourglass")
            return
        }
        syncCurrentSegmentEdits()
        let count = segmentCount
        let idx = min(max(0, currentSegmentIndex), max(0, count - 1))
        let isMulti = count > 1
        let defaultTitle = isMulti ? "复制本段" : "复制"
        let copyToken = captureSaveToken
        let segEdit = sanitizedEdits(for: idx, count: count, from: segmentEdits)
        let topR = segEdit.topTrimRatio
        let botR = segEdit.bottomTrimRatio
        let mos = segEdit.mosaicRects
        let hasEdits = !segEdit.isEmpty

        let sealedCopy: SealedSegment? = (idx < sealedSegments.count) ? sealedSegments[idx] : nil
        let memImage: CGImage? = (sealedCopy == nil)
            ? stitchImage()
            : (previewLoadedSegmentIndex == idx ? previewCanvas?.cgImage : nil)
        guard sealedCopy != nil || memImage != nil else {
            showToast("图片过大，无法分配内存", symbol: "exclamationmark.triangle")
            return
        }
        previewCopyButton?.isEnabled = false
        previewCopyButton?.title = "复制中…"
        Task.detached(priority: .userInitiated) {
            let pngData: Data?
            var outW = sealedCopy?.width ?? memImage?.width ?? 0
            var outH = sealedCopy?.height ?? memImage?.height ?? 0
            if let seg = sealedCopy, !hasEdits {
                pngData = try? Data(contentsOf: seg.fileURL)
            } else {
                let sourceImg: CGImage?
                if let img = memImage {
                    sourceImg = img
                } else if let seg = sealedCopy,
                          let src = CGImageSourceCreateWithURL(seg.fileURL as CFURL, nil) {
                    sourceImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
                } else {
                    sourceImg = nil
                }
                if let srcImg = sourceImg,
                   let edited = renderEditedImage(srcImg, topTrimRatio: topR, bottomTrimRatio: botR, mosaicRects: mos) {
                    outW = edited.width; outH = edited.height
                    pngData = encodePNGData(edited)
                } else {
                    pngData = nil
                }
            }
            let finalW = outW, finalH = outH
            await MainActor.run {
                if let pngData {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    if shouldMarkSaved(saveToken: copyToken, currentToken: self.captureSaveToken) {
                        self.markSegmentDelivered(idx)
                    }
                    let wasFloatingStickerVisible = (self.floatingThumbnailPanel?.isVisible == true)
                    if wasFloatingStickerVisible {
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 240_000_000)
                            self.dismissFloatingThumbnail(silent: true)
                        }
                    }
                    let label = isMulti ? "第 \(idx + 1) 段（\(finalW) × \(finalH)）" : "\(finalW) × \(finalH)"
                    Log.write("copied \(label) to clipboard (\(pngData.count) bytes)")
                    self.setStatus("已复制 \(label) 到剪贴板")
                    self.showToast("已复制到剪贴板（\(label)）", symbol: "checkmark.circle.fill")
                    previewCopyButton?.isEnabled = true
                    previewCopyButton?.title = "已复制 ✓"
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if previewCopyButton?.title == "已复制 ✓" {
                            previewCopyButton?.title = defaultTitle
                        }
                    }
                } else {
                    let msg = hasEdits ? "编辑渲染或复制失败，未复制原图，请重试" : "复制失败，请尝试保存为文件"
                    self.setStatus("\(msg)。")
                    self.showToast(msg, symbol: "exclamationmark.triangle")
                    previewCopyButton?.isEnabled = true
                    previewCopyButton?.title = defaultTitle
                }
            }
        }
    }

    @objc func save() {
        guard hasCapture else { setStatus("没有可保存的截图。"); return }
        syncCurrentSegmentEdits()
        let count = segmentCount
        let saveToken = captureSaveToken
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let panel = NSSavePanel()
        let initialFormat = exportFormat
        let editsSnapshot = segmentEdits
        let singleEdits = editsSnapshot[currentSegmentIndex] ?? editsSnapshot[0] ?? SegmentEdits()
        let topR = singleEdits.topTrimRatio
        let botR = singleEdits.bottomTrimRatio
        let mos = singleEdits.mosaicRects

        func contentType(for fmt: ExportFormat) -> UTType {
            switch fmt {
            case .jpeg: return .jpeg
            case .png: return .png
            case .pdf: return .pdf
            }
        }
        panel.allowedContentTypes = [contentType(for: initialFormat)]
        panel.nameFieldStringValue = "LongScreencap \(formatter.string(from: Date())).\(initialFormat.fileExtension)"

        func applyFormatUI(_ fmt: ExportFormat, to targetPanel: NSSavePanel, width: Int, height: Int, segCount: Int) {
            targetPanel.allowedContentTypes = [contentType(for: fmt)]
            let currentName = targetPanel.nameFieldStringValue
            let stem = (currentName as NSString).deletingPathExtension
            let safeStem = stem.isEmpty ? "LongScreencap" : stem
            targetPanel.nameFieldStringValue = "\(safeStem).\(fmt.fileExtension)"
            if fmt == .pdf {
                targetPanel.message = "按 A4 比例自动分页导出为清晰多页 PDF"
            } else if segCount <= 1 {
                let desc = fmt == .jpeg ? "JPEG 90% 高清" : "PNG 无损"
                targetPanel.message = "\(width) × \(height) px · \(desc)"
            } else {
                let lastTag = String(format: "%02d", segCount)
                let ext = fmt.fileExtension
                targetPanel.message = "共 \(segCount) 段（总高 \(height) px），将自动保存为 _01.\(ext) … _\(lastTag).\(ext)"
            }
        }

        if count <= 1 {
            guard let baseImage = stitchImage() else { setStatus("图片过大，无法分配内存。"); return }
            let width = baseImage.width
            let effH = max(1, baseImage.height - Int(((topR + botR) * CGFloat(baseImage.height)).rounded()))
            applyFormatUI(initialFormat, to: panel, width: width, height: effH, segCount: 1)
            let accessory = SaveFormatAccessory(initial: initialFormat, panel: panel) { [weak self] fmt, targetPanel in
                self?.exportFormat = fmt
                UserDefaults.standard.set(fmt.rawValue, forKey: "exportFormat")
                self?.updatePreviewSaveButtonTitle()
                self?.buildStatusMenu()
                applyFormatUI(fmt, to: targetPanel, width: width, height: effH, segCount: 1)
            }
            panel.accessoryView = accessory.view
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
            let chosenFormat = accessory.format
            previewActiveSaveCount += 1
            previewSaveButton?.isEnabled = false
            setStatus("正在保存 \(chosenFormat.shortLabel)…")
            Task.detached(priority: .userInitiated) {
                let finalImg = singleEdits.isEmpty
                    ? baseImage
                    : renderEditedImage(baseImage, topTrimRatio: topR, bottomTrimRatio: botR, mosaicRects: mos)
                let ok = finalImg.map { encodeImage($0, format: chosenFormat, to: url) } ?? false
                await MainActor.run {
                    previewActiveSaveCount = max(0, previewActiveSaveCount - 1)
                    previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
                    if ok, let finalImg {
                        Log.write("saved \(finalImg.width)x\(finalImg.height) \(chosenFormat.shortLabel) to \(url.lastPathComponent)")
                        if shouldMarkSaved(saveToken: saveToken, currentToken: self.captureSaveToken) {
                            self.markAllSegmentsDelivered(asSaved: true)
                            self.setStatus("已保存 \(finalImg.width) × \(finalImg.height) \(chosenFormat.shortLabel)")
                        }
                        // 保存后不强制销毁预览，允许用户顺手继续复制或拖拽；提供可点击的「在 Finder 中显示」。
                        self.showToast("已保存 \(url.lastPathComponent)", symbol: "checkmark.circle.fill", duration: 4.5, actionTitle: "在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } else if finalImg == nil {
                        Log.write("save aborted: edit render failed for \(url.path)")
                        self.setStatus("裁剪/打码渲染失败，未保存原图，请重试。")
                        self.showToast("裁剪/打码渲染失败，未保存原图", symbol: "exclamationmark.triangle")
                    } else {
                        Log.write("save failed for \(url.path)")
                        self.setStatus("保存失败，截图仍保留，可重试。")
                        self.showToast("保存失败，截图已保留可重试", symbol: "exclamationmark.triangle")
                    }
                }
            }
            return
        }

        // 多段批量保存或合并导出多页 PDF
        let sealedSnapshot = sealedSegments
        let tailImage = stitcher.isEmpty ? nil : stitchImage()
        let totalH = overallTotalHeight
        let segW = sealedSnapshot.first?.width ?? tailImage?.width ?? 0
        applyFormatUI(initialFormat, to: panel, width: segW, height: totalH, segCount: count)
        let accessory = SaveFormatAccessory(initial: initialFormat, panel: panel) { [weak self] fmt, targetPanel in
            self?.exportFormat = fmt
            UserDefaults.standard.set(fmt.rawValue, forKey: "exportFormat")
            self?.updatePreviewSaveButtonTitle()
            self?.buildStatusMenu()
            applyFormatUI(fmt, to: targetPanel, width: segW, height: totalH, segCount: count)
        }
        panel.accessoryView = accessory.view
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let baseURL = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
        let chosenFormat = accessory.format
        previewSaveButton?.isEnabled = false

        if chosenFormat == .pdf {
            let expectedCount = sealedSnapshot.count + (tailImage == nil ? 0 : 1)
            guard expectedCount == count else {
                previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
                self.setStatus("尾段合成失败，PDF 导出已中止，截图仍保留。")
                self.showToast("尾段合成失败，PDF 导出已中止", symbol: "exclamationmark.triangle")
                return
            }
            previewActiveSaveCount += 1
            setStatus("正在导出多页 PDF…")
            Task.detached(priority: .userInitiated) {
                let ok = encodeMultiPagePDFStreaming(segmentCount: expectedCount, to: baseURL) { idx in
                    var segEdit = editsSnapshot[idx] ?? SegmentEdits()
                    if idx > 0 { segEdit.topTrimRatio = 0 }
                    if idx + 1 < expectedCount { segEdit.bottomTrimRatio = 0 }
                    let rawImg: CGImage?
                    if idx < sealedSnapshot.count {
                        let seg = sealedSnapshot[idx]
                        if let src = CGImageSourceCreateWithURL(seg.fileURL as CFURL, nil) {
                            rawImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
                        } else {
                            rawImg = nil
                        }
                    } else {
                        rawImg = tailImage
                    }
                    guard let rawImg else { return nil }
                    return segEdit.isEmpty
                        ? rawImg
                        : renderEditedImage(rawImg, topTrimRatio: segEdit.topTrimRatio, bottomTrimRatio: segEdit.bottomTrimRatio, mosaicRects: segEdit.mosaicRects)
                }
                await MainActor.run {
                    previewActiveSaveCount = max(0, previewActiveSaveCount - 1)
                    previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
                    if ok {
                        if shouldMarkSaved(saveToken: saveToken, currentToken: self.captureSaveToken) {
                            self.markAllSegmentsDelivered(asSaved: true)
                            self.setStatus("已导出多页 PDF（总高 \(totalH) px）")
                        }
                        self.showToast("已保存 \(baseURL.lastPathComponent)", symbol: "checkmark.circle.fill", duration: 4.5, actionTitle: "在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([baseURL])
                        }
                    } else {
                        self.setStatus("PDF 导出失败（未写入不完整或未脱敏文件），截图仍保留。")
                        self.showToast("PDF 导出失败，截图已保留可重试", symbol: "exclamationmark.triangle")
                    }
                }
            }
            return
        }

        let ext = chosenFormat.fileExtension
        let dir = baseURL.deletingLastPathComponent()
        let destURLs = segmentedExportURLs(baseURL: baseURL, count: count, fileExtension: ext)
        let conflicts = existingFileConflicts(for: destURLs)
        if !conflicts.isEmpty {
            let names = conflicts.prefix(3).map(\.lastPathComponent).joined(separator: "、")
            let suffix = conflicts.count > 3 ? " 等" : ""
            let alert = NSAlert()
            alert.messageText = "目标目录已存在 \(conflicts.count) 个同名分段文件"
            alert.informativeText = "\(names)\(suffix) 将被覆盖，确定继续保存？"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "覆盖保存")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else {
                previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
                setStatus("已取消保存，现有文件未被覆盖。")
                return
            }
        }
        previewActiveSaveCount += 1
        setStatus("正在保存 \(count) 张分段 \(chosenFormat.shortLabel)…")

        Task.detached(priority: .userInitiated) {
            enum ExportJob: Sendable {
                case sealed(index: Int, source: URL, dest: URL)
                case tail(index: Int, image: CGImage, dest: URL)
            }
            var jobs: [ExportJob] = []
            jobs.reserveCapacity(sealedSnapshot.count + (tailImage == nil ? 0 : 1))
            for (i, seg) in sealedSnapshot.enumerated() where i < destURLs.count {
                jobs.append(.sealed(index: i, source: seg.fileURL, dest: destURLs[i]))
            }
            if let tail = tailImage, sealedSnapshot.count < destURLs.count {
                let tailIndex = sealedSnapshot.count
                jobs.append(.tail(index: tailIndex, image: tail, dest: destURLs[tailIndex]))
            }

            let maxConcurrent = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
            let results: [(Int, URL?)] = await withTaskGroup(of: (Int, URL?).self) { group in
                func enqueue(_ job: ExportJob) {
                    group.addTask {
                        switch job {
                        case let .sealed(i, srcURL, dest):
                            var segEdit = editsSnapshot[i] ?? SegmentEdits()
                            if i > 0 { segEdit.topTrimRatio = 0 }
                            if i + 1 < count { segEdit.bottomTrimRatio = 0 }
                            let needsEdit = !segEdit.isEmpty
                            if chosenFormat == .png && !needsEdit {
                                let fm = FileManager.default
                                do {
                                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                                    try fm.copyItem(at: srcURL, to: dest)
                                    return (i, dest)
                                } catch {
                                    return (i, nil)
                                }
                            } else {
                                guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
                                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return (i, nil) }
                                guard let finalImg = needsEdit
                                    ? renderEditedImage(img, topTrimRatio: segEdit.topTrimRatio, bottomTrimRatio: segEdit.bottomTrimRatio, mosaicRects: segEdit.mosaicRects)
                                    : img else { return (i, nil) }
                                return encodeImage(finalImg, format: chosenFormat, to: dest) ? (i, dest) : (i, nil)
                            }
                        case let .tail(i, img, dest):
                            var segEdit = editsSnapshot[i] ?? SegmentEdits()
                            if i > 0 { segEdit.topTrimRatio = 0 }
                            if i + 1 < count { segEdit.bottomTrimRatio = 0 }
                            let needsEdit = !segEdit.isEmpty
                            guard let finalImg = needsEdit
                                ? renderEditedImage(img, topTrimRatio: segEdit.topTrimRatio, bottomTrimRatio: segEdit.bottomTrimRatio, mosaicRects: segEdit.mosaicRects)
                                : img else { return (i, nil) }
                            return encodeImage(finalImg, format: chosenFormat, to: dest) ? (i, dest) : (i, nil)
                        }
                    }
                }

                var nextIdx = 0
                while nextIdx < min(maxConcurrent, jobs.count) {
                    enqueue(jobs[nextIdx]); nextIdx += 1
                }
                var collected: [(Int, URL?)] = []
                collected.reserveCapacity(jobs.count)
                for await item in group {
                    collected.append(item)
                    if nextIdx < jobs.count {
                        enqueue(jobs[nextIdx]); nextIdx += 1
                    }
                }
                return collected
            }

            let sorted = results.sorted { $0.0 < $1.0 }
            let finalOK = sorted.count == count && sorted.allSatisfy { $0.1 != nil }
            let finalURLs = sorted.compactMap { $0.1 }
            await MainActor.run {
                previewActiveSaveCount = max(0, previewActiveSaveCount - 1)
                previewSaveButton?.isEnabled = (previewActiveSaveCount == 0)
                if finalOK && !finalURLs.isEmpty {
                    Log.write("saved \(finalURLs.count) segmented \(chosenFormat.shortLabel)s (totalHeight=\(totalH)) to \(dir.path)")
                    if shouldMarkSaved(saveToken: saveToken, currentToken: self.captureSaveToken) {
                        self.markAllSegmentsDelivered(asSaved: true)
                        self.setStatus("已保存 \(finalURLs.count) 张分段 \(chosenFormat.shortLabel)（总高 \(totalH) px）")
                    }
                    self.showToast("已保存 \(finalURLs.count) 张分段 \(chosenFormat.shortLabel)", symbol: "checkmark.circle.fill", duration: 4.5, actionTitle: "在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting(finalURLs)
                    }
                } else {
                    Log.write("segmented save failed at \(dir.path)")
                    self.setStatus("分段保存失败，截图仍保留，可重试。")
                    self.showToast("分段保存失败，截图已保留可重试", symbol: "exclamationmark.triangle")
                }
            }
        }
    }
}
