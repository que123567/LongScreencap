import Cocoa
import UniformTypeIdentifiers

// 结果合成、预览与保存；取消保存不会丢弃截图。
extension App {
    func stitchImage() -> CGImage? {
        guard let first = parts.first, totalHeight > 0,
              let ctx = CGContext(data:nil,width:first.width,height:totalHeight,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        ctx.setBlendMode(.copy)
        var y = totalHeight
        for part in parts { y -= part.height; ctx.draw(part,in:CGRect(x:0,y:y,width:part.width,height:part.height)) }
        return ctx.makeImage()
    }

    @objc func showPreview() {
        guard !parts.isEmpty, let image = stitchImage() else { return }
        if previewWindow == nil {
            let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:620,height:760), styleMask:[.titled,.closable,.resizable], backing:.buffered, defer:false)
            panel.title = "截图预览"
            panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: 380, height: 440)
            let content = panel.contentView!
            let scroll = NSScrollView(frame: content.bounds)
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = true
            scroll.translatesAutoresizingMaskIntoConstraints = false
            let imageView = NSImageView(frame:.zero)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            scroll.documentView = imageView
            content.addSubview(scroll)
            let footer = NSStackView(); footer.orientation = .horizontal; footer.spacing = 12
            footer.translatesAutoresizingMaskIntoConstraints = false
            let sizeLabel = NSTextField(labelWithString:"")
            sizeLabel.font = .systemFont(ofSize: 12)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let discardB = NSButton(title:"放弃截图", target:self, action:#selector(discard))
            let saveB = NSButton(title:"保存 PNG…", target:self, action:#selector(save))
            footer.addArrangedSubview(sizeLabel)
            footer.addArrangedSubview(spacer)
            footer.addArrangedSubview(discardB)
            footer.addArrangedSubview(saveB)
            content.addSubview(footer)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo:content.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo:content.trailingAnchor),
                scroll.topAnchor.constraint(equalTo:content.topAnchor),
                scroll.bottomAnchor.constraint(equalTo:footer.topAnchor, constant:-10),
                footer.leadingAnchor.constraint(equalTo:content.leadingAnchor, constant:16),
                footer.trailingAnchor.constraint(equalTo:content.trailingAnchor, constant:-16),
                footer.bottomAnchor.constraint(equalTo:content.bottomAnchor, constant:-14),
            ])
            panel.center()
            previewWindow = panel; previewImage = imageView; previewScroll = scroll; previewSizeLabel = sizeLabel
        }
        guard let scroll = previewScroll, let imageView = previewImage else { return }
        previewSizeLabel?.stringValue = "\(image.width) × \(image.height) px"
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        let scale = scroll.contentSize.width / CGFloat(image.width)
        imageView.frame = CGRect(x:0, y:0, width:scroll.contentSize.width, height:max(scroll.contentSize.height, CGFloat(image.height)*scale))
        scroll.contentView.scroll(to: NSPoint(x:0, y:max(0, imageView.frame.height - scroll.contentSize.height)))
        previewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    func clearResult() {
        parts = []; previous = nil; totalHeight = 0; stopReason = ""; pixelHistory = []
        previewWindow?.orderOut(nil)
        buildStatusMenu()
    }

    @objc func save() {
        guard let first = parts.first else { setStatus("没有可保存的截图。"); return }
        guard let image = stitchImage() else { setStatus("图片过大，无法分配内存。"); return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]; panel.message = stopReason; panel.nameFieldStringValue = "LongScreencap-\(Int(Date().timeIntervalSince1970)).png"
        NSApp.activate(ignoringOtherApps:true)
        guard panel.runModal() == .OK, let url = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString,1,nil) else { setStatus("无法创建文件，请换一个保存位置。"); return }
        CGImageDestinationAddImage(destination,image,nil)
        if CGImageDestinationFinalize(destination) { setStatus("已保存 \(first.width) × \(totalHeight) PNG"); clearResult(); NSWorkspace.shared.activateFileViewerSelecting([url]) } else { setStatus("保存失败，截图仍保留，可重试。") }
    }
}
