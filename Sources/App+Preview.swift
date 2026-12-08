import Cocoa
import UniformTypeIdentifiers

// 预览窗全局只有一个，缩放模式与按钮引用用文件级私有存储持有。
private enum PreviewZoom: Int { case fitWidth = 0, actual = 1, double = 2 }
private var previewZoom: PreviewZoom = .fitWidth
private weak var previewZoomControl: NSSegmentedControl?
private weak var previewSaveButton: NSButton?
private weak var previewCopyButton: NSButton?

/// 支持预览窗内常用快捷键（⌘C 复制、⌘S 保存、⌘+/⌘-/⌘0 缩放、Esc 关闭）。
private final class PreviewPanel: NSPanel {
    var onCopy: (() -> Void)?
    var onZoomStep: ((Int) -> Void)?
    var onZoomReset: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "c": onCopy?(); return true
            case "=", "+": onZoomStep?(1); return true
            case "-": onZoomStep?(-1); return true
            case "0": onZoomReset?(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

// 大图 PNG 编码在后台线程执行，避免阻塞主线程。
private func encodePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination)
}

private func encodePNGData(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
}

// 结果合成、预览、复制与保存；取消保存不会丢弃截图。
extension App: NSWindowDelegate {
    func stitchImage() -> CGImage? {
        if let cached = cachedStitchedImage { return cached }
        let allParts = stitcher.allParts()
        guard let first = allParts.first, totalHeight > 0,
              let ctx = CGContext(data: nil, width: first.width, height: totalHeight, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        ctx.setBlendMode(.copy)
        var y = totalHeight
        for part in allParts { y -= part.height; ctx.draw(part, in: CGRect(x: 0, y: y, width: part.width, height: part.height)) }
        let result = ctx.makeImage()
        cachedStitchedImage = result
        return result
    }

    private func previewCanvasColor() -> NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(srgbRed: 0.11, green: 0.115, blue: 0.125, alpha: 1)
            }
            return NSColor(srgbRed: 0.91, green: 0.92, blue: 0.94, alpha: 1)
        }
    }

    @objc func showPreview() {
        guard hasCapture, let image = stitchImage() else { return }
        if previewWindow == nil {
            let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            let width: CGFloat, height: CGFloat
            if let vf = visibleFrame {
                width = max(560, min(780, vf.width - 40)); height = max(440, min(820, vf.height - 40))
            } else {
                width = 740; height = 780
            }
            let panel = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            panel.title = "截图预览"
            panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: min(560, width), height: min(440, height))
            panel.delegate = self
            panel.onCopy = { [weak self] in self?.copyToClipboard() }
            panel.onZoomStep = { [weak self] delta in self?.stepPreviewZoom(delta) }
            panel.onZoomReset = { [weak self] in self?.setPreviewZoom(.fitWidth) }

            let content = panel.contentView!

            // 中性灰对比画布底色，确保纯白代码/网页长图的边界一目了然。
            let scroll = NSScrollView(frame: content.bounds)
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = true
            scroll.backgroundColor = previewCanvasColor()
            scroll.translatesAutoresizingMaskIntoConstraints = false

            let imageView = NSImageView(frame: .zero)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.wantsLayer = true
            imageView.layer?.borderWidth = 1
            imageView.layer?.borderColor = NSColor.separatorColor.cgColor
            scroll.documentView = imageView
            content.addSubview(scroll)

            let divider = NSBox()
            divider.boxType = .separator
            divider.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(divider)

            let footer = NSStackView(); footer.orientation = .horizontal; footer.alignment = .centerY; footer.spacing = 10
            footer.translatesAutoresizingMaskIntoConstraints = false

            // 左侧：等宽像素尺寸 + 停止原因（直接展示，不再藏在菜单栏里）。
            let metaStack = NSStackView(); metaStack.orientation = .vertical; metaStack.alignment = .leading; metaStack.spacing = 2
            let sizeLabel = NSTextField(labelWithString: "")
            sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            sizeLabel.textColor = .labelColor
            let reasonLabel = NSTextField(labelWithString: "")
            reasonLabel.font = .systemFont(ofSize: 11)
            reasonLabel.textColor = .secondaryLabelColor
            reasonLabel.lineBreakMode = .byTruncatingTail
            reasonLabel.maximumNumberOfLines = 1
            metaStack.addArrangedSubview(sizeLabel)
            metaStack.addArrangedSubview(reasonLabel)

            let zoom = NSSegmentedControl(labels: ["适应宽度", "100%", "200%"], trackingMode: .selectOne, target: self, action: #selector(zoomChanged(_:)))
            zoom.selectedSegment = 0
            zoom.controlSize = .small

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let recaptureB = NSButton(title: "重截", target: self, action: #selector(startNewCapture))
            recaptureB.bezelStyle = .rounded
            recaptureB.toolTip = "放弃当前预览并重新框选"

            let discardB = NSButton(title: "放弃", target: self, action: #selector(discardWithConfirmation))
            discardB.bezelStyle = .rounded

            let copyB = NSButton(title: "复制", target: self, action: #selector(copyToClipboard))
            copyB.bezelStyle = .rounded
            copyB.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
            copyB.imagePosition = .imageLeading
            copyB.keyEquivalent = "c"
            copyB.keyEquivalentModifierMask = [.command]

            let saveB = NSButton(title: "保存 PNG…", target: self, action: #selector(save))
            saveB.bezelStyle = .rounded
            saveB.bezelColor = .controlAccentColor
            saveB.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
            saveB.imagePosition = .imageLeading
            saveB.keyEquivalent = "s"
            saveB.keyEquivalentModifierMask = [.command]

            footer.addArrangedSubview(metaStack)
            footer.addArrangedSubview(zoom)
            footer.addArrangedSubview(spacer)
            footer.addArrangedSubview(recaptureB)
            footer.addArrangedSubview(discardB)
            footer.addArrangedSubview(copyB)
            footer.addArrangedSubview(saveB)
            content.addSubview(footer)

            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: content.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
                divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                divider.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
                footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
                footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
                footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
                metaStack.widthAnchor.constraint(lessThanOrEqualToConstant: 210),
            ])
            if let vf = visibleFrame {
                panel.setFrameOrigin(NSPoint(x: vf.midX - width / 2, y: vf.midY - height / 2))
            } else {
                panel.center()
            }
            previewWindow = panel; previewImage = imageView; previewScroll = scroll
            previewSizeLabel = sizeLabel; previewReasonLabel = reasonLabel
            previewZoomControl = zoom; previewSaveButton = saveB; previewCopyButton = copyB
        }
        guard let scroll = previewScroll, let imageView = previewImage else { return }
        previewZoom = .fitWidth
        previewZoomControl?.selectedSegment = 0
        previewSaveButton?.isEnabled = true
        previewCopyButton?.isEnabled = true
        previewCopyButton?.title = "复制"
        previewSizeLabel?.stringValue = "\(image.width) × \(image.height) px"
        let reasonText = stopReason.isEmpty ? "截取完成" : stopReason
        previewReasonLabel?.stringValue = reasonText
        previewReasonLabel?.toolTip = reasonText
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        layoutPreview()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, imageView.frame.height - scroll.contentSize.height)))
        previewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setPreviewZoom(_ mode: PreviewZoom) {
        previewZoom = mode
        previewZoomControl?.selectedSegment = mode.rawValue
        layoutPreview(keepPosition: true)
    }

    private func stepPreviewZoom(_ delta: Int) {
        let next = min(2, max(0, previewZoom.rawValue + delta))
        if let mode = PreviewZoom(rawValue: next) { setPreviewZoom(mode) }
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
        case .fitWidth: scale = max(0.05, (scroll.contentSize.width - 24) / size.width)
        case .actual: scale = 1
        case .double: scale = 2
        }
        let imgW = size.width * scale
        let imgH = size.height * scale
        let xOrigin = max(12, (scroll.contentSize.width - imgW) / 2)
        let yOrigin: CGFloat = imgH < scroll.contentSize.height ? (scroll.contentSize.height - imgH) / 2 : 0
        imageView.frame = CGRect(x: xOrigin, y: yOrigin, width: imgW, height: imgH)
        if keepPosition {
            let range = imageView.frame.height - clip.bounds.height
            let y = range > 0 ? min(max(0, fraction * range), range) : 0
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    @objc func zoomChanged(_ sender: NSSegmentedControl) {
        previewZoom = PreviewZoom(rawValue: sender.selectedSegment) ?? .fitWidth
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

    /// 较长截图点击放弃前给轻量确认，避免误触丢失半分钟滚动成果。
    @objc func discardWithConfirmation() {
        guard hasCapture else { return }
        if totalHeight > 3000 {
            let alert = NSAlert()
            alert.messageText = "确定放弃当前截图？"
            alert.informativeText = "已截取 \(totalHeight) px 高度，放弃后无法恢复。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "放弃截图")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        discard()
    }

    /// 后台编码 PNG 写入系统剪贴板，不阻塞主线程，复制后保留预览供继续保存。
    @objc func copyToClipboard() {
        guard hasCapture else { setStatus("没有可复制的截图。"); return }
        guard let image = stitchImage() else {
            showToast("图片过大，无法分配内存", symbol: "exclamationmark.triangle")
            return
        }
        previewCopyButton?.isEnabled = false
        previewCopyButton?.title = "复制中…"
        let width = image.width, height = image.height
        Task.detached(priority: .userInitiated) {
            let pngData = encodePNGData(image)
            await MainActor.run {
                if let pngData {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    Log.write("copied \(width)x\(height) to clipboard (\(pngData.count) bytes)")
                    self.setStatus("已复制 \(width) × \(height) 到剪贴板")
                    self.showToast("已复制到剪贴板（\(width) × \(height)）", symbol: "checkmark.circle.fill")
                    previewCopyButton?.isEnabled = true
                    previewCopyButton?.title = "已复制 ✓"
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if previewCopyButton?.title == "已复制 ✓" {
                            previewCopyButton?.title = "复制"
                        }
                    }
                } else {
                    self.setStatus("复制失败，请尝试保存为 PNG。")
                    self.showToast("复制失败，请尝试保存为 PNG", symbol: "exclamationmark.triangle")
                    previewCopyButton?.isEnabled = true
                    previewCopyButton?.title = "复制"
                }
            }
        }
    }

    @objc func save() {
        guard hasCapture else { setStatus("没有可保存的截图。"); return }
        guard let image = stitchImage() else { setStatus("图片过大，无法分配内存。"); return }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
        panel.message = "\(image.width) × \(image.height) px · PNG"
        panel.nameFieldStringValue = "LongScreencap \(formatter.string(from: Date())).png"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
        previewSaveButton?.isEnabled = false
        setStatus("正在保存 PNG…")
        let width = image.width, height = image.height
        Task.detached {
            let ok = encodePNG(image, to: url)
            await MainActor.run {
                if ok {
                    Log.write("saved \(width)x\(height) to \(url.lastPathComponent)")
                    self.setStatus("已保存 \(width) × \(height) PNG")
                    self.showToast("已保存 \(url.lastPathComponent)", symbol: "checkmark.circle.fill")
                    self.clearResult()
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    Log.write("save failed for \(url.path)")
                    self.setStatus("保存失败，截图仍保留，可重试。")
                    self.showToast("保存失败，截图已保留可重试", symbol: "exclamationmark.triangle")
                    previewSaveButton?.isEnabled = true
                }
            }
        }
    }
}
