import Cocoa

// 截图期间的浮动进度、缩略图与不入镜选区边框浮层。
// Floating progress HUD shown during capture. It must never steal key status
// from the target app, so it stays clickable without activating this app.
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
}

/// 像素级对齐目标选区的穿透呼吸框浮层窗口：
/// 外扩 `innerInset`（24pt）留出外发光与顶部徽章空间时可能越过 `visibleFrame.maxY`（进入菜单栏下方），
/// 必须原样保留请求帧，禁止 AppKit `constrainFrameRect` 将窗口整体向下推离真实采集区域。
final class CaptureBorderWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// 采集期间贴在目标选区外缘的呼吸边框视图（鼠标完全穿透，且窗口独立采集永不入镜）。
final class CaptureBorderView: NSView {
    enum Style { case auto, manual, paused, warning(String) }

    var style: Style = .auto {
        didSet {
            syncBreathingAnimation()
            needsDisplay = true
        }
    }
    var innerInset: CGFloat = 24
    var maxVisibleLocalY: CGFloat = .greatestFiniteMagnitude
    var minVisibleLocalY: CGFloat = -.greatestFiniteMagnitude

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        syncBreathingAnimation()
    }

    func syncBreathingAnimation() {
        wantsLayer = true
        guard let layer else { return }
        let shouldBreathe: Bool
        if window == nil {
            shouldBreathe = false
        } else if case .paused = style {
            shouldBreathe = false
        } else {
            shouldBreathe = true
        }
        if shouldBreathe {
            if layer.animation(forKey: "captureBreathing") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.66
                anim.toValue = 1.0
                anim.duration = 1.15
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(anim, forKey: "captureBreathing")
            }
        } else {
            layer.removeAnimation(forKey: "captureBreathing")
            layer.opacity = 0.86
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: innerInset, dy: innerInset)
        guard rect.width > 10, rect.height > 10 else { return }

        let color: NSColor
        let badgeText: String
        switch style {
        case .auto:
            color = .systemGreen
            badgeText = "● 自动采集中"
        case .manual:
            color = .systemBlue
            badgeText = "● 手动采集中"
        case .paused:
            color = .systemOrange
            badgeText = "⏸ 已暂停 · 切回目标窗口继续"
        case .warning(let msg):
            color = .systemOrange
            badgeText = "⚠ \(msg)"
        }

        let outerGlow = NSBezierPath(roundedRect: rect.insetBy(dx: -2, dy: -2), xRadius: 4, yRadius: 4)
        color.withAlphaComponent(0.22).setStroke()
        outerGlow.lineWidth = 4
        outerGlow.stroke()

        let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
        let dash: [CGFloat] = [7, 4]
        path.setLineDash(dash, count: 2, phase: 0)
        color.setStroke()
        path.lineWidth = 1.8
        path.stroke()

        // 状态徽章：优先置于选区正上方；贴近菜单栏/刘海顶边时自动下翻至底边或内收左上角（单窗口独立采集不入镜）。
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let ns = badgeText as NSString
        let ts = ns.size(withAttributes: attrs)
        let bw = min(rect.width, ts.width + 12)
        let bh = ts.height + 4
        let aboveY = rect.maxY + 4
        let belowY = rect.minY - bh - 4
        let topLimit = min(bounds.maxY - 2, maxVisibleLocalY - 2)
        let bottomLimit = max(2, minVisibleLocalY + 2)
        let bx: CGFloat
        let by: CGFloat
        if aboveY + bh <= topLimit {
            bx = rect.minX
            by = aboveY
        } else if belowY >= bottomLimit {
            bx = rect.minX
            by = belowY
        } else {
            bx = rect.minX + 6
            by = rect.maxY - bh - 6
        }
        let badgeRect = NSRect(x: bx, y: by, width: bw, height: bh)
        let bg = NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5)
        color.withAlphaComponent(0.92).setFill()
        bg.fill()
        ns.draw(in: NSRect(x: badgeRect.minX + 6, y: badgeRect.minY + 2, width: bw - 12, height: ts.height), withAttributes: attrs)
    }
}

