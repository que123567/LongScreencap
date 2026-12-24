import Cocoa

// 截图期间的浮动进度、缩略图与不入镜选区边框浮层。
// Floating progress HUD shown during capture. It must never steal key status
// from the target app, so it stays clickable without activating this app.
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
}

/// 采集期间贴在目标选区外缘的呼吸边框视图（鼠标完全穿透，且窗口独立采集永不入镜）。
final class CaptureBorderView: NSView {
    enum Style { case auto, manual, paused, warning(String) }

    var style: Style = .auto {
        didSet { needsDisplay = true }
    }
    var innerInset: CGFloat = 24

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

        // 顶部迷你状态徽章，放在选区正上方外缘
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let ns = badgeText as NSString
        let ts = ns.size(withAttributes: attrs)
        let bw = min(rect.width, ts.width + 12)
        let bh = ts.height + 4
        let bx = rect.minX
        let by = min(bounds.maxY - bh - 2, rect.maxY + 4)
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
    /// HUD 高度上限：所在屏幕高度的三分之二。
    var hudMaxHeight: CGFloat {
        let f = captureScreenFrame.size == .zero ? (NSScreen.main?.frame ?? .zero) : captureScreenFrame
        return (f.height * 2 / 3).rounded(.down)
    }

    /// 缩略图盒之外固定占用的垂直空间：上下边距、间距、顶部状态行、副标题和按钮行。
    func hudChromeHeight() -> CGFloat {
        guard hudStatus != nil, hudProgress != nil, hudButtons != nil else { return 168 }
        return 28 + max(22, hudProgress.fittingSize.height) + max(30, hudStatus.fittingSize.height) + hudButtons.fittingSize.height + 28
    }

