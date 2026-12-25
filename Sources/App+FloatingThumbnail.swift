import Cocoa

/// 截取完成后的默认呈现方式：单段正常完成弹桌角非抢焦浮动贴纸（默认），或直接打开完整 Retina 预览窗。
enum PostCapturePresentation: String, Sendable {
    case floatingThumbnail
    case previewWindow
}

/// 内存中维护、临时目录落盘的最近截图快照（最多保留 3 张，应用退出即彻底清理）。
struct RecentCaptureRecord: Sendable {
    let id: UUID
    let timestamp: Date
    let width: Int
    let totalHeight: Int
    let segmentFiles: [SealedSegment]
    let menuTitle: String
}

/// 非抢焦桌角浮动贴纸窗口：不抢夺微信、浏览器或 IDE 的键盘焦点。
final class FloatingThumbnailPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 桌角浮动缩略图贴纸主体卡片：卡片背景与左侧缩略图均可直接按住拖出文件到微信/飞书/Finder。
private final class FloatingThumbnailCardView: NSView, NSDraggingSource {
    var onPrepareDragFile: (() -> URL?)?
    var onDragDelivered: (() -> Void)?
    var onDragCancelled: (() -> Void)?
    var onOpenPreview: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCloseStash: (() -> Void)?

    private let effectBg = AdaptiveEffectView()
    private let thumbContainer = NSView()
    private let thumbImageView = NSImageView()
    private let heightBadge = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "长截图就绪")
    private let detailLabel = NSTextField(labelWithString: "")
    private let copyBtn = NSButton()
    private let editBtn = NSButton()
    private let closeBtn = NSButton()

    private var previewThumbImage: NSImage?
    private var mouseDownPoint: NSPoint = .zero
    private var isTrackingDrag = false
    private var didStartDrag = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        effectBg.frame = bounds
        effectBg.autoresizingMask = [.width, .height]
        effectBg.material = .hudWindow
        effectBg.blendingMode = .behindWindow
        effectBg.state = .active
        effectBg.wantsLayer = true
        effectBg.layer?.cornerRadius = 14
        effectBg.layer?.masksToBounds = true
        effectBg.layer?.borderWidth = 1
        effectBg.updateAdaptiveBorder()
        addSubview(effectBg)
        toolTip = "按住卡片直接拖到微信、飞书或桌面发图；单击缩略图展开完整预览"

        // 左侧竖向缩略图视窗
        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerRadius = 8
        thumbContainer.layer?.masksToBounds = true
        thumbContainer.layer?.borderWidth = 0.5
        thumbContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        thumbContainer.translatesAutoresizingMaskIntoConstraints = false

        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbImageView.imageAlignment = .alignTop
        thumbImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(thumbImageView)

        heightBadge.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        heightBadge.textColor = .white
        heightBadge.alignment = .center
        heightBadge.wantsLayer = true
        heightBadge.layer?.cornerRadius = 6
        heightBadge.layer?.masksToBounds = true
        heightBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        heightBadge.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(heightBadge)

        NSLayoutConstraint.activate([
            thumbContainer.widthAnchor.constraint(equalToConstant: 72),
            thumbImageView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor),
            thumbImageView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor),
            thumbImageView.topAnchor.constraint(equalTo: thumbContainer.topAnchor),
            thumbImageView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor),
            heightBadge.centerXAnchor.constraint(equalTo: thumbContainer.centerXAnchor),
            heightBadge.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -5),
        ])

        // 右侧信息与快捷动作列
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor

        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "收起暂存到菜单栏")
        closeBtn.bezelStyle = .inline
        closeBtn.isBordered = false
        closeBtn.contentTintColor = .secondaryLabelColor
        closeBtn.toolTip = "关闭浮窗（未导出时暂存到菜单栏）"
        closeBtn.target = self
        closeBtn.action = #selector(closeClicked)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            closeBtn.widthAnchor.constraint(equalToConstant: 18),
            closeBtn.heightAnchor.constraint(equalToConstant: 18),
        ])

        let headerRow = NSStackView(views: [titleLabel, NSView(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 4

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 2

        copyBtn.title = "复制"
        copyBtn.bezelStyle = .rounded
        copyBtn.controlSize = .small
        copyBtn.bezelColor = .controlAccentColor
        copyBtn.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        copyBtn.imagePosition = .imageLeading
        copyBtn.toolTip = "复制到剪贴板并收起浮窗"
        copyBtn.target = self
        copyBtn.action = #selector(copyClicked)

        editBtn.title = "预览 / 打码…"
        editBtn.bezelStyle = .rounded
        editBtn.controlSize = .small
        editBtn.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        editBtn.imagePosition = .imageLeading
        editBtn.toolTip = "打开完整 Retina 预览窗进行缩放、头尾裁剪、打码或保存"
        editBtn.target = self
        editBtn.action = #selector(editClicked)

        let btnCol = NSStackView(views: [copyBtn, editBtn])
        btnCol.orientation = .vertical
        btnCol.alignment = .leading
        btnCol.spacing = 5
        copyBtn.widthAnchor.constraint(equalTo: btnCol.widthAnchor).isActive = true
        editBtn.widthAnchor.constraint(equalTo: btnCol.widthAnchor).isActive = true

        let rightCol = NSStackView(views: [headerRow, detailLabel, NSView(), btnCol])
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = 5
        headerRow.widthAnchor.constraint(equalTo: rightCol.widthAnchor).isActive = true
        btnCol.widthAnchor.constraint(equalTo: rightCol.widthAnchor).isActive = true

        let root = NSStackView(views: [thumbContainer, rightCol])
        root.orientation = .horizontal
        root.alignment = .top
        root.spacing = 11
        root.translatesAutoresizingMaskIntoConstraints = false
        effectBg.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: effectBg.leadingAnchor, constant: 11),
            root.trailingAnchor.constraint(equalTo: effectBg.trailingAnchor, constant: -11),
            root.topAnchor.constraint(equalTo: effectBg.topAnchor, constant: 11),
            root.bottomAnchor.constraint(equalTo: effectBg.bottomAnchor, constant: -11),
            thumbContainer.heightAnchor.constraint(equalTo: root.heightAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(thumbnail: NSImage, width: Int, height: Int) {
        previewThumbImage = thumbnail
        thumbImageView.image = thumbnail
        heightBadge.stringValue = " \(height) px "
        detailLabel.stringValue = "\(width) × \(height)\n按住拖出发图"
        copyBtn.title = "复制"
        copyBtn.isEnabled = true
    }

    func markCopiedFeedback() {
        copyBtn.title = "已复制 ✓"
        copyBtn.isEnabled = false
    }

    @objc private func copyClicked() { onCopy?() }
    @objc private func editClicked() { onOpenPreview?() }
    @objc private func closeClicked() { onCloseStash?() }

    override func resetCursorRects() {
        addCursorRect(thumbContainer.frame, cursor: .openHand)
    }

    private func isPointOnInteractiveControl(_ p: NSPoint) -> Bool {
        for btn in [copyBtn, editBtn, closeBtn] {
            let rectInSelf = convert(btn.bounds, from: btn)
            if rectInSelf.insetBy(dx: -2, dy: -2).contains(p) { return true }
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if isPointOnInteractiveControl(p) {
            isTrackingDrag = false
            super.mouseDown(with: event)
            return
        }
        isTrackingDrag = true
        didStartDrag = false
        mouseDownPoint = p
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingDrag, !didStartDrag else { return }
        let cur = convert(event.locationInWindow, from: nil)
        if hypot(cur.x - mouseDownPoint.x, cur.y - mouseDownPoint.y) < 4 { return }
        didStartDrag = true
        guard let url = onPrepareDragFile?() else {
            didStartDrag = false
            NSCursor.arrow.set()
            return
        }
        window?.alphaValue = 0.42
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let preview = makeFloatingDragPreview(fileName: url.lastPathComponent)
        item.setDraggingFrame(NSRect(origin: .zero, size: preview.size), contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.arrow.set()
        let wasTracking = isTrackingDrag
        let dragged = didStartDrag
        isTrackingDrag = false
        didStartDrag = false
        if wasTracking && !dragged {
            let p = convert(event.locationInWindow, from: nil)
            let thumbRect = convert(thumbContainer.bounds, from: thumbContainer)
            if thumbRect.contains(p) || event.clickCount >= 2 {
                onOpenPreview?()
            }
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isTrackingDrag = false
        didStartDrag = false
        NSCursor.arrow.set()
        if operation != [] {
            onDragDelivered?()
        } else {
            window?.alphaValue = 1.0
            onDragCancelled?()
        }
    }

    private func makeFloatingDragPreview(fileName: String) -> NSImage {
        let size = NSSize(width: 214, height: 42)
        return NSImage(size: size, flipped: false) { rect in
            let card = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(roundedRect: card, xRadius: 9, yRadius: 9)
            NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()

            let tr = NSRect(x: 8, y: 6, width: 22, height: 30)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: tr, xRadius: 3, yRadius: 3).addClip()
            if let img = self.previewThumbImage {
                img.draw(in: tr, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                NSColor.controlAccentColor.withAlphaComponent(0.25).setFill()
                tr.fill()
            }
            NSGraphicsContext.restoreGraphicsState()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
            let clipped = fileName.count > 24 ? String(fileName.prefix(23)) + "…" : fileName
            (clipped as NSString).draw(in: NSRect(x: 37, y: 13, width: 168, height: 16), withAttributes: attrs)
            return true
        }
    }
}

extension App {
    /// 呈现桌角非抢焦浮动缩略图贴纸（仅用于单段正常截图；常驻直至拖出、复制、进入预览、点关闭或发起新截图）。
    func showFloatingThumbnail() {
        guard hasCapture, segmentCount == 1, let image = stitchImage() else {
            showPreview()
            return
        }
        dismissFloatingThumbnail(silent: true)
        previewWindow?.orderOut(nil)

        let screen = targetPreviewScreen()
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cardW: CGFloat = 236
        let cardH: CGFloat = 148
        let targetOrigin = NSPoint(x: vf.maxX - cardW - 20, y: vf.minY + 20)
        let startOrigin = NSPoint(x: targetOrigin.x + 18, y: targetOrigin.y)

        let panel = FloatingThumbnailPanel(
            contentRect: NSRect(origin: startOrigin, size: NSSize(width: cardW, height: cardH)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false

        let card = FloatingThumbnailCardView(frame: NSRect(origin: .zero, size: NSSize(width: cardW, height: cardH)))
        card.autoresizingMask = [.width, .height]
        let thumbImg = makeFloatingCardThumbnail(from: image)
        card.configure(thumbnail: thumbImg, width: image.width, height: image.height)

        let stickerToken = captureSaveToken
        card.onPrepareDragFile = { [weak self] in
            self?.prepareFloatingThumbnailDragFile()
        }
        card.onDragDelivered = { [weak self] in
            guard let self else { return }
            if shouldMarkSaved(saveToken: stickerToken, currentToken: self.captureSaveToken) {
                self.markAllSegmentsDelivered(asSaved: false)
            }
            self.dismissFloatingThumbnail(silent: true)
            self.showToast("已拖出长截图", symbol: "checkmark.circle.fill", duration: 1.8)
        }
        card.onOpenPreview = { [weak self] in
            guard let self else { return }
            self.dismissFloatingThumbnail(silent: true)
            self.showPreview()
        }
        card.onCopy = { [weak self, weak card] in
            guard let self else { return }
            card?.markCopiedFeedback()
            self.copyToClipboard()
        }
        card.onCloseStash = { [weak self] in
            guard let self else { return }
            self.dismissFloatingThumbnail(silent: false)
        }

        panel.contentView = card
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        floatingThumbnailPanel = panel
        prewarmFloatingThumbnailDragFile(for: image)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
            panel.animator().setFrameOrigin(targetOrigin)
        }
    }

    func dismissFloatingThumbnail(silent: Bool) {
        floatingThumbPrewarmTask?.cancel()
        floatingThumbPrewarmTask = nil
        guard let panel = floatingThumbnailPanel else { return }
        floatingThumbnailPanel = nil
        if silent {
            panel.orderOut(nil)
            return
        }
        let exitOrigin = NSPoint(x: panel.frame.origin.x + 14, y: panel.frame.origin.y)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0
            panel.animator().setFrameOrigin(exitOrigin)
        }, completionHandler: {
            MainActor.assumeIsolated {
                panel.orderOut(nil)
            }
        })
        if hasUnsavedCapture {
            showToast("已暂存到菜单栏（见顶部蓝点），随时可继续导出", symbol: "menubar.rectangle", duration: 2.4)
        }
    }

    private func makeFloatingCardThumbnail(from image: CGImage) -> NSImage {
        // 截取长图顶部约 1.8 倍宽度的精华首屏区域做高清缩略预览，让标题和布局一目了然。
        let cropH = min(image.height, max(1, Int((Double(image.width) * 1.85).rounded())))
        let sub = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: cropH)) ?? image
        return NSImage(cgImage: sub, size: NSSize(width: 72, height: 126))
    }

    private func prewarmFloatingThumbnailDragFile(for image: CGImage) {
        floatingThumbPrewarmTask?.cancel()
        let token = captureSaveToken
        let fmt = exportFormat
        floatingThumbPrewarmTask = Task.detached(priority: .utility) {
            let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let uniqueTag = String(UUID().uuidString.prefix(4))
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("LongScreencap \(formatter.string(from: Date()))-\(uniqueTag).\(fmt.fileExtension)")
            guard encodeImage(image, format: fmt, to: url) else { return }
            await MainActor.run { [weak self] in
                guard let self, self.captureSaveToken == token else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                self.floatingThumbCachedURL = url
                self.floatingThumbCachedFormat = fmt
                self.floatingThumbCachedToken = token
                self.retainTempDragFile(url)
            }
        }
    }

    func prepareFloatingThumbnailDragFile() -> URL? {
        if floatingThumbCachedToken == captureSaveToken,
           floatingThumbCachedFormat == exportFormat,
           let cached = floatingThumbCachedURL,
           FileManager.default.fileExists(atPath: cached.path) {
            retainTempDragFile(cached)
            return cached
        }
        guard let image = stitchImage() else { return nil }
        let fmt = exportFormat
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let uniqueTag = String(UUID().uuidString.prefix(4))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongScreencap \(formatter.string(from: Date()))-\(uniqueTag).\(fmt.fileExtension)")
        guard encodeImage(image, format: fmt, to: url) else { return nil }
        floatingThumbCachedURL = url
        floatingThumbCachedFormat = fmt
        floatingThumbCachedToken = captureSaveToken
        retainTempDragFile(url)
        return url
    }

    // MARK: - 轻量「最近 3 张截图」防误覆盖临时历史（仅存本会话临时目录，退出即清）

    func archiveCurrentCaptureToRecentHistory() {
        guard hasCapture else { return }
        let capID = currentCaptureUUID
        if recentHistoryItems.contains(where: { $0.id == capID }) { return }

        let sealedSnapshot = sealedSegments
        let tailSnapshot = stitcher.isEmpty ? nil : stitchImage()
        let totalH = overallTotalHeight
        let width = sealedSnapshot.first?.width ?? tailSnapshot?.width ?? 0
        guard width > 0, totalH > 0 else { return }

        let rootDir: URL
        if let existing = tempHistoryDir {
            rootDir = existing
        } else {
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("LongScreencap-Recent-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            tempHistoryDir = created
            rootDir = created
        }

        let itemDir = rootDir.appendingPathComponent(capID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        let capturedAt = Date()
        let timeFmt = DateFormatter(); timeFmt.dateFormat = "HH:mm:ss"
        let count = sealedSnapshot.count + (tailSnapshot == nil ? 0 : 1)
        let title = count > 1
            ? "\(timeFmt.string(from: capturedAt)) · \(count) 段 · \(width)×\(totalH) px"
            : "\(timeFmt.string(from: capturedAt)) · \(width)×\(totalH) px"

        Task.detached(priority: .utility) {
            var stored: [SealedSegment] = []
            let fm = FileManager.default
            for (idx, seg) in sealedSnapshot.enumerated() {
                let dst = itemDir.appendingPathComponent(String(format: "hist_%02d.png", idx + 1))
                do {
                    if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                    try fm.copyItem(at: seg.fileURL, to: dst)
                    stored.append(SealedSegment(fileURL: dst, width: seg.width, height: seg.height))
                } catch {
                    return
                }
            }
            if let tail = tailSnapshot {
                let dst = itemDir.appendingPathComponent(String(format: "hist_%02d.png", stored.count + 1))
                guard encodePNG(tail, to: dst) else {
                    try? fm.removeItem(at: itemDir)
                    return
                }
                stored.append(SealedSegment(fileURL: dst, width: tail.width, height: tail.height))
            }
            guard !stored.isEmpty else { return }
            let record = RecentCaptureRecord(
                id: capID,
                timestamp: capturedAt,
                width: width,
                totalHeight: totalH,
                segmentFiles: stored,
                menuTitle: title
            )
            await MainActor.run { [weak self] in
                guard let self else {
                    try? FileManager.default.removeItem(at: itemDir)
                    return
                }
                self.recentHistoryItems.removeAll { $0.id == capID }
                self.recentHistoryItems.insert(record, at: 0)
                while self.recentHistoryItems.count > 3 {
                    let evicted = self.recentHistoryItems.removeLast()
                    if let folder = evicted.segmentFiles.first?.fileURL.deletingLastPathComponent() {
                        try? FileManager.default.removeItem(at: folder)
                    }
                }
                self.buildStatusMenu()
            }
        }
    }

    @objc func restoreRecentCaptureFromMenu(_ sender: NSMenuItem) {
        guard !capturing && !selecting && !stopping else { return }
        let index = sender.tag
        guard index >= 0 && index < recentHistoryItems.count else { return }
        let record = recentHistoryItems[index]
        guard record.segmentFiles.allSatisfy({ FileManager.default.fileExists(atPath: $0.fileURL.path) }) else {
            showToast("该临时历史截图已失效", symbol: "exclamationmark.triangle")
            recentHistoryItems.remove(at: index)
            buildStatusMenu()
            return
        }
        if record.id == currentCaptureUUID && hasCapture {
            dismissFloatingThumbnail(silent: true)
            showPreview()
            return
        }
        guard confirmReplaceUndeliveredCaptureIfNeeded(actionTitle: "切换至历史截图") else { return }
        dismissFloatingThumbnail(silent: true)
        clearResult()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongScreencap-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempSegmentDir = dir

        var copiedSegments: [SealedSegment] = []
        for (i, seg) in record.segmentFiles.enumerated() {
            let dst = dir.appendingPathComponent(String(format: "part_%02d.png", i + 1))
            if (try? FileManager.default.copyItem(at: seg.fileURL, to: dst)) != nil {
                copiedSegments.append(SealedSegment(fileURL: dst, width: seg.width, height: seg.height))
            }
        }
        guard !copiedSegments.isEmpty else {
            clearResult()
            showToast("恢复历史截图失败", symbol: "exclamationmark.triangle")
            return
        }

        currentCaptureUUID = record.id
        sealedSegments = copiedSegments
        sealedTotalHeight = copiedSegments.reduce(0) { $0 + $1.height }
        currentSegmentIndex = 0
        deliveryState = .delivered
        deliveredSegments = Set(0..<copiedSegments.count)
        stopReason = "已从最近记录恢复"
        buildStatusMenu()
        showPreview()
    }

    func cleanupRecentHistoryOnQuit() {
        recentHistoryItems.removeAll()
        if let dir = tempHistoryDir {
            try? FileManager.default.removeItem(at: dir)
            tempHistoryDir = nil
        }
    }
}