// 防止长图缩略图后台渲染堆积，并缓存已提交片段的 250px 宽轻量缩略条带，避免 O(N²) 反复重缩原图。
private var hudThumbRendering = false
private var hudThumbRequested = false

private final class HUDThumbCache: @unchecked Sendable {
    private let lock = NSLock()
    private var sourceWidth: Int = 0
    private var thumbWidth: Int = 0
    private var firstPartID: ObjectIdentifier?
    private var sources: [CGImage] = []
    private var strips: [(image: CGImage, origHeight: Int)] = []

    func reset() {
        lock.lock()
        sourceWidth = 0
        thumbWidth = 0
        firstPartID = nil
        sources.removeAll()
        strips.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// 持锁更新增量条带缓存并返回当前条带快照，避免与 hideHUD() 的 reset() 产生竞态。
    func syncAndSnapshot(committed: [CGImage], sourceWidth: Int, thumbWidth: Int) -> [(image: CGImage, origHeight: Int)] {
        let firstID = committed.first.map(ObjectIdentifier.init)
        lock.lock()
        if self.sourceWidth != sourceWidth ||
            self.thumbWidth != thumbWidth ||
            self.firstPartID != firstID {
            self.sourceWidth = sourceWidth
            self.thumbWidth = thumbWidth
            self.firstPartID = firstID
            self.sources.removeAll()
            self.strips.removeAll(keepingCapacity: false)
        }
        // 回滚只会改写后缀。即使回退后又长到相同片数，也只复用仍指向原图的前缀。
        while let last = sources.last, sources.count > committed.count || committed[sources.count - 1] !== last {
            sources.removeLast()
            strips.removeLast()
        }
        let existingCount = self.strips.count
        let existingStrips = self.strips
        lock.unlock()

        guard committed.count > existingCount else { return existingStrips }

        // 仅对新增片段在锁外缩放，避免持锁阻塞主线程 reset()。
        let cs = CGColorSpaceCreateDeviceRGB()
        let stripRatio = Double(thumbWidth) / Double(sourceWidth)
        var newlyRendered: [(image: CGImage, origHeight: Int)] = []
        newlyRendered.reserveCapacity(committed.count - existingCount)
        for i in existingCount..<committed.count {
            let part = committed[i]
            let sh = max(1, Int((Double(part.height) * stripRatio).rounded()))
            if let sctx = CGContext(data: nil, width: thumbWidth, height: sh, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                sctx.interpolationQuality = .none
                sctx.setShouldAntialias(false)
                sctx.setBlendMode(.copy)
                sctx.draw(part, in: CGRect(x: 0, y: 0, width: thumbWidth, height: sh))
                if let small = sctx.makeImage() {
                    newlyRendered.append((small, part.height))
                    continue
                }
            }
            newlyRendered.append((part, part.height))
        }

        lock.lock()
        if self.sourceWidth == sourceWidth &&
            self.thumbWidth == thumbWidth &&
            self.firstPartID == firstID &&
            self.strips.count == existingCount {
            self.strips.append(contentsOf: newlyRendered)
            self.sources = committed
            let result = self.strips
            lock.unlock()
            return result
        }
        lock.unlock()
        return existingStrips + newlyRendered
    }
}

private let hudThumbCache = HUDThumbCache()

extension App {
    private var isHUDCollapsedEffective: Bool {
        hudUserCollapsed || hudAppSwitchCollapsed
    }

    func hudActiveVisibleFrame() -> NSRect {
        let screen = NSScreen.screens.first { $0.frame == captureScreenFrame }
            ?? NSScreen.screens.first { $0.frame.intersects(captureScreenFrame) }
            ?? NSScreen.main
        return screen?.visibleFrame ?? (captureScreenFrame.size == .zero ? NSRect(x: 0, y: 0, width: 1440, height: 900) : captureScreenFrame)
    }

    /// HUD 高度上限：所在屏幕可见高度的 68%。
    var hudMaxHeight: CGFloat {
        (hudActiveVisibleFrame().height * 0.68).rounded(.down)
    }

