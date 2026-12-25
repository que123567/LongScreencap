import Cocoa

/// 目标屏幕局部坐标（Cocoa 左下原点）下的可见普通窗口信息，用于框选时高亮边界、越界检测与重截目标校验。
struct WindowGuide {
    let rect: NSRect
    let appName: String
    var bundleID: String? = nil
    var ownerPID: pid_t = 0
}

// 框选覆盖层只处理输入、窗口边界引导与微调绘制，不申请权限或管理采集会话。
final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class SelectionView: NSView {
    /// 与 windowCrop 共用的贴边容差（pt），避免 UI 判合法却在启动采集时因 1~2pt 误差被拒。
    static let windowEdgeTolerance: CGFloat = 2.5

    private enum DragMode {
        case none, draw, move
        case resizeN, resizeS, resizeW, resizeE
        case resizeNW, resizeNE, resizeSW, resizeSE
    }

    var windowGuides: [WindowGuide] = []
    var initialAutomatic: Bool = true
    var topSafeInset: CGFloat = 0
    var onBecameActiveOverlay: (() -> Void)?
    var onModeChanged: ((Bool) -> Void)?
    var done: ((NSRect?) -> Void)?

    private var selection: NSRect = .zero
    private var isAdjusting = false
    private var dragMode: DragMode = .none
    private var dragStartPoint: NSPoint = .zero
    private var dragStartRect: NSRect = .zero
    private var hoveredWindow: WindowGuide?
    private var warningText: String?
    private var warningReset: DispatchWorkItem?
    private var trackingArea: NSTrackingArea?

    // 选区下方浮动确认条（微调态可见）
    private var confirmBar: AdaptiveEffectView?
    private var startButton: NSButton?
    private var modeSegment: NSSegmentedControl?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func windowContaining(_ point: NSPoint) -> WindowGuide? {
        windowGuides.first { $0.rect.contains(point) }
    }

    private var activeTargetWindow: WindowGuide? {
        if !selection.isEmpty {
            let center = NSPoint(x: selection.midX, y: selection.midY)
            return windowContaining(center) ?? hoveredWindow
        }
        return hoveredWindow
    }

    private var isOutOfBounds: Bool {
        guard !selection.isEmpty, let target = activeTargetWindow else { return false }
        let tol = Self.windowEdgeTolerance
        return selection.minX < target.rect.minX - tol ||
            selection.minY < target.rect.minY - tol ||
            selection.maxX > target.rect.maxX + tol ||
            selection.maxY > target.rect.maxY + tol
    }

    private func hitTestHandle(_ p: NSPoint) -> DragMode {
        guard isAdjusting, !selection.isEmpty else { return .none }
        let r: CGFloat = 10
        let minX = selection.minX, maxX = selection.maxX, midX = selection.midX
        let minY = selection.minY, maxY = selection.maxY, midY = selection.midY

        func near(_ x: CGFloat, _ y: CGFloat) -> Bool {
            abs(p.x - x) <= r && abs(p.y - y) <= r
        }
        if near(minX, maxY) { return .resizeNW }
        if near(maxX, maxY) { return .resizeNE }
        if near(minX, minY) { return .resizeSW }
        if near(maxX, minY) { return .resizeSE }
        if near(midX, maxY) || (abs(p.y - maxY) <= 6 && p.x >= minX && p.x <= maxX) { return .resizeN }
        if near(midX, minY) || (abs(p.y - minY) <= 6 && p.x >= minX && p.x <= maxX) { return .resizeS }
        if near(minX, midY) || (abs(p.x - minX) <= 6 && p.y >= minY && p.y <= maxY) { return .resizeW }
        if near(maxX, midY) || (abs(p.x - maxX) <= 6 && p.y >= minY && p.y <= maxY) { return .resizeE }
        if selection.contains(p) { return .move }
        return .none
    }

    private func cursor(for mode: DragMode) -> NSCursor {
        switch mode {
        case .resizeN, .resizeS: return .resizeUpDown
        case .resizeW, .resizeE: return .resizeLeftRight
        case .resizeNW, .resizeNE, .resizeSW, .resizeSE: return .crosshair
        case .move: return .openHand
        default: return .crosshair
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !isAdjusting {
            let found = windowContaining(p)
            if found?.rect != hoveredWindow?.rect {
                hoveredWindow = found
                needsDisplay = true
            }
            NSCursor.crosshair.set()
        } else {
            cursor(for: hitTestHandle(p)).set()
        }
    }

    func clearSelection() {
        guard !selection.isEmpty || isAdjusting || dragMode != .none else { return }
        selection = .zero
        isAdjusting = false
        dragMode = .none
        warningText = nil
        warningReset?.cancel()
        hideConfirmBar()
        needsDisplay = true
    }

    /// 预填历史选区并直接进入微调态（供 ⌘⇧8 侦测到目标窗口位移/切换时安全降级复核）。
    func prefillSelection(_ rect: NSRect, warning: String? = nil) {
        let clamped = rect.intersection(bounds)
        guard clamped.width >= 100, clamped.height >= 100 else { return }
        selection = clamped
        hoveredWindow = windowContaining(NSPoint(x: clamped.midX, y: clamped.midY))
        isAdjusting = true
        dragMode = .none
        showConfirmBar()
        if let warning {
            showWarning(warning)
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        onBecameActiveOverlay?()
        window?.makeKey()
        warningText = nil
        warningReset?.cancel()
        let p = convert(event.locationInWindow, from: nil)

        // 点击在确认条内部时交给子控件处理
        if let bar = confirmBar, !bar.isHidden, bar.frame.contains(p) {
            super.mouseDown(with: event)
            return
        }

        if isAdjusting {
            let hit = hitTestHandle(p)
            if hit == .move && event.clickCount == 2 {
                confirmSelection()
                return
            }
            if hit != .none {
                dragMode = hit
                dragStartPoint = p
                dragStartRect = selection
                if hit == .move { NSCursor.closedHand.set() }
                return
            }
            // 在选区外重新拖动框选
            isAdjusting = false
            hideConfirmBar()
        }

        hoveredWindow = windowContaining(p)
        dragMode = .draw
        dragStartPoint = p
        selection = NSRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        done?(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragMode != .none else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - dragStartPoint.x
        let dy = p.y - dragStartPoint.y
        let minSide: CGFloat = 100

        switch dragMode {
        case .draw:
            selection = NSRect(
                x: min(dragStartPoint.x, p.x),
                y: min(dragStartPoint.y, p.y),
                width: abs(dx),
                height: abs(dy)
            )
        case .move:
            var next = dragStartRect.offsetBy(dx: dx, dy: dy)
            next.origin.x = min(max(bounds.minX, next.origin.x), bounds.maxX - next.width)
            next.origin.y = min(max(bounds.minY, next.origin.y), bounds.maxY - next.height)
            selection = next
        case .resizeE:
            var r = dragStartRect
            r.size.width = max(minSide, min(bounds.maxX - r.minX, dragStartRect.width + dx))
            selection = r
        case .resizeW:
            let newW = max(minSide, min(dragStartRect.maxX - bounds.minX, dragStartRect.width - dx))
            selection = NSRect(x: dragStartRect.maxX - newW, y: dragStartRect.minY, width: newW, height: dragStartRect.height)
        case .resizeN:
            var r = dragStartRect
            r.size.height = max(minSide, min(bounds.maxY - r.minY, dragStartRect.height + dy))
            selection = r
        case .resizeS:
            let newH = max(minSide, min(dragStartRect.maxY - bounds.minY, dragStartRect.height - dy))
            selection = NSRect(x: dragStartRect.minX, y: dragStartRect.maxY - newH, width: dragStartRect.width, height: newH)
        case .resizeNE:
            var r = dragStartRect
            r.size.width = max(minSide, min(bounds.maxX - r.minX, dragStartRect.width + dx))
            r.size.height = max(minSide, min(bounds.maxY - r.minY, dragStartRect.height + dy))
            selection = r
        case .resizeNW:
            let newW = max(minSide, min(dragStartRect.maxX - bounds.minX, dragStartRect.width - dx))
            let newH = max(minSide, min(bounds.maxY - dragStartRect.minY, dragStartRect.height + dy))
            selection = NSRect(x: dragStartRect.maxX - newW, y: dragStartRect.minY, width: newW, height: newH)
        case .resizeSE:
            let newW = max(minSide, min(bounds.maxX - dragStartRect.minX, dragStartRect.width + dx))
            let newH = max(minSide, min(dragStartRect.maxY - bounds.minY, dragStartRect.height - dy))
            selection = NSRect(x: dragStartRect.minX, y: dragStartRect.maxY - newH, width: newW, height: newH)
        case .resizeSW:
            let newW = max(minSide, min(dragStartRect.maxX - bounds.minX, dragStartRect.width - dx))
            let newH = max(minSide, min(dragStartRect.maxY - bounds.minY, dragStartRect.height - dy))
            selection = NSRect(x: dragStartRect.maxX - newW, y: dragStartRect.maxY - newH, width: newW, height: newH)
        case .none:
            break
        }

        if isAdjusting { updateConfirmBarPosition() }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasDraw = dragMode == .draw
        dragMode = .none

        if wasDraw {
            guard selection.width >= 100 && selection.height >= 100 else {
                selection = .zero
                showTooSmallWarning()
                return
            }
            isAdjusting = true
            showConfirmBar()
        } else if isAdjusting {
            updateConfirmBarPosition()
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            done?(nil)
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76) && isAdjusting { // Return / Enter
            confirmSelection()
            return
        }
        if isAdjusting && !selection.isEmpty {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 123: selection.origin.x = max(bounds.minX, selection.origin.x - step) // Left
            case 124: selection.origin.x = min(bounds.maxX - selection.width, selection.origin.x + step) // Right
            case 125: selection.origin.y = max(bounds.minY, selection.origin.y - step) // Down
            case 126: selection.origin.y = min(bounds.maxY - selection.height, selection.origin.y + step) // Up
            default: super.keyDown(with: event); return
            }
            updateConfirmBarPosition()
            needsDisplay = true
            return
        }
        super.keyDown(with: event)
    }

    @objc private func confirmSelection() {
        guard !selection.isEmpty, selection.width >= 100, selection.height >= 100 else { return }
        if isOutOfBounds {
            showWarning("选区超出当前目标窗口边界，请向内收缩后再开始")
            return
        }
        done?(selection)
    }

    @objc private func cancelSelection() {
        done?(nil)
    }

    @objc private func modeSegmentChanged(_ sender: NSSegmentedControl) {
        let isAuto = sender.selectedSegment == 0
        initialAutomatic = isAuto
        onModeChanged?(isAuto)
    }

    private func showConfirmBar() {
        if confirmBar == nil {
            let bar = AdaptiveEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: 38))
            bar.material = .hudWindow
            bar.blendingMode = .behindWindow
            bar.state = .active
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 10
            bar.layer?.masksToBounds = true
            bar.layer?.borderWidth = 1
            bar.updateAdaptiveBorder()

            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
                stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
            ])

            let startBtn = NSButton(title: "开始截图 (Enter)", target: self, action: #selector(confirmSelection))
            startBtn.bezelStyle = .rounded
            startBtn.controlSize = .small
            startBtn.bezelColor = .controlAccentColor
            startBtn.setAccessibilityLabel("开始长截图")

            let seg = NSSegmentedControl(labels: ["自动", "手动"], trackingMode: .selectOne, target: self, action: #selector(modeSegmentChanged(_:)))
            seg.controlSize = .small
            seg.selectedSegment = initialAutomatic ? 0 : 1
            seg.setAccessibilityLabel("切换自动或手动滚动")

            let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelSelection))
            cancelBtn.bezelStyle = .rounded
            cancelBtn.controlSize = .small
            cancelBtn.setAccessibilityLabel("取消框选")

            stack.addArrangedSubview(startBtn)
            stack.addArrangedSubview(seg)
            stack.addArrangedSubview(cancelBtn)

            addSubview(bar)
            confirmBar = bar
            startButton = startBtn
            modeSegment = seg
        }
        modeSegment?.selectedSegment = initialAutomatic ? 0 : 1
        confirmBar?.isHidden = false
        updateConfirmBarPosition()
    }

    private func hideConfirmBar() {
        confirmBar?.isHidden = true
    }

    private func updateConfirmBarPosition() {
        guard let bar = confirmBar else { return }
        startButton?.isEnabled = !isOutOfBounds
        bar.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(280, bar.fittingSize.width), height: 36)
        let x = min(max(bounds.minX + 10, selection.midX - size.width / 2), bounds.maxX - size.width - 10)
        // 优先贴在选区下方，下方空间不足则放到选区内部底部
        let yBelow = selection.minY - size.height - 10
        let y = yBelow >= bounds.minY + 12 ? yBelow : selection.minY + 10
        bar.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func showTooSmallWarning() {
        showWarning("选区过小（需 ≥ 100 × 100），请重新拖动框选")
    }

    private func showWarning(_ text: String) {
        warningReset?.cancel()
        warningText = text
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in
            self?.warningText = nil
            self?.needsDisplay = true
        }
        warningReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        // 挖空遮罩：选区外 38% 压暗，选区内 100% 透亮原图，方便精准对齐边界。
        let maskPath = NSBezierPath(rect: bounds)
        if !selection.isEmpty {
            maskPath.appendRect(selection)
            maskPath.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.38).setFill()
        maskPath.fill()

        let outOfBounds = isOutOfBounds

        // 高亮当前目标窗口边界，帮助用户避免跨窗口框选。
        if let guide = activeTargetWindow {
            let guidePath = NSBezierPath(roundedRect: guide.rect, xRadius: 8, yRadius: 8)
            let dash: [CGFloat] = [6, 4]
            guidePath.setLineDash(dash, count: 2, phase: 0)
            guidePath.lineWidth = 1.8
            (outOfBounds ? NSColor.systemOrange : NSColor.systemTeal.withAlphaComponent(0.85)).setStroke()
            guidePath.stroke()

            let tagStr = "\(guide.appName) · 目标窗口边界" as NSString
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let tagSize = tagStr.size(withAttributes: tagAttrs)
            let tagW = tagSize.width + 12, tagH = tagSize.height + 5
            let tagX = min(max(guide.rect.minX + 8, bounds.minX + 8), bounds.maxX - tagW - 8)
            let maxTagY = bounds.maxY - max(8, topSafeInset + 6) - tagH
            let tagY = min(guide.rect.maxY + 4, maxTagY)
            let tagRect = NSRect(x: tagX, y: tagY, width: tagW, height: tagH)
            let tagBg = NSBezierPath(roundedRect: tagRect, xRadius: 5, yRadius: 5)
            (outOfBounds ? NSColor.systemOrange.withAlphaComponent(0.92) : NSColor.systemTeal.withAlphaComponent(0.88)).setFill()
            tagBg.fill()
            tagStr.draw(at: NSPoint(x: tagRect.minX + 6, y: tagRect.minY + 2.5), withAttributes: tagAttrs)
        }

        if !selection.isEmpty {
            let accentColor = outOfBounds ? NSColor.systemOrange : NSColor.controlAccentColor

            let outer = NSBezierPath(rect: selection.insetBy(dx: -0.75, dy: -0.75))
            NSColor.white.withAlphaComponent(0.78).setStroke()
            outer.lineWidth = 1
            outer.stroke()

            let border = NSBezierPath(rect: selection)
            accentColor.setStroke()
            border.lineWidth = 1.6
            border.stroke()

            if isAdjusting {
                // 微调态：绘制 8 个可拖拽手柄（四角圆形、四边短胶囊）
                let minX = selection.minX, maxX = selection.maxX, midX = selection.midX
                let minY = selection.minY, maxY = selection.maxY, midY = selection.midY
                for pt in [NSPoint(x: minX, y: minY), NSPoint(x: maxX, y: minY), NSPoint(x: minX, y: maxY), NSPoint(x: maxX, y: maxY)] {
                    let dot = NSBezierPath(ovalIn: NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
                    NSColor.white.setFill(); dot.fill()
                    accentColor.setStroke(); dot.lineWidth = 2; dot.stroke()
                }
                for rect in [
                    NSRect(x: midX - 11, y: maxY - 3.5, width: 22, height: 7),
                    NSRect(x: midX - 11, y: minY - 3.5, width: 22, height: 7),
                    NSRect(x: minX - 3.5, y: midY - 11, width: 7, height: 22),
                    NSRect(x: maxX - 3.5, y: midY - 11, width: 7, height: 22),
                ] {
                    let pill = NSBezierPath(roundedRect: rect, xRadius: 3.5, yRadius: 3.5)
                    NSColor.white.setFill(); pill.fill()
                    accentColor.setStroke(); pill.lineWidth = 1.6; pill.stroke()
                }
            } else {
                // 拖动中：四角 L 形精致角标
                let arm = min(14.0, selection.width * 0.25, selection.height * 0.25)
                let corners = NSBezierPath()
                corners.lineWidth = 2.5
                corners.lineCapStyle = .round
                corners.lineJoinStyle = .round
                let minX = selection.minX, maxX = selection.maxX, minY = selection.minY, maxY = selection.maxY
                corners.move(to: NSPoint(x: minX, y: minY + arm)); corners.line(to: NSPoint(x: minX, y: minY)); corners.line(to: NSPoint(x: minX + arm, y: minY))
                corners.move(to: NSPoint(x: maxX - arm, y: minY)); corners.line(to: NSPoint(x: maxX, y: minY)); corners.line(to: NSPoint(x: maxX, y: minY + arm))
                corners.move(to: NSPoint(x: minX, y: maxY - arm)); corners.line(to: NSPoint(x: minX, y: maxY)); corners.line(to: NSPoint(x: minX + arm, y: maxY))
                corners.move(to: NSPoint(x: maxX - arm, y: maxY)); corners.line(to: NSPoint(x: maxX, y: maxY)); corners.line(to: NSPoint(x: maxX, y: maxY - arm))
                NSColor.white.setStroke()
                corners.stroke()
            }

            // 尺寸胶囊（等宽数字，拖动不抖动）
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let sizeStr = outOfBounds
                ? "\(Int(selection.width)) × \(Int(selection.height)) · 越界"
                : "\(Int(selection.width)) × \(Int(selection.height))"
            let sizeText = sizeStr as NSString
            let textSize = sizeText.size(withAttributes: attrs)
            let padH: CGFloat = 8, padV: CGFloat = 4
            let w = textSize.width + padH * 2, h = textSize.height + padV * 2
            let x = min(max(selection.minX, bounds.minX + 6), bounds.maxX - w - 6)
            let y = selection.maxY + 8 + h <= bounds.maxY ? selection.maxY + 8 : selection.maxY - h - 8
            let pill = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 6, yRadius: 6)
            (outOfBounds ? NSColor.systemOrange.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.76)).setFill()
            pill.fill()
            NSColor.white.withAlphaComponent(0.22).setStroke(); pill.lineWidth = 0.5; pill.stroke()
            sizeText.draw(at: NSPoint(x: x + padH, y: y + padV), withAttributes: attrs)
        }

        // 屏幕顶部居中的半透明黑磨砂胶囊提示条
        let isWarn = warningText != nil || outOfBounds
        let defaultTip = isAdjusting
            ? "拖动四边/四角微调 · 拖动内部平移 · 方向键精调 · Enter 开始 · Esc 取消"
            : "拖动框选滚动区域 · 避开顶部固定栏 · 右键或 Esc 取消"
        let tipStr = warningText ?? (outOfBounds ? "选区超出当前目标窗口边界 · 请向内拖动边缘对齐" : defaultTip)
        let tip = tipStr as NSString
        let tipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isWarn ? NSColor.systemYellow : NSColor.white
        ]
        let tipSize = tip.size(withAttributes: tipAttrs)
        let padH: CGFloat = 16, padV: CGFloat = 8
        let pillW = min(max(120, bounds.width - 32), tipSize.width + padH * 2)
        let pillH = tipSize.height + padV * 2
        let topMargin = max(28, topSafeInset + 12)
        let pillRect = NSRect(x: (bounds.width - pillW) / 2, y: bounds.height - pillH - topMargin, width: pillW, height: pillH)
        let tipBg = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
        NSColor.black.withAlphaComponent(0.76).setFill(); tipBg.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke(); tipBg.lineWidth = 0.5; tipBg.stroke()
        tip.draw(in: NSRect(x: pillRect.minX + padH, y: pillRect.minY + padV, width: pillW - padH * 2, height: tipSize.height + 2), withAttributes: tipAttrs)
    }
}