    /// 优先把 HUD 放在选区外侧空白处（右 → 左 → 屏幕右上角兜底），尽量不挡住用户视线。
    private func hudOrigin(width: CGFloat, height: CGFloat) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame == captureScreenFrame } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? (captureScreenFrame.size == .zero ? NSRect(x: 0, y: 0, width: 1440, height: 900) : captureScreenFrame)
        let pad: CGFloat = 16
        let sel = captureSelectionScreenRect
        var x = vf.maxX - width - 20
        var y = vf.maxY - height - 20
        if !sel.isEmpty {
            let rightCandidate = sel.maxX + pad
            let leftCandidate = sel.minX - pad - width
            if rightCandidate + width <= vf.maxX - 8 {
                x = rightCandidate
                y = min(max(vf.minY + 12, sel.maxY - height), vf.maxY - height - 12)
            } else if leftCandidate >= vf.minX + 8 {
                x = leftCandidate
                y = min(max(vf.minY + 12, sel.maxY - height), vf.maxY - height - 12)
            }
        }
        return NSPoint(x: x, y: y)
    }

    func showCaptureBorder() {
        hideCaptureBorder()
        let sel = captureSelectionScreenRect
        guard !sel.isEmpty else { return }
        let pad: CGFloat = 24
        let frame = sel.insetBy(dx: -pad, dy: -pad)
        let panel = HUDWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false

        let view = CaptureBorderView(frame: NSRect(origin: .zero, size: frame.size))
        view.innerInset = pad
        view.style = sessionAutomatic ? .auto : .manual
        panel.contentView = view
        panel.orderFrontRegardless()
        captureBorderWindow = panel
        captureBorderView = view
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
        hudManualButton?.isHidden = !sessionAutomatic
    }

    /// 进入 .stopping 收尾等待时禁用 HUD 按钮并展示收尾状态，与菜单禁用语义保持一致。
    func setHUDStoppingAppearance() {
        if let buttons = hudButtons {
            for case let button as NSButton in buttons.arrangedSubviews {
                button.isEnabled = false
            }
        }
        hudModeBadge?.stringValue = "收尾中"
        hudModeBadge?.textColor = .secondaryLabelColor
        hudModeBadge?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        if !discardPending {
            hudStatus?.stringValue = "正在完成写盘与拼图，请稍候…"
        }
    }

    func showHUD() {
        guard hud == nil else { return }
        let width: CGFloat = 310
        let height = min(350.0, hudMaxHeight)
        let panel = HUDWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let effect = AdaptiveEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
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
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),
        ])

        // 顶部状态行：彩色录制圆点 + 等宽像素高度 + 模式徽章。
        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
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
        hudProgress.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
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
        badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        hudModeBadge = badge
        topRow.addArrangedSubview(badge)

        stack.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        hudStatus = NSTextField(wrappingLabelWithString: "准备开始…")
        hudStatus.font = .systemFont(ofSize: 11.5)
        hudStatus.textColor = .secondaryLabelColor
        hudStatus.maximumNumberOfLines = 2
        hudStatus.lineBreakMode = .byTruncatingTail
        hudStatus.preferredMaxLayoutWidth = width - 28
        stack.addArrangedSubview(hudStatus)

        // 缩略图盒：自适应明暗语义底色 + 细边框，避免浅色模式下发灰发脏。
        let thumbBox = NSView(); thumbBox.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        thumbBox.layer?.borderWidth = 0.5
        thumbBox.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbBox.layer?.cornerRadius = 8
        thumbBox.widthAnchor.constraint(equalToConstant: width - 28).isActive = true
        thumbBox.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        let thumbHeight = thumbBox.heightAnchor.constraint(equalToConstant: 100)
        thumbHeight.priority = .defaultLow
        thumbHeight.isActive = true
        hudThumbHeight = thumbHeight

        hudPlaceholder = NSTextField(labelWithString: "实时拼接预览")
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
        hudThumb.translatesAutoresizingMaskIntoConstraints = false
        hudThumb.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        thumbBox.addSubview(hudThumb)
        NSLayoutConstraint.activate([
            hudThumb.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 4),
            hudThumb.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: -4),
            hudThumb.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 4),
            hudThumb.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: -4),
        ])
        stack.addArrangedSubview(thumbBox)
        stack.setVisibilityPriority(.detachOnlyIfNecessary, for: thumbBox)

        // 底部操作按钮：主操作高亮，自动滚动时支持一键转手动接管。
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 6
        buttons.distribution = .fill
        buttons.setContentHuggingPriority(.defaultHigh, for: .vertical)
        buttons.setContentCompressionResistancePriority(.required, for: .vertical)

        let stopBtn = NSButton(title: "完成并预览 (Esc)", target: self, action: #selector(finish))
        stopBtn.bezelStyle = .rounded
        stopBtn.bezelColor = .controlAccentColor
        stopBtn.toolTip = "停止截取并弹出预览（快捷键：Esc 或 ⌘⇧X）"
        stopBtn.setAccessibilityLabel("完成截取并打开预览")
        stopBtn.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let manualBtn = NSButton(title: "转手动", target: self, action: #selector(switchToManualDuringCapture))
        manualBtn.bezelStyle = .rounded
        manualBtn.toolTip = "中途切换为手动滚动，不改变下次默认设置"
        manualBtn.setAccessibilityLabel("切换为手动滚动")
        hudManualButton = manualBtn

        let discardBtn = NSButton(title: "放弃", target: self, action: #selector(discard))
        discardBtn.bezelStyle = .rounded
        discardBtn.setAccessibilityLabel("放弃当前截图")

        buttons.addArrangedSubview(stopBtn)
        buttons.addArrangedSubview(manualBtn)
        buttons.addArrangedSubview(discardBtn)
        stack.addArrangedSubview(buttons)
        stack.setVisibilityPriority(.mustHold, for: buttons)
        hudButtons = buttons
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        updateHUDModeAppearance(paused: false)
        thumbHeight.constant = max(60, height - hudChromeHeight())
        panel.setFrameOrigin(hudOrigin(width: width, height: height))
        panel.orderFrontRegardless()
        hud = panel
        showCaptureBorder()
    }

    func hideHUD() {
        hideCaptureBorder()
        hud?.orderOut(nil); hud = nil
        hudStatus = nil; hudProgress = nil; hudThumb = nil; hudPlaceholder = nil
        hudButtons = nil; hudThumbHeight = nil
        hudDot = nil; hudModeBadge = nil; hudManualButton = nil
        hudThumbCache.reset()
    }

    /// 相邻片段共用整数像素边界，避免缩放取整产生横线或缝隙。
    /// 已提交片段仅首次缩放为 250px 宽轻量条带并缓存，后续只缩新增片段与尾帧，消除超长截图时的 O(N²) 重绘。
    func refreshThumbnail() {
        guard let currentPanel = hud else { return }
        // 合并密集更新，但始终补画最后一次，避免手停在回滚点时仍显示旧的长图。
        if hudThumbRendering {
            hudThumbRequested = true
            return
        }
        hudThumbRequested = false
        let committed = stitcher.committedParts
        let tailStrip = stitcher.tailStrip
        let capturedHeight = totalHeight
        guard let first = committed.first ?? tailStrip, capturedHeight > 0 else { return }
        let maxHeight = hudMaxHeight, chrome = hudChromeHeight()
        let maxThumb = max(60.0, maxHeight - chrome - 8)
        let scale = min(1.0, 250.0 / Double(first.width), Double(maxThumb) / Double(capturedHeight))
        let w = max(1, Int(Double(first.width) * scale)), h = max(1, Int(Double(capturedHeight) * scale))
        let stripW = min(250, first.width)
        hudThumbRendering = true
        Task { @MainActor [weak self] in
            let thumb = await Task.detached(priority: .utility) { () -> CGImage? in
                let strips = hudThumbCache.syncAndSnapshot(committed: committed, sourceWidth: first.width, thumbWidth: stripW)
                let cs = CGColorSpaceCreateDeviceRGB()
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                ctx.interpolationQuality = .none
                ctx.setShouldAntialias(false)
                ctx.setBlendMode(.copy)
                var consumed = 0
                for item in strips {
                    let top = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    consumed += item.origHeight
                    let bottom = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    if bottom > top {
                        ctx.draw(item.image, in: CGRect(x: 0, y: Double(h) - bottom, width: Double(w), height: bottom - top))
                    }
                }
                if let tail = tailStrip {
                    let top = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    consumed += tail.height
                    let bottom = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    if bottom > top {
                        ctx.draw(tail, in: CGRect(x: 0, y: Double(h) - bottom, width: Double(w), height: bottom - top))
                    }
                }
                return ctx.makeImage()
            }.value
            defer {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    hudThumbRendering = false
                    if hudThumbRequested { self?.refreshThumbnail() }
                }
            }
            guard let self, let panel = self.hud, panel === currentPanel, let thumb else { return }
            self.hudThumb.image = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
            self.hudPlaceholder.isHidden = true
            let boxHeight = CGFloat(thumb.height) + 8
            self.hudThumbHeight?.constant = boxHeight
            let contentHeight = min(maxHeight, chrome + boxHeight)
            var frame = panel.frame
            if abs(frame.height - contentHeight) > 0.5 {
                frame.origin.y += frame.height - contentHeight
                frame.size.height = contentHeight
                panel.setFrame(frame, display: true)
            }
        }
    }
}