    /// 顶部固定控制区占用的垂直空间（上下边距 + 进度行 + 状态行 + 可选切段通知行 + 顶部锚定按钮栏）。
    func hudChromeHeight() -> CGFloat {
        guard hudStatus != nil, hudProgress != nil, hudButtons != nil else { return 132 }
        let sealH = (hudSealBanner?.isHidden == false) ? (max(20, hudSealBanner!.fittingSize.height) + 8) : 0
        return 26
            + max(22, hudProgress.fittingSize.height)
            + max(20, hudStatus.fittingSize.height)
            + sealH
            + max(26, hudButtons.fittingSize.height)
            + 24
    }

    /// 优先把 HUD 放在选区外侧空白处（右 → 左 → 屏幕右上角兜底），若侧边空间不足则默认折叠缩略图为紧凑胶囊。
    private func hudOrigin(width: CGFloat, height: CGFloat) -> (origin: NSPoint, autoCollapseForTightSpace: Bool) {
        let vf = hudActiveVisibleFrame()
        let pad: CGFloat = 16
        let sel = captureSelectionScreenRect
        var x = vf.maxX - width - 18
        var y = vf.maxY - height - 18
        var tightSpace = false
        if !sel.isEmpty {
            let rightCandidate = sel.maxX + pad
            let leftCandidate = sel.minX - pad - width
            if rightCandidate + width <= vf.maxX - 8 {
                x = rightCandidate
                y = min(max(vf.minY + 14, sel.maxY - height), vf.maxY - height - 14)
            } else if leftCandidate >= vf.minX + 8 {
                x = leftCandidate
                y = min(max(vf.minY + 14, sel.maxY - height), vf.maxY - height - 14)
            } else {
                tightSpace = true
            }
        }
        y = min(max(vf.minY + 14, y), vf.maxY - height - 14)
        return (NSPoint(x: x, y: y), tightSpace)
    }

    /// 保持 HUD 顶边（maxY）固定，调整高度并严格钳制在屏幕 visibleFrame 内，确保顶部操作按钮绝不跳动或越界。
    func resizeHUDKeepingTopPinned(targetHeight: CGFloat) {
        guard let panel = hud else { return }
        let vf = hudActiveVisibleFrame()
        var frame = panel.frame
        let pinnedTop = min(vf.maxY - 12, max(vf.minY + 140, frame.maxY))
        let maxAllowedH = max(112, pinnedTop - vf.minY - 12)
        let clampedH = min(maxAllowedH, max(112, targetHeight))
        if abs(frame.height - clampedH) > 0.5 || abs(frame.maxY - pinnedTop) > 0.5 {
            frame.size.height = clampedH
            frame.origin.y = pinnedTop - clampedH
            frame.origin.x = min(max(vf.minX + 8, frame.origin.x), vf.maxX - frame.width - 8)
            panel.setFrame(frame, display: true)
        }
    }

    func showCaptureBorder() {
        hideCaptureBorder()
        let sel = captureSelectionScreenRect
        guard !sel.isEmpty else { return }
        let pad: CGFloat = 24
        let frame = sel.insetBy(dx: -pad, dy: -pad)
        let vf = hudActiveVisibleFrame()
        let panel = CaptureBorderWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.setFrame(frame, display: false)

        let view = CaptureBorderView(frame: NSRect(origin: .zero, size: frame.size))
        view.innerInset = pad
        view.maxVisibleLocalY = vf.maxY - panel.frame.minY
        view.minVisibleLocalY = vf.minY - panel.frame.minY
        view.style = sessionAutomatic ? .auto : .manual
        panel.contentView = view
        panel.orderFrontRegardless()
        captureBorderWindow = panel
        captureBorderView = view
    }

    func repositionCaptureBorder() {
        guard let panel = captureBorderWindow, let view = captureBorderView else { return }
        let sel = captureSelectionScreenRect
        guard !sel.isEmpty else { return }
        let pad = view.innerInset
        let frame = sel.insetBy(dx: -pad, dy: -pad)
        let vf = hudActiveVisibleFrame()
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        view.maxVisibleLocalY = vf.maxY - panel.frame.minY
        view.minVisibleLocalY = vf.minY - panel.frame.minY
        view.needsDisplay = true
    }

