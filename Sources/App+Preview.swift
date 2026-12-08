import Cocoa
import UniformTypeIdentifiers

// 预览窗全局只有一个，缩放模式与按钮引用用文件级私有存储持有。
private enum PreviewZoom: Int { case fitWidth = 0, actual = 1, double = 2 }
private var previewZoom: PreviewZoom = .fitWidth
private weak var previewZoomControl: NSSegmentedControl?
private weak var previewSaveButton: NSButton?

// 大图 PNG 编码在后台线程执行，避免阻塞主线程。
private func encodePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination)
}

// 结果合成、预览与保存；取消保存不会丢弃截图。
extension App: NSWindowDelegate {
    func stitchImage() -> CGImage? {
        if let cached = cachedStitchedImage { return cached }
        let allParts = stitcher.allParts()
        guard let first = allParts.first, totalHeight > 0,
              let ctx = CGContext(data:nil,width:first.width,height:totalHeight,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        ctx.setBlendMode(.copy)
        var y = totalHeight
        for part in allParts { y -= part.height; ctx.draw(part,in:CGRect(x:0,y:y,width:part.width,height:part.height)) }
        let result = ctx.makeImage()
        cachedStitchedImage = result
        return result
    }

    @objc func showPreview() {
        guard hasCapture, let image = stitchImage() else { return }
        if previewWindow == nil {
            // 首次创建时把初始尺寸钳制在屏幕可见区域内（扣除菜单栏与 Dock），避免小屏上下溢出。
            let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            let width: CGFloat, height: CGFloat
            if let vf = visibleFrame {
                width = max(320, min(620, vf.width - 40)); height = max(360, min(760, vf.height - 40))
            } else {
                width = 620; height = 760
            }
            let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:width,height:height), styleMask:[.titled,.closable,.resizable], backing:.buffered, defer:false)
            panel.title = "截图预览"
            panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: min(380, width), height: min(440, height))
            panel.delegate = self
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
            let zoom = NSSegmentedControl(labels:["适应宽度","100%","200%"], trackingMode:.selectOne, target:self, action:#selector(zoomChanged(_:)))
            zoom.selectedSegment = 0
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let discardB = NSButton(title:"放弃截图", target:self, action:#selector(discard))
            let saveB = NSButton(title:"保存 PNG…", target:self, action:#selector(save))
            saveB.keyEquivalent = "s"
            saveB.keyEquivalentModifierMask = [.command]
            footer.addArrangedSubview(sizeLabel)
            footer.addArrangedSubview(zoom)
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
            if let vf = visibleFrame {
                // 在可见区域内居中，避开 Dock 与菜单栏。
                panel.setFrameOrigin(NSPoint(x: vf.midX - width / 2, y: vf.midY - height / 2))
            } else {
                panel.center()
            }
            previewWindow = panel; previewImage = imageView; previewScroll = scroll; previewSizeLabel = sizeLabel
            previewZoomControl = zoom; previewSaveButton = saveB
        }
        guard let scroll = previewScroll, let imageView = previewImage else { return }
        // 每次打开恢复默认缩放与可用按钮，并滚动到图片顶部。
        previewZoom = .fitWidth
        previewZoomControl?.selectedSegment = 0
        previewSaveButton?.isEnabled = true
        previewSizeLabel?.stringValue = "\(image.width) × \(image.height) px"
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        layoutPreview()
        scroll.contentView.scroll(to: NSPoint(x:0, y:max(0, imageView.frame.height - scroll.contentSize.height)))
        previewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    /// 按当前缩放模式重排 imageView；keepPosition 时尽量保持纵向滚动比例。
    func layoutPreview(keepPosition: Bool = false) {
        guard let scroll = previewScroll, let imageView = previewImage,
              let size = imageView.image?.size, size.width > 0, size.height > 0 else { return }
        let clip = scroll.contentView
        var fraction: CGFloat = 0
        if keepPosition {
            let range = imageView.frame.height - clip.bounds.height
            fraction = range > 0 ? clip.bounds.origin.y / range : 0
        }
        let scale: CGFloat
        switch previewZoom {
        case .fitWidth: scale = scroll.contentSize.width / size.width
        case .actual: scale = 1
        case .double: scale = 2
        }
        var height = size.height * scale
        if previewZoom == .fitWidth { height = max(scroll.contentSize.height, height) }
        imageView.frame = CGRect(x:0, y:0, width:size.width * scale, height:height)
        if keepPosition {
            let range = imageView.frame.height - clip.bounds.height
            let y = range > 0 ? min(max(0, fraction * range), range) : 0
            clip.scroll(to: NSPoint(x:clip.bounds.origin.x, y:y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    @objc func zoomChanged(_ sender: NSSegmentedControl) {
        previewZoom = PreviewZoom(rawValue:sender.selectedSegment) ?? .fitWidth
        layoutPreview(keepPosition: true)
    }

    // 仅“适应宽度”模式随窗口尺寸重算；100%/200% 出滚动条是预期行为。
    func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSPanel === previewWindow, previewZoom == .fitWidth else { return }
        layoutPreview(keepPosition: true)
    }

    func clearResult() {
        stitcher.reset(); cachedStitchedImage = nil; previous = nil; totalHeight = 0; stopReason = ""
        previewWindow?.orderOut(nil)
        buildStatusMenu()
    }

    @objc func save() {
        guard hasCapture else { setStatus("没有可保存的截图。"); return }
        guard let image = stitchImage() else { setStatus("图片过大，无法分配内存。"); return }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
        panel.message = "\(image.width) × \(image.height) px · PNG"
        panel.nameFieldStringValue = "LongScreencap \(formatter.string(from:Date())).png"
        NSApp.activate(ignoringOtherApps:true)
        guard panel.runModal() == .OK, let url = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
        previewSaveButton?.isEnabled = false
        setStatus("正在保存 PNG…")
        let width = image.width, height = image.height
        Task.detached {
            let ok = encodePNG(image, to:url)
            await MainActor.run {
                if ok {
                    Log.write("saved \(width)x\(height) to \(url.lastPathComponent)")
                    self.setStatus("已保存 \(width) × \(height) PNG")
                    self.clearResult()
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    Log.write("save failed for \(url.path)")
                    self.setStatus("保存失败，截图仍保留，可重试。")
                    previewSaveButton?.isEnabled = true
                }
            }
        }
    }
}
