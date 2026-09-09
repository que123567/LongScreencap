import Cocoa

// 截图期间的浮动进度与缩略图。
// Floating progress HUD shown during capture. It must never steal key status
// from the target app, so it stays clickable without activating this app.
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
}

extension App {
    func showHUD() {
        guard hud == nil else { return }
        let width = 300.0, height = 340.0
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
        let thumbBox = NSView(); thumbBox.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        thumbBox.layer?.cornerRadius = 8
        thumbBox.heightAnchor.constraint(equalToConstant: 140).isActive = true
        thumbBox.widthAnchor.constraint(equalToConstant: width - 28).isActive = true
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
        thumbBox.addSubview(hudThumb)
        NSLayoutConstraint.activate([
            hudThumb.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 4),
            hudThumb.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: -4),
            hudThumb.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 4),
            hudThumb.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: -4),
        ])
        stack.addArrangedSubview(thumbBox)
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttons.addArrangedSubview(NSButton(title:"停止并预览", target:self, action:#selector(finish)))
        buttons.addArrangedSubview(NSButton(title:"撤销上一帧", target:self, action:#selector(undoLastFrame)))
        buttons.addArrangedSubview(NSButton(title:"放弃", target:self, action:#selector(discard)))
        stack.addArrangedSubview(buttons)
        let f = captureScreenFrame.isNull ? (NSScreen.main?.frame ?? NSRect.zero) : captureScreenFrame
        panel.setFrameOrigin(NSPoint(x: f.maxX - width - 20, y: f.maxY - height - 20))
        panel.orderFrontRegardless()
        hud = panel
    }

    func hideHUD() {
        hud?.orderOut(nil); hud = nil
        hudStatus = nil; hudProgress = nil; hudThumb = nil; hudPlaceholder = nil
    }

    /// 相邻片段共用整数像素边界，避免缩放取整产生横线或缝隙。
    // Cheap downscaled composite of everything captured so far.
    func refreshThumbnail() {
        guard hud != nil, let first = parts.first, totalHeight > 0 else { return }
        let scale = min(1.0, 240.0 / Double(first.width), 1200.0 / Double(totalHeight))
        let w = max(1, Int(Double(first.width) * scale)), h = max(1, Int(Double(totalHeight) * scale))
        guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        ctx.setBlendMode(.copy)
        var consumed = 0
        for part in parts {
            let top = (Double(h) * Double(consumed) / Double(totalHeight)).rounded()
            consumed += part.height
            let bottom = (Double(h) * Double(consumed) / Double(totalHeight)).rounded()
            ctx.draw(part, in: CGRect(x:0,y:Double(h)-bottom,width:Double(w),height:bottom-top))
        }
        if let thumb = ctx.makeImage() {
            hudThumb.image = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
            hudPlaceholder.isHidden = true
        }
    }
}