    func hideCaptureBorder() {
        captureBorderWindow?.orderOut(nil)
        captureBorderWindow = nil
        captureBorderView = nil
    }

    func updateCaptureBorderWarning(_ warning: String?) {
        guard let view = captureBorderView else { return }
        if let warning {
            view.style = .warning(warning)
        } else {
            view.style = sessionAutomatic ? .auto : .manual
        }
    }

    func setHUDSpinnerVisible(_ visible: Bool) {
        guard let spinner = hudSpinner else { return }
        if visible {
            if spinner.isHidden {
                spinner.isHidden = false
                spinner.startAnimation(nil)
            }
        } else if !spinner.isHidden {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
    }

    func showHUDSealNotice(_ message: String) {
        hudSealTask?.cancel()
        guard let banner = hudSealBanner else { return }
        banner.stringValue = "  \(message)  "
        banner.isHidden = false
        applyHUDCollapseLayout()
        hudSealTask = Task { @MainActor [weak self, weak banner] in
            try? await Task.sleep(nanoseconds: 3_600_000_000)
            guard !Task.isCancelled, let self, let banner else { return }
            banner.isHidden = true
            self.applyHUDCollapseLayout()
        }
    }

    func disarmHUDDiscard() {
        hudDiscardResetTask?.cancel()
        hudDiscardResetTask = nil
        hudDiscardArmed = false
        if let btn = hudDiscardButton {
            btn.title = "放弃"
            btn.bezelColor = nil
            btn.contentTintColor = .secondaryLabelColor
        }
    }

    /// 采集期点击「放弃」或按 ⌘.：长图（>3000px 或多段）采用内联二步确认防误触且不弹窗阻断滚动，短图直接放弃。
    @objc func requestHUDDiscard(viaHotkey: Bool = false) {
        guard canDiscardCapture(capturing: capturing, stopping: stopping, hasCapture: hasCapture) else { return }
        let needsTwoStep = capturing && (overallTotalHeight > 3000 || activeSegmentCount > 1)
        if needsTwoStep && !hudDiscardArmed {
            hudDiscardArmed = true
            hudDiscardButton?.title = "确认放弃?"
            hudDiscardButton?.bezelColor = .systemRed
            hudDiscardButton?.contentTintColor = .white
            if viaHotkey {
                showToast("已截取 \(overallTotalHeight) px，3 秒内再按一次 ⌘. 确认放弃", symbol: "trash", duration: 2.6)
            }
            hudDiscardResetTask?.cancel()
            hudDiscardResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_200_000_000)
                guard !Task.isCancelled else { return }
                self?.disarmHUDDiscard()
            }
            return
        }
        disarmHUDDiscard()
        discard()
    }

    @objc private func hudDiscardClicked() {
        requestHUDDiscard(viaHotkey: false)
    }

    @objc private func toggleHUDModeRelay() {
        if sessionAutomatic {
            switchToManualDuringCapture()
        } else {
            resumeAutoDuringCapture()
        }
    }

    @objc func toggleHUDCollapsed() {
        hudUserCollapsed.toggle()
        hudAppSwitchCollapsed = false
        applyHUDCollapseLayout()
        if !isHUDCollapsedEffective {
            refreshThumbnail()
        }
    }

    func setHUDAppSwitchCollapsed(_ collapsed: Bool) {
        guard hudAppSwitchCollapsed != collapsed else { return }
        hudAppSwitchCollapsed = collapsed
        applyHUDCollapseLayout()
        if !isHUDCollapsedEffective {
            refreshThumbnail()
        }
    }

