import Cocoa

/// 目标屏幕局部坐标（Cocoa 左下原点）下的可见普通窗口信息，用于框选时高亮边界、越界检测、磁吸与一键选窗。
struct WindowGuide {
    let rect: NSRect
    let appName: String
    var bundleID: String? = nil
    var ownerPID: pid_t = 0
}

// 框选覆盖层只处理输入、窗口边界引导与微调绘制，不申请权限或管理采集会话。
final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    /// 全屏框选遮罩必须严格贴合物理 `screen.frame`，禁止 AppKit 因菜单栏安全区自动下压窗口帧。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// 带 1.0s 自动开滚倒计时进度描边与填充动画的主操作按钮。
private final class CountdownStartButton: NSButton {
    /// `nil` 表示静态微调态；`0...1` 表示松手自动开滚倒计时进度。
    var countdownProgress: CGFloat? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let progress = countdownProgress, isEnabled else { return }
        let clamped = min(1, max(0, progress))
        let fillRect = NSRect(x: 4, y: 3, width: max(0, (bounds.width - 8) * (1 - clamped)), height: bounds.height - 6)
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2.5), xRadius: 5, yRadius: 5)
        clip.addClip()
        NSColor.white.withAlphaComponent(0.24).setFill()
        fillRect.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class SelectionView: NSView {
    /// 与 windowCrop 共用的贴边容差（pt），避免 UI 判合法却在启动采集时因 1~2pt 误差被拒。
    static let windowEdgeTolerance: CGFloat = 2.5
    /// 窗口边缘磁吸半径（按住 ⌥ Option 可临时绕过磁吸）。
    private static let magneticSnapDistance: CGFloat = 8.0
    private static let autoStartDuration: TimeInterval = 1.0

    private enum DragMode {
        case none, draw, move
        case resizeN, resizeS, resizeW, resizeE
        case resizeNW, resizeNE, resizeSW, resizeSE
    }

    var windowGuides: [WindowGuide] = []
    var initialAutomatic: Bool = true
    var autoStartEnabled: Bool = true
    var topSafeInset: CGFloat = 0
    var bottomSafeInset: CGFloat = 0
    var leftSafeInset: CGFloat = 0
    var rightSafeInset: CGFloat = 0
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

    // 1.0s 松手自动开滚倒计时状态
    private var countdownTimer: Timer?
    private var countdownStartTime: TimeInterval = 0
    private var countdownReleasePoint: NSPoint = .zero
    private var isCountingDown: Bool { countdownTimer != nil }

    // 选区下方浮动确认条（微调态可见）
    private var confirmBar: AdaptiveEffectView?
    private var startButton: CountdownStartButton?
    private var modeSegment: NSSegmentedControl?

    private static let nwseCursor: NSCursor = makeDiagonalResizeCursor(nwToSE: true)
    private static let neswCursor: NSCursor = makeDiagonalResizeCursor(nwToSE: false)

    override var acceptsFirstResponder: Bool { true }

    deinit {
        countdownTimer?.invalidate()
    }

    private static func makeDiagonalResizeCursor(nwToSE: Bool) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            let p1 = nwToSE ? NSPoint(x: 3, y: 15) : NSPoint(x: 15, y: 15)
            let p2 = nwToSE ? NSPoint(x: 15, y: 3) : NSPoint(x: 3, y: 3)

            func strokeArrow(width: CGFloat, color: NSColor) {
                let path = NSBezierPath()
                path.lineWidth = width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.move(to: p1)
                path.line(to: p2)
                if nwToSE {
                    path.move(to: NSPoint(x: 3, y: 10)); path.line(to: p1); path.line(to: NSPoint(x: 8, y: 15))
                    path.move(to: NSPoint(x: 10, y: 3)); path.line(to: p2); path.line(to: NSPoint(x: 15, y: 8))
                } else {
                    path.move(to: NSPoint(x: 10, y: 15)); path.line(to: p1); path.line(to: NSPoint(x: 15, y: 10))
                    path.move(to: NSPoint(x: 3, y: 8)); path.line(to: p2); path.line(to: NSPoint(x: 8, y: 3))
                }
                color.setStroke()
                path.stroke()
            }
            strokeArrow(width: 3.4, color: .white)
            strokeArrow(width: 1.6, color: .black)
            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: 9, y: 9))
    }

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
        case .resizeNW, .resizeSE: return Self.nwseCursor
        case .resizeNE, .resizeSW: return Self.neswCursor
        case .move: return .openHand
        default: return .crosshair
        }
    }

    private func startAutoStartCountdown(releasePoint: NSPoint) {
        cancelAutoStartCountdown()
        guard autoStartEnabled, !isOutOfBounds else { return }
        countdownStartTime = CACurrentMediaTime()
        countdownReleasePoint = releasePoint
        updateStartButtonCountdownUI(remaining: Self.autoStartDuration, progress: 0)
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickAutoStartCountdown()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
        needsDisplay = true
    }

    func cancelAutoStartCountdown() {
        let wasActive = countdownTimer != nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        startButton?.countdownProgress = nil
        startButton?.title = "开始 ↵"
        if wasActive {
            updateConfirmBarPosition()
            needsDisplay = true
        }
    }

    private func tickAutoStartCountdown() {
        guard isAdjusting, !isOutOfBounds else {
            cancelAutoStartCountdown()
            return
        }
        let elapsed = CACurrentMediaTime() - countdownStartTime
        if elapsed >= Self.autoStartDuration {
            cancelAutoStartCountdown()
            confirmSelection()
            return
        }
        let remaining = max(0, Self.autoStartDuration - elapsed)
        let progress = CGFloat(elapsed / Self.autoStartDuration)
        updateStartButtonCountdownUI(remaining: remaining, progress: progress)
    }

    private func updateStartButtonCountdownUI(remaining: TimeInterval, progress: CGFloat) {
        startButton?.countdownProgress = progress
        startButton?.title = String(format: "开始 %.1fs ↵", remaining)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if isCountingDown {
            // 滤除松手瞬间的指尖微颤（≤ 10pt），一旦用户有意识移向手柄、确认条或选区即刻停表转入静态精调态。
            if hypot(p.x - countdownReleasePoint.x, p.y - countdownReleasePoint.y) > 10 ||
                (confirmBar?.isHidden == false && confirmBar!.frame.contains(p)) {
                cancelAutoStartCountdown()
            }
        }
        if let bar = confirmBar, !bar.isHidden, bar.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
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
        cancelAutoStartCountdown()
        guard !selection.isEmpty || isAdjusting || dragMode != .none else { return }
        selection = .zero
        isAdjusting = false
        dragMode = .none
        warningText = nil
        warningReset?.cancel()
        hideConfirmBar()
        needsDisplay = true
    }

    /// 预填历史选区并直接进入静态微调态（供 ⌘⇧8 侦测到目标窗口位移/切换时安全降级复核，不自动抢跑倒计时）。
    func prefillSelection(_ rect: NSRect, warning: String? = nil) {
        cancelAutoStartCountdown()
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

    /// 一键吸附整个目标窗口进入静态微调态（方便用户按需下拉顶边避开标题栏，不触发自动倒计时）。
    private func snapToWindowForFineTuning(_ guide: WindowGuide) -> Bool {
        let clamped = guide.rect.intersection(bounds)
        guard clamped.width >= 100, clamped.height >= 100 else { return false }
        cancelAutoStartCountdown()
        hoveredWindow = guide
        selection = clamped
        isAdjusting = true
        dragMode = .none
        showConfirmBar()
        needsDisplay = true
        return true
    }

    override func mouseDown(with event: NSEvent) {
        onBecameActiveOverlay?()
        window?.makeKey()
        warningText = nil
        warningReset?.cancel()
        let p = convert(event.locationInWindow, from: nil)

        // 点击在确认条内部时先停表再交给子控件处理（点击「开始」本身会立刻触发 confirmSelection）。
        if let bar = confirmBar, !bar.isHidden, bar.frame.contains(p) {
            cancelAutoStartCountdown()
            super.mouseDown(with: event)
            return
        }

        cancelAutoStartCountdown()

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
                if hit == .move { NSCursor.closedHand.set() } else { cursor(for: hit).set() }
                return
            }
            // 在选区外重新拖动或单击另一窗口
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
        cancelAutoStartCountdown()
        done?(nil)
    }

    private func snapCoordinate(_ value: CGFloat, to target: CGFloat, enabled: Bool) -> CGFloat {
        guard enabled, abs(value - target) <= Self.magneticSnapDistance else { return value }
        return target
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragMode != .none else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - dragStartPoint.x
        let dy = p.y - dragStartPoint.y
        let minSide: CGFloat = 100
        let snapEnabled = !event.modifierFlags.contains(.option)
        let guideRect = activeTargetWindow?.rect

        switch dragMode {
        case .draw:
            var x1 = min(dragStartPoint.x, p.x)
            var x2 = max(dragStartPoint.x, p.x)
            var y1 = min(dragStartPoint.y, p.y)
            var y2 = max(dragStartPoint.y, p.y)
            if let g = guideRect {
                if p.x <= dragStartPoint.x { x1 = snapCoordinate(x1, to: g.minX, enabled: snapEnabled) }
                if p.x >= dragStartPoint.x { x2 = snapCoordinate(x2, to: g.maxX, enabled: snapEnabled) }
                if p.y <= dragStartPoint.y { y1 = snapCoordinate(y1, to: g.minY, enabled: snapEnabled) }
                if p.y >= dragStartPoint.y { y2 = snapCoordinate(y2, to: g.maxY, enabled: snapEnabled) }
            }
            selection = NSRect(x: x1, y: y1, width: max(0, x2 - x1), height: max(0, y2 - y1))
        case .move:
            var next = dragStartRect.offsetBy(dx: dx, dy: dy)
            if let g = guideRect, snapEnabled {
                if abs(next.minX - g.minX) <= Self.magneticSnapDistance { next.origin.x = g.minX }
                else if abs(next.maxX - g.maxX) <= Self.magneticSnapDistance { next.origin.x = g.maxX - next.width }
                if abs(next.minY - g.minY) <= Self.magneticSnapDistance { next.origin.y = g.minY }
                else if abs(next.maxY - g.maxY) <= Self.magneticSnapDistance { next.origin.y = g.maxY - next.height }
            }
            next.origin.x = min(max(bounds.minX, next.origin.x), bounds.maxX - next.width)
            next.origin.y = min(max(bounds.minY, next.origin.y), bounds.maxY - next.height)
            selection = next
        case .resizeE:
            var maxX = min(bounds.maxX, dragStartRect.minX + max(minSide, dragStartRect.width + dx))
            if let g = guideRect { maxX = max(dragStartRect.minX + minSide, snapCoordinate(maxX, to: g.maxX, enabled: snapEnabled)) }
            selection = NSRect(x: dragStartRect.minX, y: dragStartRect.minY, width: maxX - dragStartRect.minX, height: dragStartRect.height)
        case .resizeW:
            var minX = max(bounds.minX, min(dragStartRect.maxX - minSide, dragStartRect.minX + dx))
            if let g = guideRect { minX = min(dragStartRect.maxX - minSide, snapCoordinate(minX, to: g.minX, enabled: snapEnabled)) }
            selection = NSRect(x: minX, y: dragStartRect.minY, width: dragStartRect.maxX - minX, height: dragStartRect.height)
        case .resizeN:
            var maxY = min(bounds.maxY, dragStartRect.minY + max(minSide, dragStartRect.height + dy))
            if let g = guideRect { maxY = max(dragStartRect.minY + minSide, snapCoordinate(maxY, to: g.maxY, enabled: snapEnabled)) }
            selection = NSRect(x: dragStartRect.minX, y: dragStartRect.minY, width: dragStartRect.width, height: maxY - dragStartRect.minY)
        case .resizeS:
            var minY = max(bounds.minY, min(dragStartRect.maxY - minSide, dragStartRect.minY + dy))
            if let g = guideRect { minY = min(dragStartRect.maxY - minSide, snapCoordinate(minY, to: g.minY, enabled: snapEnabled)) }
            selection = NSRect(x: dragStartRect.minX, y: minY, width: dragStartRect.width, height: dragStartRect.maxY - minY)
        case .resizeNE:
            var maxX = min(bounds.maxX, dragStartRect.minX + max(minSide, dragStartRect.width + dx))
            var maxY = min(bounds.maxY, dragStartRect.minY + max(minSide, dragStartRect.height + dy))
            if let g = guideRect {
                maxX = max(dragStartRect.minX + minSide, snapCoordinate(maxX, to: g.maxX, enabled: snapEnabled))
                maxY = max(dragStartRect.minY + minSide, snapCoordinate(maxY, to: g.maxY, enabled: snapEnabled))
            }
            selection = NSRect(x: dragStartRect.minX, y: dragStartRect.minY, width: maxX - dragStartRect.minX, height: maxY - dragStartRect.minY)
        case .resizeNW:
            var minX = max(bounds.minX, min(dragStartRect.maxX - minSide, dragStartRect.minX + dx))
            var maxY = min(bounds.maxY, dragStartRect.minY + max(minSide, dragStartRect.height + dy))
            if let g = guideRect {
                minX = min(dragStartRect.maxX - minSide, snapCoordinate(minX, to: g.minX, enabled: snapEnabled))
                maxY = max(dragStartRect.minY + minSide, snapCoordinate(maxY, to: g.maxY, enabled: snapEnabled))
            }
            selection = NSRect(x: minX, y: dragStartRect.minY, width: dragStartRect.maxX - minX, height: maxY - dragStartRect.minY)
        case .resizeSE:
            var maxX = min(bounds.maxX, dragStartRect.minX + max(minSide, dragStartRect.width + dx))
            var minY = max(bounds.minY, min(dragStartRect.maxY - minSide, dragStartRect.minY + dy))
            if let g = guideRect {
                maxX = max(dragStartRect.minX + minSide, snapCoordinate(maxX, to: g.maxX, enabled: snapEnabled))
                minY = min(dragStartRect.maxY - minSide, snapCoordinate(minY, to: g.minY, enabled: snapEnabled))
            }
            selection = NSRect(x: dragStartRect.minX, y: minY, width: maxX - dragStartRect.minX, height: dragStartRect.maxY - minY)
        case .resizeSW:
            var minX = max(bounds.minX, min(dragStartRect.maxX - minSide, dragStartRect.minX + dx))
            var minY = max(bounds.minY, min(dragStartRect.maxY - minSide, dragStartRect.minY + dy))
            if let g = guideRect {
                minX = min(dragStartRect.maxX - minSide, snapCoordinate(minX, to: g.minX, enabled: snapEnabled))
                minY = min(dragStartRect.maxY - minSide, snapCoordinate(minY, to: g.minY, enabled: snapEnabled))
            }
            selection = NSRect(x: minX, y: minY, width: dragStartRect.maxX - minX, height: dragStartRect.maxY - minY)
        case .none:
            break
        }

        if isAdjusting { updateConfirmBarPosition() }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let wasDraw = dragMode == .draw
        let prevMode = dragMode
        dragMode = .none

        if wasDraw {
            let dragDist = hypot(p.x - dragStartPoint.x, p.y - dragStartPoint.y)
            // 单击目标窗口（未拖拽）：一键吸附填充整个目标窗口并停在静态微调态（方便下拉顶边避开标题栏）。
            if dragDist < 6, let guide = windowContaining(p) ?? hoveredWindow, snapToWindowForFineTuning(guide) {
                return
            }
            guard selection.width >= 100 && selection.height >= 100 else {
                selection = .zero
                showTooSmallWarning()
                return
            }
            isAdjusting = true
            showConfirmBar()
            if autoStartEnabled && !isOutOfBounds {
                startAutoStartCountdown(releasePoint: p)
            }
        } else if isAdjusting {
            if prevMode == .move { cursor(for: hitTestHandle(p)).set() }
            updateConfirmBarPosition()
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            cancelAutoStartCountdown()
            done?(nil)
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76) && isAdjusting { // Return / Enter
            cancelAutoStartCountdown()
            confirmSelection()
            return
        }
        if event.keyCode == 49 { // Space：倒计时中按空格即停表精调；未框选时按空格吸附当前悬停窗口
            if isCountingDown {
                cancelAutoStartCountdown()
                return
            }
            if !isAdjusting {
                let mouseInWin = window?.mouseLocationOutsideOfEventStream ?? .zero
                let localPt = convert(mouseInWin, from: nil)
                if let guide = windowContaining(localPt) ?? hoveredWindow, snapToWindowForFineTuning(guide) {
                    return
                }
            }
        }
        if isAdjusting && !selection.isEmpty {
            cancelAutoStartCountdown()
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let resizeMode = event.modifierFlags.contains(.option)
            let minSide: CGFloat = 100
            if resizeMode {
                switch event.keyCode {
                case 123: // ⌥ + Left：收缩右边缘减小宽度
                    selection.size.width = max(minSide, selection.width - step)
                case 124: // ⌥ + Right：向右扩展宽度
                    selection.size.width = min(bounds.maxX - selection.minX, selection.width + step)
                case 125: // ⌥ + Down：向下扩展底边增加高度
                    let newMinY = max(bounds.minY, selection.minY - step)
                    selection = NSRect(x: selection.minX, y: newMinY, width: selection.width, height: selection.maxY - newMinY)
                case 126: // ⌥ + Up：上收底边减小高度
                    let newH = max(minSide, selection.height - step)
                    selection = NSRect(x: selection.minX, y: selection.maxY - newH, width: selection.width, height: newH)
                default:
                    super.keyDown(with: event); return
                }
            } else {
                switch event.keyCode {
                case 123: selection.origin.x = max(bounds.minX, selection.origin.x - step) // Left
                case 124: selection.origin.x = min(bounds.maxX - selection.width, selection.origin.x + step) // Right
                case 125: selection.origin.y = max(bounds.minY, selection.origin.y - step) // Down
                case 126: selection.origin.y = min(bounds.maxY - selection.height, selection.origin.y + step) // Up
                default: super.keyDown(with: event); return
                }
            }
            updateConfirmBarPosition()
            needsDisplay = true
            return
        }
        super.keyDown(with: event)
    }

    @objc private func confirmSelection() {
        cancelAutoStartCountdown()
        guard !selection.isEmpty, selection.width >= 100, selection.height >= 100 else { return }
        if isOutOfBounds {
            showWarning("选区超出当前目标窗口边界，请向内收缩后再开始")
            return
        }
        done?(selection)
    }

    @objc private func cancelSelection() {
        cancelAutoStartCountdown()
        done?(nil)
    }

    @objc private func modeSegmentChanged(_ sender: NSSegmentedControl) {
        cancelAutoStartCountdown()
        let isAuto = sender.selectedSegment == 0
        initialAutomatic = isAuto
        onModeChanged?(isAuto)
    }

    private func showConfirmBar() {
        if confirmBar == nil {
            let bar = AdaptiveEffectView(frame: NSRect(x: 0, y: 0, width: 330, height: 38))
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
            stack.spacing = 7
            stack.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
                stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
            ])

            // 遵循 macOS HIG 顺序：[取消]  [本次: 自动 | 手动]  [开始 ↵]
            let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelSelection))
            cancelBtn.bezelStyle = .rounded
            cancelBtn.controlSize = .small
            cancelBtn.setAccessibilityLabel("取消框选")

            let seg = NSSegmentedControl(labels: ["自动", "手动"], trackingMode: .selectOne, target: self, action: #selector(modeSegmentChanged(_:)))
            seg.controlSize = .small
            seg.selectedSegment = initialAutomatic ? 0 : 1
            seg.toolTip = "切换本次截图滚动方式（不改写全局默认设置）"
            seg.setAccessibilityLabel("切换本次自动或手动滚动")

            let startBtn = CountdownStartButton(title: "开始 ↵", target: self, action: #selector(confirmSelection))
            startBtn.bezelStyle = .rounded
            startBtn.controlSize = .small
            startBtn.bezelColor = .controlAccentColor
            startBtn.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
            startBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
            startBtn.setAccessibilityLabel("开始长截图")

            stack.addArrangedSubview(cancelBtn)
            stack.addArrangedSubview(seg)
            stack.addArrangedSubview(startBtn)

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
        cancelAutoStartCountdown()
        confirmBar?.isHidden = true
    }

    private func updateConfirmBarPosition() {
        guard let bar = confirmBar else { return }
        startButton?.isEnabled = !isOutOfBounds
        bar.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(268, bar.fittingSize.width), height: 36)
        let minX = bounds.minX + leftSafeInset + 10
        let maxX = bounds.maxX - rightSafeInset - size.width - 10
        let x = min(max(minX, selection.midX - size.width / 2), max(minX, maxX))

        let safeBottom = bounds.minY + bottomSafeInset + 12
        let safeTop = bounds.maxY - max(28, topSafeInset + 12) - 44
        let yBelow = selection.minY - size.height - 10
        let yAbove = selection.maxY + 10
        let y: CGFloat
        if yBelow >= safeBottom {
            y = yBelow
        } else if yAbove + size.height <= safeTop {
            y = yAbove
        } else {
            y = max(safeBottom, selection.minY + 10)
        }
        bar.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func showTooSmallWarning() {
        showWarning("选区过小（需 ≥ 100 × 100），请拖动框选或直接单击目标窗口")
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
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

        // 预先计算选区尺寸胶囊位置，避免目标窗口贴近菜单栏顶边时「窗口边界」标签与尺寸胶囊在左上角互相叠压。
        var precomputedSizePill: (rect: NSRect, text: NSString, attrs: [NSAttributedString.Key: Any], padH: CGFloat, padV: CGFloat)?
        if !selection.isEmpty {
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
            let maxSizeY = bounds.maxY - max(8, topSafeInset + 6) - h
            let y = selection.maxY + 8 + h <= maxSizeY ? selection.maxY + 8 : max(selection.minY + 8, selection.maxY - h - 8)
            precomputedSizePill = (NSRect(x: x, y: y, width: w, height: h), sizeText, attrs, padH, padV)
        }

        // 高亮当前目标窗口边界，帮助用户避免跨窗口框选并提示可一键单击选窗。
        if let guide = activeTargetWindow {
            let guidePath = NSBezierPath(roundedRect: guide.rect, xRadius: 8, yRadius: 8)
            let dash: [CGFloat] = [6, 4]
            guidePath.setLineDash(dash, count: 2, phase: 0)
            guidePath.lineWidth = 1.8
            (outOfBounds ? NSColor.systemOrange : NSColor.systemTeal.withAlphaComponent(0.85)).setStroke()
            guidePath.stroke()

            let tagSuffix = (!isAdjusting && selection.isEmpty) ? " · 单击或按空格选定窗口" : " · 目标窗口边界"
            let tagStr = "\(guide.appName)\(tagSuffix)" as NSString
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let tagSize = tagStr.size(withAttributes: tagAttrs)
            let tagW = tagSize.width + 12, tagH = tagSize.height + 5
            var tagX = min(max(guide.rect.minX + 8, bounds.minX + 8), bounds.maxX - tagW - 8)
            let maxTagY = bounds.maxY - max(8, topSafeInset + 6) - tagH
            var tagY = min(guide.rect.maxY + 4, maxTagY)
            if let sizePill = precomputedSizePill {
                let candidate = NSRect(x: tagX, y: tagY, width: tagW, height: tagH)
                if candidate.intersects(sizePill.rect.insetBy(dx: -6, dy: -4)) {
                    let rightX = sizePill.rect.maxX + 6
                    if rightX + tagW <= bounds.maxX - 8 {
                        tagX = rightX
                        tagY = min(maxTagY, round(sizePill.rect.midY - tagH / 2))
                    } else {
                        tagY = max(bounds.minY + 8, sizePill.rect.minY - tagH - 6)
                    }
                }
            }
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
            if let sizePill = precomputedSizePill {
                let pill = NSBezierPath(roundedRect: sizePill.rect, xRadius: 6, yRadius: 6)
                (outOfBounds ? NSColor.systemOrange.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.76)).setFill()
                pill.fill()
                NSColor.white.withAlphaComponent(0.22).setStroke(); pill.lineWidth = 0.5; pill.stroke()
                sizePill.text.draw(
                    at: NSPoint(x: sizePill.rect.minX + sizePill.padH, y: sizePill.rect.minY + sizePill.padV),
                    withAttributes: sizePill.attrs
                )
            }
        }

        // 屏幕顶部居中的半透明黑磨砂胶囊提示条（按刘海/菜单栏安全边距下移）
        let isWarn = warningText != nil || outOfBounds
        let idleTip = autoStartEnabled
            ? "拖动框选（松手 1s 自动开始）· 单击或按空格吸附窗口 · 按住 ⌥ 暂停磁吸 · Esc 取消"
            : "拖动框选滚动区域 · 单击或按空格吸附窗口 · 右键或 Esc 取消"
        let adjustTip = isCountingDown
            ? "即将自动开始… 移动鼠标或按任意方向键/空格即可停下精调 · Enter 立即开始"
            : "拖动边缘微调 · 方向键平移（⌥+方向键调大小）· Enter 开始 · Esc 取消"
        let defaultTip = isAdjusting ? adjustTip : idleTip
        let tipStr = warningText ?? (outOfBounds ? "选区超出当前目标窗口边界 · 请向内拖动边缘对齐" : defaultTip)
        let tip = tipStr as NSString
        let tipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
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
