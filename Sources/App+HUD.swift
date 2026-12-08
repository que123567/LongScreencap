import Cocoa

// 截图期间的浮动进度与缩略图。
// Floating progress HUD shown during capture. It must never steal key status
// from the target app, so it stays clickable without activating this app.
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
}

// 防止长图缩略图后台渲染堆积。
private var hudThumbRendering = false

extension App {
    /// HUD 高度上限：所在屏幕高度的三分之二。
    var hudMaxHeight: CGFloat {
        let f = captureScreenFrame.size == .zero ? (NSScreen.main?.frame ?? .zero) : captureScreenFrame
        return (f.height * 2 / 3).rounded(.down)
    }

    /// 缩略图盒之外固定占用的垂直空间：上下边距 28、三处间距 30、两行文字和按钮。
    func hudChromeHeight() -> CGFloat {
        guard hudStatus != nil, hudProgress != nil, hudButtons != nil else { return 160 }
        return 28 + hudStatus.fittingSize.height + hudProgress.fittingSize.height + hudButtons.fittingSize.height + 30
    }

    func showHUD() {
        guard hud == nil else { return }
        let width = 300.0
        let height = min(340.0, hudMaxHeight)
        let panel = HUDWindow(contentRect: NSRect(x:0,y:0,width:width,height:height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        let effect = NSVisualEffectView(frame: NSRect(x:0,y:0,width:width,height:height))
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        panel.contentView = effect
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),
        ])
        hudStatus = NSTextField(wrappingLabelWithString:"准备开始…")
        hudStatus.font = .systemFont(ofSize: 12)
        hudStatus.maximumNumberOfLines = 3
        hudStatus.lineBreakMode = .byWordWrapping
        hudStatus.preferredMaxLayoutWidth = width - 28
        stack.addArrangedSubview(hudStatus)
        hudProgress = NSTextField(labelWithString:"已截取 0 px")
        hudProgress.font = .systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(hudProgress)
        // 缩略图盒高度由 refreshThumbnail 按窗口余量显式设置；约束取低优先级，
        // 空间不足时它先被压缩，按钮永远不会被顶出窗口。
        let thumbBox = NSView(); thumbBox.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        thumbBox.layer?.cornerRadius = 8
        thumbBox.widthAnchor.constraint(equalToConstant: width - 28).isActive = true
        thumbBox.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        let thumbHeight = thumbBox.heightAnchor.constraint(equalToConstant: 100)
        thumbHeight.priority = .defaultLow
        thumbHeight.isActive = true
        hudThumbHeight = thumbHeight
        hudPlaceholder = NSTextField(labelWithString:"预览将在此显示")
        hudPlaceholder.font = .systemFont(ofSize: 11)
        hudPlaceholder.textColor = .secondaryLabelColor
        hudPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(hudPlaceholder)
        NSLayoutConstraint.activate([
            hudPlaceholder.centerXAnchor.constraint(equalTo: thumbBox.centerXAnchor),
            hudPlaceholder.centerYAnchor.constraint(equalTo: thumbBox.centerYAnchor),
        ])
        hudThumb = NSImageView()
        hudThumb.imageScaling = .scaleProportionallyUpOrDown
        hudThumb.translatesAutoresizingMaskIntoConstraints = false
        // 图片 intrinsic 尺寸不得向上撑开布局；只按盒内空间缩放绘制。
        hudThumb.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        thumbBox.addSubview(hudThumb)
        NSLayoutConstraint.activate([
            hudThumb.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 4),
            hudThumb.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: -4),
            hudThumb.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 4),
            hudThumb.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: -4),
        ])
        stack.addArrangedSubview(thumbBox)
        // 空间不足时先藏缩略图；按钮在任何情况下都保持布局内可见。
        stack.setVisibilityPriority(.detachOnlyIfNecessary, for: thumbBox)
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttons.distribution = .fillEqually
        buttons.setContentHuggingPriority(.defaultHigh, for: .vertical)
        buttons.setContentCompressionResistancePriority(.required, for: .vertical)
        buttons.addArrangedSubview(NSButton(title:"停止并预览", target:self, action:#selector(finish)))
        buttons.addArrangedSubview(NSButton(title:"放弃", target:self, action:#selector(discard)))
        stack.addArrangedSubview(buttons)
        stack.setVisibilityPriority(.mustHold, for: buttons)
        hudButtons = buttons
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        // 缩略图出现前先让盒子占满首屏余量，refreshThumbnail 会按内容再调整。
        thumbHeight.constant = max(60, height - hudChromeHeight())
        let f = captureScreenFrame.size == .zero ? (NSScreen.main?.frame ?? NSRect.zero) : captureScreenFrame
        panel.setFrameOrigin(NSPoint(x: f.maxX - width - 20, y: f.maxY - height - 20))
        panel.orderFrontRegardless()
        hud = panel
    }

    func hideHUD() {
        hud?.orderOut(nil); hud = nil
        hudStatus = nil; hudProgress = nil; hudThumb = nil; hudPlaceholder = nil
        hudButtons = nil; hudThumbHeight = nil
    }

    /// 相邻片段共用整数像素边界，避免缩放取整产生横线或缝隙。
    // Cheap downscaled composite of everything captured so far (rendered off-main-thread).
    func refreshThumbnail() {
        guard !hudThumbRendering, hud != nil else { return }
        let allParts = stitcher.allParts()
        let capturedHeight = totalHeight
        guard let first = allParts.first, capturedHeight > 0 else { return }
        let maxHeight = hudMaxHeight, chrome = hudChromeHeight()
        // 缩略图点数高度不超过窗口余量，窗口总高因此永远 ≤ 屏幕高度的三分之二。
        let maxThumb = max(60.0, maxHeight - chrome - 8)
        let scale = min(1.0, 240.0 / Double(first.width), Double(maxThumb) / Double(capturedHeight))
        let w = max(1, Int(Double(first.width) * scale)), h = max(1, Int(Double(capturedHeight) * scale))
        hudThumbRendering = true
        Task { @MainActor [weak self] in
            let thumb = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                ctx.interpolationQuality = .none
                ctx.setShouldAntialias(false)
                ctx.setBlendMode(.copy)
                var consumed = 0
                for part in allParts {
                    let top = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    consumed += part.height
                    let bottom = (Double(h) * Double(consumed) / Double(capturedHeight)).rounded()
                    ctx.draw(part, in: CGRect(x: 0, y: Double(h) - bottom, width: Double(w), height: bottom - top))
                }
                return ctx.makeImage()
            }.value
            hudThumbRendering = false
            guard let self, let panel = self.hud, let thumb else { return }
            self.hudThumb.image = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
            self.hudPlaceholder.isHidden = true
            // 窗口顶边固定、向下增高以容纳缩略图，到达上限后缩略图等比缩小。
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