    func applyHUDCollapseLayout() {
        guard hud != nil else { return }
        let collapsed = isHUDCollapsedEffective
        hudThumbBox?.isHidden = collapsed
        let symName = collapsed ? "chevron.down" : "chevron.up"
        hudCollapseButton?.image = NSImage(systemSymbolName: symName, accessibilityDescription: collapsed ? "展开缩略图" : "收起缩略图")
        hudCollapseButton?.toolTip = collapsed ? "展开实时拼接视窗" : "折叠为紧凑状态胶囊"
        if collapsed {
            resizeHUDKeepingTopPinned(targetHeight: hudChromeHeight())
        } else {
            let boxH = max(68, hudThumbHeight?.constant ?? 96)
            resizeHUDKeepingTopPinned(targetHeight: min(hudMaxHeight, hudChromeHeight() + boxH))
        }
    }

    func updateHUDModeAppearance(paused: Bool = false) {
        let dotColor: NSColor
        if paused {
            dotColor = .systemOrange
            captureBorderView?.style = .paused
        } else if sessionAutomatic {
            dotColor = .systemGreen
            captureBorderView?.style = .auto
        } else {
            dotColor = .systemBlue
            captureBorderView?.style = .manual
        }
        hudDot?.layer?.backgroundColor = dotColor.cgColor
        hudModeBadge?.stringValue = paused ? "已暂停" : (sessionAutomatic ? "自动" : "手动")
        hudModeBadge?.textColor = dotColor
        hudModeBadge?.layer?.backgroundColor = dotColor.withAlphaComponent(0.14).cgColor
        if let relayBtn = hudManualButton {
            relayBtn.isHidden = false
            if sessionAutomatic {
                relayBtn.title = "转手动"
                relayBtn.toolTip = "中途切换为手动滚动，不改变下次默认设置"
            } else {
                relayBtn.title = "继续自动"
                relayBtn.toolTip = "恢复自动向下翻页拼接"
            }
        }
    }

    /// 进入 .stopping 收尾等待时禁用 HUD 按钮并展示旋转指示器与收尾文案，与菜单禁用语义保持一致。
    func setHUDStoppingAppearance() {
        disarmHUDDiscard()
        if let buttons = hudButtons {
            for case let button as NSButton in buttons.arrangedSubviews {
                button.isEnabled = false
            }
        }
        setHUDSpinnerVisible(true)
        hudModeBadge?.stringValue = "收尾中"
        hudModeBadge?.textColor = .secondaryLabelColor
        hudModeBadge?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        if !discardPending {
            hudStatus?.stringValue = "正在完成写盘与拼图，请稍候…"
        }
    }

