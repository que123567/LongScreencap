import Cocoa
import UniformTypeIdentifiers

// 预览窗全局只有一个，缩放模式与按钮引用用文件级私有存储持有。
private enum PreviewZoom: Int { case fitWidth = 0, actual = 1, double = 2 }
private var previewZoom: PreviewZoom = .fitWidth
private weak var previewZoomControl: NSSegmentedControl?
private weak var previewSaveButton: NSButton?
private weak var previewCopyButton: NSButton?
private weak var previewSegmentBar: NSView?
private weak var previewSegmentDivider: NSBox?
private var previewSegmentBarHeight: NSLayoutConstraint?
private weak var previewSegmentSummary: NSTextField?
private weak var previewSegmentLabel: NSTextField?
private weak var previewPrevButton: NSButton?
private weak var previewNextButton: NSButton?
private var previewLoadToken: UInt64 = 0

/// 支持预览窗内常用快捷键（⌘C 复制、⌘S 保存、⌘+/⌘-/⌘0 缩放、←/→ 切段、Esc 关闭）。
private final class PreviewPanel: NSPanel {
    var onCopy: (() -> Void)?
    var onZoomStep: ((Int) -> Void)?
    var onZoomReset: (() -> Void)?
    var onSegmentStep: ((Int) -> Void)?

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

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty {
            if event.keyCode == 123 { onSegmentStep?(-1); return } // Left arrow
            if event.keyCode == 124 { onSegmentStep?(1); return }  // Right arrow
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

// 大图编码在后台线程执行，避免阻塞主线程（供分段封存与导出共用）。
func encodePNG(_ image: CGImage, to url: URL) -> Bool {
    encodeImage(image, format: .png, to: url)
}

func encodeImage(_ image: CGImage, format: ExportFormat, to url: URL) -> Bool {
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

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 38))
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "保存格式：")
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor

        let seg = NSSegmentedControl(labels: ["JPEG（高清小体积）", "PNG（无损）"], trackingMode: .selectOne, target: nil, action: nil)
        seg.selectedSegment = initial == .jpeg ? 0 : 1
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
        let next: ExportFormat = sender.selectedSegment == 1 ? .png : .jpeg
        guard next != format, let panel else { return }
        format = next
        onFormatChanged(next, panel)
    }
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
        guard !allParts.isEmpty, totalHeight > 0, let result = stitchParts(allParts) else { return nil }
        cachedStitchedImage = result
        return result
    }

    func updatePreviewSaveButtonTitle() {
        let fmt = exportFormat.shortLabel
        let count = segmentCount
        previewSaveButton?.title = count > 1 ? "保存 \(count) 段 \(fmt)…" : "保存 \(fmt)…"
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

    @objc func showPreview() {
        guard hasCapture, segmentCount > 0 else { return }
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
            panel.onSegmentStep = { [weak self] delta in self?.stepPreviewSegment(delta) }

            let content = panel.contentView!

            // 顶部多段切换条（单段截图时高度折叠为 0 并隐藏，完全不干扰常规界面）。
            let segBar = NSView()
            segBar.translatesAutoresizingMaskIntoConstraints = false
            let segBarH = segBar.heightAnchor.constraint(equalToConstant: 0)
            segBar.isHidden = true

            let segStack = NSStackView()
            segStack.orientation = .horizontal
            segStack.alignment = .centerY
            segStack.spacing = 8
            segStack.translatesAutoresizingMaskIntoConstraints = false

            let segSummary = NSTextField(labelWithString: "")
            segSummary.font = .systemFont(ofSize: 12, weight: .medium)
            segSummary.textColor = .secondaryLabelColor
            segSummary.lineBreakMode = .byTruncatingTail

            let segSpacer = NSView()
            segSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let prevBtn = NSButton(title: "上一段", target: self, action: #selector(prevPreviewSegment))
            prevBtn.bezelStyle = .rounded
            prevBtn.controlSize = .small
            prevBtn.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
            prevBtn.imagePosition = .imageLeading

            let segLabel = NSTextField(labelWithString: "")
            segLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            segLabel.textColor = .labelColor
            segLabel.alignment = .center

            let nextBtn = NSButton(title: "下一段", target: self, action: #selector(nextPreviewSegment))
            nextBtn.bezelStyle = .rounded
            nextBtn.controlSize = .small
            nextBtn.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
            nextBtn.imagePosition = .imageTrailing

            segStack.addArrangedSubview(segSummary)
            segStack.addArrangedSubview(segSpacer)
            segStack.addArrangedSubview(prevBtn)
            segStack.addArrangedSubview(segLabel)
            segStack.addArrangedSubview(nextBtn)
            segBar.addSubview(segStack)
            NSLayoutConstraint.activate([
                segStack.leadingAnchor.constraint(equalTo: segBar.leadingAnchor, constant: 14),
                segStack.trailingAnchor.constraint(equalTo: segBar.trailingAnchor, constant: -14),
                segStack.centerYAnchor.constraint(equalTo: segBar.centerYAnchor),
            ])
            content.addSubview(segBar)

            let topDivider = NSBox()
            topDivider.boxType = .separator
            topDivider.translatesAutoresizingMaskIntoConstraints = false
            topDivider.isHidden = true
            content.addSubview(topDivider)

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
                segBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                segBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                segBar.topAnchor.constraint(equalTo: content.topAnchor),
                segBarH,
                topDivider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                topDivider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                topDivider.topAnchor.constraint(equalTo: segBar.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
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
            previewSegmentBar = segBar; previewSegmentDivider = topDivider; previewSegmentBarHeight = segBarH
            previewSegmentSummary = segSummary; previewSegmentLabel = segLabel
            previewPrevButton = prevBtn; previewNextButton = nextBtn
        }
        previewZoom = .fitWidth
        previewZoomControl?.selectedSegment = 0
        previewSaveButton?.isEnabled = true
        previewCopyButton?.isEnabled = true
        let clamped = min(max(0, currentSegmentIndex), max(0, segmentCount - 1))
        displayPreviewSegment(at: clamped)
        previewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyPreviewImage(_ image: CGImage, at index: Int) {
        guard let scroll = previewScroll, let imageView = previewImage else { return }
        let count = segmentCount
        let isMulti = count > 1
        if isMulti {
            previewSizeLabel?.stringValue = "第 \(index + 1)/\(count) 段 · \(image.width) × \(image.height)"
        } else {
            previewSizeLabel?.stringValue = "\(image.width) × \(image.height) px"
        }
        let reasonText = stopReason.isEmpty ? "截取完成" : stopReason
        previewReasonLabel?.stringValue = reasonText
        previewReasonLabel?.toolTip = reasonText
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        layoutPreview()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, imageView.frame.height - scroll.contentSize.height)))
    }

    private func displayPreviewSegment(at index: Int) {
        guard previewScroll != nil, previewImage != nil else { return }
        currentSegmentIndex = index
        let count = segmentCount
        let isMulti = count > 1
        previewSegmentBar?.isHidden = !isMulti
        previewSegmentDivider?.isHidden = !isMulti
        previewSegmentBarHeight?.constant = isMulti ? 38 : 0
        if isMulti {
            previewSegmentSummary?.stringValue = "超长自动分段 · 共 \(count) 段 · 总高 \(overallTotalHeight) px"
            previewSegmentLabel?.stringValue = "第 \(index + 1) / \(count) 段"
            previewPrevButton?.isEnabled = index > 0
            previewNextButton?.isEnabled = index + 1 < count
            previewCopyButton?.title = "复制本段"
            previewSaveButton?.title = "保存 \(count) 段 \(exportFormat.shortLabel)…"
        } else {
            previewCopyButton?.title = "复制"
            previewSaveButton?.title = "保存 \(exportFormat.shortLabel)…"
        }

        previewLoadToken &+= 1
        let token = previewLoadToken

        // 末段直接复用内存缓存；已落盘分段在后台线程解码，避免 60,000px PNG 阻塞主线程。
        if index >= 0 && index < sealedSegments.count {
            let seg = sealedSegments[index]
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
                    guard let self, previewLoadToken == token, let decoded else { return }
                    self.applyPreviewImage(decoded, at: index)
                }
            }
            return
        }

        if let image = stitchImage() {
            applyPreviewImage(image, at: index)
        }
    }

    @objc private func prevPreviewSegment() { stepPreviewSegment(-1) }
    @objc private func nextPreviewSegment() { stepPreviewSegment(1) }

    private func stepPreviewSegment(_ delta: Int) {
        guard segmentCount > 1 else { return }
        let next = min(segmentCount - 1, max(0, currentSegmentIndex + delta))
        if next != currentSegmentIndex {
            displayPreviewSegment(at: next)
        }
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
        clearSealedSegments()
        stitcher.reset(); cachedStitchedImage = nil; previous = nil; totalHeight = 0; stopReason = ""
        previewWindow?.orderOut(nil)
        buildStatusMenu()
    }

    /// 较长截图点击放弃前给轻量确认，避免误触丢失半分钟滚动成果。
    @objc func discardWithConfirmation() {
        guard hasCapture else { return }
        if overallTotalHeight > 3000 {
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

    /// 后台编码 PNG 写入系统剪贴板（多段时复制当前预览段；已落盘段直读零重编码）。
    @objc func copyToClipboard() {
        guard hasCapture else { setStatus("没有可复制的截图。"); return }
        let idx = min(max(0, currentSegmentIndex), max(0, segmentCount - 1))
        let isMulti = segmentCount > 1
        let defaultTitle = isMulti ? "复制本段" : "复制"
        let sealedCopy: SealedSegment? = (idx < sealedSegments.count) ? sealedSegments[idx] : nil
        let memImage: CGImage? = (sealedCopy == nil) ? stitchImage() : nil
        guard sealedCopy != nil || memImage != nil else {
            showToast("图片过大，无法分配内存", symbol: "exclamationmark.triangle")
            return
        }
        let width = sealedCopy?.width ?? memImage!.width
        let height = sealedCopy?.height ?? memImage!.height
        previewCopyButton?.isEnabled = false
        previewCopyButton?.title = "复制中…"
        Task.detached(priority: .userInitiated) {
            let pngData: Data?
            if let seg = sealedCopy {
                pngData = try? Data(contentsOf: seg.fileURL)
            } else if let img = memImage {
                pngData = encodePNGData(img)
            } else {
                pngData = nil
            }
            await MainActor.run {
                if let pngData {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    let label = isMulti ? "第 \(idx + 1) 段（\(width) × \(height)）" : "\(width) × \(height)"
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
                    self.setStatus("复制失败，请尝试保存为 PNG。")
                    self.showToast("复制失败，请尝试保存为 PNG", symbol: "exclamationmark.triangle")
                    previewCopyButton?.isEnabled = true
                    previewCopyButton?.title = defaultTitle
                }
            }
        }
    }

    @objc func save() {
        guard hasCapture else { setStatus("没有可保存的截图。"); return }
        let count = segmentCount
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let panel = NSSavePanel()
        let initialFormat = exportFormat
        panel.allowedContentTypes = [initialFormat == .jpeg ? .jpeg : .png]
        panel.nameFieldStringValue = "LongScreencap \(formatter.string(from: Date())).\(initialFormat.fileExtension)"

        func applyFormatUI(_ fmt: ExportFormat, to targetPanel: NSSavePanel, width: Int, height: Int, segCount: Int) {
            targetPanel.allowedContentTypes = [fmt == .jpeg ? .jpeg : .png]
            let currentName = targetPanel.nameFieldStringValue
            let stem = (currentName as NSString).deletingPathExtension
            let safeStem = stem.isEmpty ? "LongScreencap" : stem
            targetPanel.nameFieldStringValue = "\(safeStem).\(fmt.fileExtension)"
            if segCount <= 1 {
                let desc = fmt == .jpeg ? "JPEG 90% 高清" : "PNG 无损"
                targetPanel.message = "\(width) × \(height) px · \(desc)"
            } else {
                let lastTag = String(format: "%02d", segCount)
                let ext = fmt.fileExtension
                targetPanel.message = "共 \(segCount) 段（总高 \(height) px），将自动保存为 _01.\(ext) … _\(lastTag).\(ext)"
            }
        }

        if count <= 1 {
            guard let image = stitchImage() else { setStatus("图片过大，无法分配内存。"); return }
            let width = image.width, height = image.height
            applyFormatUI(initialFormat, to: panel, width: width, height: height, segCount: 1)
            let accessory = SaveFormatAccessory(initial: initialFormat, panel: panel) { [weak self] fmt, targetPanel in
                self?.exportFormat = fmt
                UserDefaults.standard.set(fmt.rawValue, forKey: "exportFormat")
                self?.updatePreviewSaveButtonTitle()
                self?.buildStatusMenu()
                applyFormatUI(fmt, to: targetPanel, width: width, height: height, segCount: 1)
            }
            panel.accessoryView = accessory.view
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { setStatus("截图已保留，可从菜单再次保存。"); return }
            let chosenFormat = accessory.format
            previewSaveButton?.isEnabled = false
            setStatus("正在保存 \(chosenFormat.shortLabel)…")
            Task.detached(priority: .userInitiated) {
                let ok = encodeImage(image, format: chosenFormat, to: url)
                await MainActor.run {
                    if ok {
                        Log.write("saved \(width)x\(height) \(chosenFormat.shortLabel) to \(url.lastPathComponent)")
                        self.setStatus("已保存 \(width) × \(height) \(chosenFormat.shortLabel)")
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
            return
        }

        // 多段批量保存：选定基础文件名后自动输出 _01.jpg/.png … _NN.jpg/.png。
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
        let ext = chosenFormat.fileExtension
        let dir = baseURL.deletingLastPathComponent()
        let stem = baseURL.deletingPathExtension().lastPathComponent
        previewSaveButton?.isEnabled = false
        setStatus("正在保存 \(count) 张分段 \(chosenFormat.shortLabel)…")

        Task.detached(priority: .userInitiated) {
            // 多段并行导出（限流最多 4 路并发）：既能吃满多核加速，又避免 10 段 1 亿像素大图同时解码引发内存峰值过高。
            enum ExportJob: Sendable {
                case sealed(index: Int, source: URL, dest: URL)
                case tail(index: Int, image: CGImage, dest: URL)
            }
            var jobs: [ExportJob] = []
            jobs.reserveCapacity(sealedSnapshot.count + (tailImage == nil ? 0 : 1))
            for (i, seg) in sealedSnapshot.enumerated() {
                let dest = dir.appendingPathComponent(String(format: "%@_%02d.%@", stem, i + 1, ext))
                jobs.append(.sealed(index: i, source: seg.fileURL, dest: dest))
            }
            if let tail = tailImage {
                let tailIndex = sealedSnapshot.count
                let dest = dir.appendingPathComponent(String(format: "%@_%02d.%@", stem, tailIndex + 1, ext))
                jobs.append(.tail(index: tailIndex, image: tail, dest: dest))
            }

            let maxConcurrent = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
            let results: [(Int, URL?)] = await withTaskGroup(of: (Int, URL?).self) { group in
                func enqueue(_ job: ExportJob) {
                    group.addTask {
                        switch job {
                        case let .sealed(i, srcURL, dest):
                            if chosenFormat == .png {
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
                                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
                                      encodeImage(img, format: .jpeg, to: dest) else {
                                    return (i, nil)
                                }
                                return (i, dest)
                            }
                        case let .tail(i, img, dest):
                            return encodeImage(img, format: chosenFormat, to: dest) ? (i, dest) : (i, nil)
                        }
                    }
                }

                var nextIdx = 0
                while nextIdx < min(maxConcurrent, jobs.count) {
                    enqueue(jobs[nextIdx])
                    nextIdx += 1
                }
                var collected: [(Int, URL?)] = []
                collected.reserveCapacity(jobs.count)
                for await item in group {
                    collected.append(item)
                    if nextIdx < jobs.count {
                        enqueue(jobs[nextIdx])
                        nextIdx += 1
                    }
                }
                return collected
            }

            let sorted = results.sorted { $0.0 < $1.0 }
            let finalOK = !sorted.isEmpty && sorted.allSatisfy { $0.1 != nil }
            let finalURLs = sorted.compactMap { $0.1 }
            await MainActor.run {
                if finalOK && !finalURLs.isEmpty {
                    Log.write("saved \(finalURLs.count) segmented \(chosenFormat.shortLabel)s (totalHeight=\(totalH)) to \(dir.path)")
                    self.setStatus("已保存 \(finalURLs.count) 张分段 \(chosenFormat.shortLabel)（总高 \(totalH) px）")
                    self.showToast("已保存 \(finalURLs.count) 张分段 \(chosenFormat.shortLabel)", symbol: "checkmark.circle.fill")
                    self.clearResult()
                    NSWorkspace.shared.activateFileViewerSelecting(finalURLs)
                } else {
                    Log.write("segmented save failed at \(dir.path)")
                    self.setStatus("分段保存失败，截图仍保留，可重试。")
                    self.showToast("分段保存失败，截图已保留可重试", symbol: "exclamationmark.triangle")
                    previewSaveButton?.isEnabled = true
                }
            }
        }
    }
}