    func showHUD() {
        guard hud == nil else { return }
        hudUserCollapsed = false
        hudAppSwitchCollapsed = false
        disarmHUDDiscard()

        let width: CGFloat = 310
        let initialHeight = min(240.0, hudMaxHeight)
        let panel = HUDWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: initialHeight), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let effect = AdaptiveEffectView(frame: NSRect(x: 0, y: 0, width: width, height: initialHeight))
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.updateAdaptiveBorder()
        panel.contentView = effect

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -13),
        ])

        // 1. 顶部状态行：彩色录制圆点 + 等宽像素高度 + 模式徽章 + 缩略图折叠按钮。
        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 7
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
        ])
        hudDot = dot
        topRow.addArrangedSubview(dot)

        hudProgress = NSTextField(labelWithString: "已截取 0 px")
        hudProgress.font = .monospacedDigitSystemFont(ofSize: 14.5, weight: .semibold)
        hudProgress.textColor = .labelColor
        topRow.addArrangedSubview(hudProgress)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topRow.addArrangedSubview(topSpacer)

        let badge = NSTextField(labelWithString: sessionAutomatic ? "自动" : "手动")
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 6
        badge.layer?.masksToBounds = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        hudModeBadge = badge
        topRow.addArrangedSubview(badge)

        let collapseBtn = NSButton(
            image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "收起缩略图")!,
            target: self,
            action: #selector(toggleHUDCollapsed)
        )
        collapseBtn.bezelStyle = .inline
        collapseBtn.isBordered = false
        collapseBtn.contentTintColor = .secondaryLabelColor
        collapseBtn.toolTip = "折叠为紧凑状态胶囊"
        collapseBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collapseBtn.widthAnchor.constraint(equalToConstant: 20),
            collapseBtn.heightAnchor.constraint(equalToConstant: 20),
        ])
        hudCollapseButton = collapseBtn
        topRow.addArrangedSubview(collapseBtn)

        stack.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 2. 状态副标题行（带按需显示的探底/收尾旋转指示器）
        let statusRow = NSStackView()
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 6
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        hudSpinner = spinner
        statusRow.addArrangedSubview(spinner)

        hudStatus = NSTextField(wrappingLabelWithString: "准备开始…")
        hudStatus.font = .systemFont(ofSize: 11.5)
        hudStatus.textColor = .secondaryLabelColor
        hudStatus.maximumNumberOfLines = 2
        hudStatus.lineBreakMode = .byTruncatingTail
        hudStatus.preferredMaxLayoutWidth = width - 48
        statusRow.addArrangedSubview(hudStatus)

        stack.addArrangedSubview(statusRow)
        statusRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 2.5 独立分段封存通知条（不被每 200ms 的状态刷新覆盖）
        let sealBanner = NSTextField(labelWithString: "")
        sealBanner.font = .systemFont(ofSize: 11, weight: .semibold)
        sealBanner.textColor = .systemTeal
        sealBanner.wantsLayer = true
        sealBanner.layer?.cornerRadius = 5
        sealBanner.layer?.masksToBounds = true
        sealBanner.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.14).cgColor
        sealBanner.isHidden = true
        hudSealBanner = sealBanner
        stack.addArrangedSubview(sealBanner)

        // 3. 顶部固定锚定操作栏：按钮纵坐标恒定不随缩略图下移，「放弃」左置物理隔离 + 内联二步确认。
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 6
        buttons.distribution = .fill
        buttons.setContentHuggingPriority(.required, for: .vertical)
        buttons.setContentCompressionResistancePriority(.required, for: .vertical)

        let discardBtn = NSButton(title: "放弃", target: self, action: #selector(hudDiscardClicked))
        discardBtn.bezelStyle = .rounded
        discardBtn.controlSize = .small
        discardBtn.contentTintColor = .secondaryLabelColor
        discardBtn.toolTip = "放弃当前截图（快捷键：⌘.）"
        discardBtn.setAccessibilityLabel("放弃当前截图")
        hudDiscardButton = discardBtn

        let btnSpacer = NSView()
        btnSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        btnSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let manualBtn = NSButton(title: "转手动", target: self, action: #selector(toggleHUDModeRelay))
        manualBtn.bezelStyle = .rounded
        manualBtn.controlSize = .small
        manualBtn.setAccessibilityLabel("切换自动或手动滚动")
        hudManualButton = manualBtn

        let stopBtn = NSButton(title: "完成 (Esc)", target: self, action: #selector(finish))
        stopBtn.bezelStyle = .rounded
        stopBtn.controlSize = .small
        stopBtn.bezelColor = .controlAccentColor
        stopBtn.toolTip = "完成截取（快捷键：Esc 或 ⌘⇧X）"
        stopBtn.setAccessibilityLabel("完成截取")

        buttons.addArrangedSubview(discardBtn)
        buttons.addArrangedSubview(btnSpacer)
        buttons.addArrangedSubview(manualBtn)
        buttons.addArrangedSubview(stopBtn)
        stack.addArrangedSubview(buttons)
        stack.setVisibilityPriority(.mustHold, for: buttons)
        hudButtons = buttons
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 4. 恒宽「末尾实时跟随视窗（Tail-Follow）」：始终铺满水平宽度展示最新 ~2.3 屏接缝，彻底告别 8px 细牙签。
        let thumbBox = NSView()
        thumbBox.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        thumbBox.layer?.borderWidth = 0.5
        thumbBox.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbBox.layer?.cornerRadius = 8
        thumbBox.layer?.masksToBounds = true
        thumbBox.widthAnchor.constraint(equalToConstant: width - 28).isActive = true
        thumbBox.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        let thumbHeight = thumbBox.heightAnchor.constraint(equalToConstant: 88)
        thumbHeight.priority = .defaultHigh
        thumbHeight.isActive = true
        hudThumbHeight = thumbHeight
        hudThumbBox = thumbBox

        hudPlaceholder = NSTextField(labelWithString: "实时拼接视窗")
        hudPlaceholder.font = .systemFont(ofSize: 11)
        hudPlaceholder.textColor = .tertiaryLabelColor
        hudPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(hudPlaceholder)
        NSLayoutConstraint.activate([
            hudPlaceholder.centerXAnchor.constraint(equalTo: thumbBox.centerXAnchor),
            hudPlaceholder.centerYAnchor.constraint(equalTo: thumbBox.centerYAnchor),
        ])

        hudThumb = NSImageView()
        hudThumb.imageScaling = .scaleProportionallyUpOrDown
        hudThumb.imageAlignment = .alignBottom
        hudThumb.translatesAutoresizingMaskIntoConstraints = false
        hudThumb.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        thumbBox.addSubview(hudThumb)
        NSLayoutConstraint.activate([
            hudThumb.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 4),
            hudThumb.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: -4),
            hudThumb.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 4),
            hudThumb.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: -4),
        ])

        let overflowPill = NSTextField(labelWithString: "")
        overflowPill.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        overflowPill.textColor = .white
        overflowPill.alignment = .center
        overflowPill.wantsLayer = true
        overflowPill.layer?.cornerRadius = 8
        overflowPill.layer?.masksToBounds = true
        overflowPill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        overflowPill.isHidden = true
        overflowPill.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(overflowPill)
        NSLayoutConstraint.activate([
            overflowPill.centerXAnchor.constraint(equalTo: thumbBox.centerXAnchor),
            overflowPill.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 7),
        ])
        hudTailOverflowLabel = overflowPill

        stack.addArrangedSubview(thumbBox)

        updateHUDModeAppearance(paused: false)
        effect.layoutSubtreeIfNeeded()
        let placement = hudOrigin(width: width, height: initialHeight)
        if placement.autoCollapseForTightSpace {
            hudUserCollapsed = true
        }
        panel.setFrameOrigin(placement.origin)
        hud = panel
        applyHUDCollapseLayout()
        panel.orderFrontRegardless()
        showCaptureBorder()
    }

    func hideHUD() {
        hudSealTask?.cancel(); hudSealTask = nil
        hudDiscardResetTask?.cancel(); hudDiscardResetTask = nil
        hudDiscardArmed = false
        hideCaptureBorder()
        hud?.orderOut(nil); hud = nil
        hudStatus = nil; hudProgress = nil; hudThumb = nil; hudPlaceholder = nil
        hudButtons = nil; hudThumbHeight = nil; hudThumbBox = nil
        hudDot = nil; hudModeBadge = nil; hudManualButton = nil
        hudSpinner = nil; hudSealBanner = nil; hudDiscardButton = nil
        hudCollapseButton = nil; hudTailOverflowLabel = nil
        hudUserCollapsed = false; hudAppSwitchCollapsed = false
        hudThumbCache.reset()
    }

    /// 恒宽「末尾实时跟随视窗（Tail-Follow）」渲染：
    /// 始终以 HUD 缩略框全宽（274pt @ Retina 像素密度）渲染最新一段拼接画面，上方超出视窗高度的历史部分给出累计像素提示，
    /// 既保持接缝清晰可读、消除超长截图缩成 8px 细线的问题，又把每次合成开销限制在末尾少数条带（O(1)）。
    func refreshThumbnail() {
        guard let currentPanel = hud, !isHUDCollapsedEffective else { return }
        if hudThumbRendering {
            hudThumbRequested = true
            return
        }
        hudThumbRequested = false
        let committed = stitcher.committedParts
        let tailStrip = stitcher.tailStrip
        let capturedHeight = totalHeight
        guard let first = committed.first ?? tailStrip, first.width > 0, capturedHeight > 0 else { return }

        let vf = hudActiveVisibleFrame()
        let pinnedTop = min(vf.maxY - 12, currentPanel.frame.maxY)
        let availBelowTop = max(180.0, Double(pinnedTop - vf.minY - 14))
        let maxPanelH = min(Double(hudMaxHeight), availBelowTop)
        let chrome = Double(hudChromeHeight())
        let boxInnerPtW = 274.0
        let maxThumbPtH = min(232.0, max(68.0, maxPanelH - chrome - 8.0))

        let ptPerSourcePx = boxInnerPtW / Double(first.width)
        let fullPtH = Double(capturedHeight) * ptPerSourcePx
        let displayPtH = max(24.0, min(maxThumbPtH, fullPtH))
        let visibleSourcePx = min(capturedHeight, max(1, Int((displayPtH / ptPerSourcePx).rounded())))
        let startSourceY = max(0, capturedHeight - visibleSourcePx)
        let hiddenAbovePx = sealedTotalHeight + startSourceY

        let backingScale = max(1.0, Double(currentPanel.backingScaleFactor))
        let renderW = max(1, min(first.width, Int((boxInnerPtW * backingScale).rounded())))
        let renderH = max(1, Int((displayPtH * backingScale).rounded()))

        hudThumbRendering = true
        Task { @MainActor [weak self] in
            let thumb = await Task.detached(priority: .utility) { () -> CGImage? in
                let strips = hudThumbCache.syncAndSnapshot(committed: committed, sourceWidth: first.width, thumbWidth: renderW)
                let cs = CGColorSpaceCreateDeviceRGB()
                guard let ctx = CGContext(
                    data: nil,
                    width: renderW,
                    height: renderH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return nil }
                ctx.interpolationQuality = .low
                ctx.setShouldAntialias(true)
                ctx.setBlendMode(.copy)

                let scaleY = Double(renderH) / Double(visibleSourcePx)
                var consumed = 0
                for item in strips {
                    let segStart = consumed
                    consumed += item.origHeight
                    let segEnd = consumed
                    if segEnd <= startSourceY { continue }
                    let top = (Double(segStart - startSourceY) * scaleY).rounded()
                    let bottom = (Double(segEnd - startSourceY) * scaleY).rounded()
                    if bottom > top {
                        ctx.draw(item.image, in: CGRect(x: 0, y: Double(renderH) - bottom, width: Double(renderW), height: bottom - top))
                    }
                }
                if let tail = tailStrip {
                    let segStart = consumed
                    consumed += tail.height
                    let segEnd = consumed
                    if segEnd > startSourceY {
                        let top = (Double(segStart - startSourceY) * scaleY).rounded()
                        let bottom = (Double(segEnd - startSourceY) * scaleY).rounded()
                        if bottom > top {
                            ctx.draw(tail, in: CGRect(x: 0, y: Double(renderH) - bottom, width: Double(renderW), height: bottom - top))
                        }
                    }
                }
                return ctx.makeImage()
            }.value
            defer {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 90_000_000)
                    hudThumbRendering = false
                    if hudThumbRequested { self?.refreshThumbnail() }
                }
            }
            guard let self, let panel = self.hud, panel === currentPanel, !self.isHUDCollapsedEffective, let thumb else { return }
            self.hudThumb.image = NSImage(cgImage: thumb, size: NSSize(width: boxInnerPtW, height: displayPtH))
            self.hudPlaceholder.isHidden = true
            if hiddenAbovePx > 0 {
                self.hudTailOverflowLabel?.stringValue = "  ↑ 上方已拼接 +\(hiddenAbovePx) px  "
                self.hudTailOverflowLabel?.isHidden = false
            } else {
                self.hudTailOverflowLabel?.isHidden = true
            }
            let boxHeight = max(68.0, CGFloat(displayPtH) + 8.0)
            self.hudThumbHeight?.constant = boxHeight
            let contentHeight = min(CGFloat(maxPanelH), CGFloat(chrome) + boxHeight)
            self.resizeHUDKeepingTopPinned(targetHeight: contentHeight)
        }
    }
}
