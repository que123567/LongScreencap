import Cocoa
import ScreenCaptureKit
import Carbon

// 框选、自动/手动滚动和截图生命周期。
extension App {
    private static let autoScrollTag: Int64 = 0x4C534352
    @objc func discard() {
        guard canDiscardCapture(capturing: capturing, stopping: stopping, hasCapture: hasCapture) else { return }
        discardPending = true
        if capturing { stopCapture() } else { clearResult(); setStatus("已放弃当前截图。"); show() }
    }

    /// 停止接收新帧后保持 stopping，直到队列清空、异步流停止。
    func stopCapture() {
        unregisterStopHotkeys()
        phase = .stopping
        setHUDStoppingAppearance()
        if !sessionAutomatic, !stitchSession.isEmpty, !discardPending {
            // 冻结手动队列，处理完按下 Esc 前已经到达的回滚帧。
            activeSession?.buffersFrames = false
        } else {
            task?.cancel()
        }
        Log.write("stopCapture reason=\(stopReason)")
        buildStatusMenu()
    }

    // 停止类热键只在截取中注册；切到其他应用时注销，
    // 让 Esc 在那里恢复正常功能。重复调用是幂等的。
    func registerStopHotkeys() {
        if hotKey == nil {
            RegisterEventHotKey(UInt32(kVK_ANSI_X), UInt32(cmdKey | shiftKey), EventHotKeyID(signature:0x4C534352,id:1), GetApplicationEventTarget(), 0, &hotKey)
        }
        if escapeHotKey == nil {
            RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature:0x4C534352,id:2), GetApplicationEventTarget(), 0, &escapeHotKey)
        }
    }

    func unregisterStopHotkeys() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let escapeHotKey { UnregisterEventHotKey(escapeHotKey); self.escapeHotKey = nil }
    }

    @objc func startNewCapture() {
        guard !capturing && !selecting && !stopping else { return }
        if hasCapture { clearResult() }
        selectArea()
    }

    /// 统一各新截图入口（⌘⇧9、菜单开始新截图、预览重截、按上次选区重截）的未导出保护逻辑：
    /// 已复制/拖出/保存的结果直接放行；超过 3000px、多段或已打码裁剪的未导出结果弹出统一确认，允许一键先看预览或放弃重截。
    func confirmReplaceUndeliveredCaptureIfNeeded(actionTitle: String) -> Bool {
        guard hasUnsavedCapture else { return true }
        let needsProtection = overallTotalHeight > 3000 || segmentCount > 1 || hasAnyPreviewEdits
        guard needsProtection else { return true }

        let previewVisible = (previewWindow?.isVisible == true)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "当前截图尚未导出或保存"
        let segDesc = segmentCount > 1 ? "共 \(segmentCount) 段、" : ""
        let editDesc = hasAnyPreviewEdits ? "（含裁剪/打码编辑）" : ""
        alert.informativeText = "继续将替换已截取的 \(segDesc)\(overallTotalHeight) px 截图\(editDesc)，确定继续？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: actionTitle)
        if !previewVisible {
            alert.addButton(withTitle: "查看当前截图")
        }
        alert.addButton(withTitle: "取消")
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            return true
        }
        if !previewVisible && resp == .alertSecondButtonReturn {
            showPreview()
        }
        return false
    }

    /// 预览窗或菜单栏触发“重截 / 开始新截图”时，对未导出重度成果做统一保护。
    @objc func startNewCaptureWithConfirmation() {
        guard !capturing && !selecting && !stopping else { return }
        guard confirmReplaceUndeliveredCaptureIfNeeded(actionTitle: "放弃并重截") else { return }
        startNewCapture()
    }

    @objc func repeatLastCapture() {
        guard !capturing && !selecting && !stopping else { return }
        guard let lastRect = lastSelectionRect, let screenID = lastSelectionScreenID else {
            showToast("暂无上次选区记录，请先框选一次", symbol: "crop")
            selectArea()
            return
        }
        guard confirmReplaceUndeliveredCaptureIfNeeded(actionTitle: "继续重截") else { return }
        if hasCapture {
            clearResult()
        }
        guard CGPreflightScreenCaptureAccess() else {
            setStatus("采集画面需要屏幕录制权限，请在系统设置中开启")
            showPermissionGuide(.screenCapture)
            return
        }
        guard !automatic || AXIsProcessTrusted() else {
            setStatus("自动滚动需要辅助功能权限，请在系统设置中开启或切为手动滚动")
            showPermissionGuide(.accessibility)
            return
        }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screenID
        }) else {
            showToast("上次截图所在显示器已断开，请重新框选", symbol: "display.trianglebadge.exclamationmark")
            selectArea()
            return
        }
        phase = .selecting
        startCapture(on: screen, localRect: lastRect)
    }

    @objc func switchToManualDuringCapture() {
        guard capturing && sessionAutomatic else { return }
        sessionAutomatic = false
        activeSession?.buffersFrames = true
        updateHUDModeAppearance(paused: false)
        setStatus("已切为手动 · 上滚缩短，下滚继续 · Esc 完成")
        Log.write("user switched to manual during capture")
        buildStatusMenu()
    }

    @objc func selectArea() {
        guard !capturing && !selecting && !stopping else { return }
        dismissPermissionGuide()
        pendingPermissionSelection = nil
        guard confirmReplaceUndeliveredCaptureIfNeeded(actionTitle: "放弃并新截") else { return }
        if hasCapture {
            clearResult()
        }
        guard CGPreflightScreenCaptureAccess() else {
            setStatus("采集画面需要屏幕录制权限，请在系统设置中开启")
            showPermissionGuide(.screenCapture)
            return
        }
        guard !automatic || AXIsProcessTrusted() else {
            setStatus("自动滚动需要辅助功能权限，请在系统设置中开启或切为手动滚动")
            showPermissionGuide(.accessibility)
            return
        }
        phase = .selecting
        let mouseLoc = NSEvent.mouseLocation
        var activeOverlay: SelectionWindow?
        for screen in NSScreen.screens {
            let win = showRegionSelector(screen)
            if NSMouseInRect(mouseLoc, screen.frame, false) {
                activeOverlay = win
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        if let keyWin = activeOverlay ?? (overlays.first as? SelectionWindow) {
            keyWin.makeKeyAndOrderFront(nil)
            if let contentView = keyWin.contentView {
                keyWin.makeFirstResponder(contentView)
            }
        }
    }

    /// 同步获取指定屏幕上所有可见普通窗口边界（Cocoa 局部坐标），不触发权限弹窗。
    private func visibleWindowGuides(for screen: NSScreen) -> [WindowGuide] {
        guard let displayNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return [] }
        let displayBounds = CGDisplayBounds(displayNum.uint32Value)
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var guides: [WindowGuide] = []
        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != myPID,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgRect.width >= 120, cgRect.height >= 120,
                  cgRect.intersects(displayBounds) else { continue }
            let localX = cgRect.minX - displayBounds.minX
            let localY = displayBounds.height - (cgRect.maxY - displayBounds.minY)
            let localRect = NSRect(x: localX, y: localY, width: cgRect.width, height: cgRect.height)
            let appName = (info[kCGWindowOwnerName as String] as? String) ?? "目标窗口"
            guides.append(WindowGuide(rect: localRect, appName: appName))
        }
        return guides
    }

    /// 将屏幕坐标换算成窗口内逻辑点；采集完整窗口后再按整数像素裁剪。
    @discardableResult
    func showRegionSelector(_ screen: NSScreen) -> SelectionWindow {
        let overlay = SelectionWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.level = .screenSaver
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.windowGuides = visibleWindowGuides(for: screen)
        view.initialAutomatic = automatic
        view.topSafeInset = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
        overlay.contentView = view
        view.onBecameActiveOverlay = { [weak self, weak view] in
            guard let self else { return }
            for win in self.overlays {
                if let other = win.contentView as? SelectionView, other !== view {
                    other.clearSelection()
                }
            }
        }
        view.done = { [weak self, weak view] rect in
            guard let self else { return }
            let chosenAutomatic = view?.initialAutomatic ?? self.automatic
            self.overlays.forEach { $0.orderOut(nil) }; self.overlays.removeAll(); self.phase = .idle
            guard let rect else { self.show(); return }
            // 用户在框选浮动条里切回自动模式时再次确认辅助功能权限，缺权限时保留已确认选区。
            if chosenAutomatic && !AXIsProcessTrusted() {
                if let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                    self.pendingPermissionSelection = (screenID, rect)
                }
                self.showPermissionGuide(.accessibility)
                self.show()
                return
            }
            self.pendingPermissionSelection = nil
            self.phase = .selecting
            self.startCapture(on: screen, localRect: rect, automatic: chosenAutomatic)
        }
        overlays.append(overlay)
        overlay.orderFrontRegardless()
        return overlay
    }

    func startCapture(on screen: NSScreen, localRect rect: NSRect, automatic useAutomatic: Bool? = nil) {
        let runAutomatic = useAutomatic ?? self.automatic
        self.captureScreenFrame = screen.frame
        self.captureSelectionScreenRect = NSRect(x: screen.frame.minX + rect.minX, y: screen.frame.minY + rect.minY, width: rect.width, height: rect.height)
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        cfg.showsCursor = false
        self.config = cfg
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
        let bounds = CGDisplayBounds(id)
        self.scrollPoint = CGPoint(x: bounds.minX + rect.midX, y: bounds.minY + screen.frame.height - rect.midY)
        Task { @MainActor in
            // begin() 在同一作用域内会把阶段推进到 capturing；只在仍处于框选准备时才回落。
            defer { if self.phase == .selecting { self.phase = .idle }; self.buildStatusMenu() }
            try? await Task.sleep(nanoseconds: 200_000_000)
            var element: AXUIElement?
            var pid: pid_t = 0
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(self.scrollPoint.x), Float(self.scrollPoint.y), &element) == .success, let element {
                AXUIElementGetPid(element, &pid)
            }
            self.targetApp = pid > 0 && pid != ProcessInfo.processInfo.processIdentifier ? NSRunningApplication(processIdentifier: pid) : nil
            guard !runAutomatic || self.targetApp != nil else {
                let msg = "无法确定滚动目标，请框选其他应用的内容区域"
                self.setStatus(msg); self.showToast(msg, symbol: "exclamationmark.triangle"); self.show(); return
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard content.displays.contains(where: { $0.displayID == id }) else {
                    let msg = "所选屏幕已断开，请重新框选"
                    self.hideHUD(); self.setStatus(msg); self.showToast(msg, symbol: "display.trianglebadge.exclamationmark"); self.show(); return
                }
                if self.targetApp == nil {
                    let selected = content.windows.first { $0.windowLayer == 0 && $0.frame.contains(self.scrollPoint) && $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier }
                    self.targetApp = selected?.owningApplication.flatMap { NSRunningApplication(processIdentifier: $0.processID) }
                }
                let selection = CGRect(x: bounds.minX + cfg.sourceRect.minX,
                                       y: bounds.minY + cfg.sourceRect.minY,
                                       width: cfg.sourceRect.width, height: cfg.sourceRect.height)
                let candidates = content.windows.filter {
                    $0.windowLayer == 0 &&
                    $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier &&
                    (self.targetApp == nil || $0.owningApplication?.processID == self.targetApp?.processIdentifier)
                }
                let tol = SelectionView.windowEdgeTolerance
                guard let targetWindow = candidates.first(where: { windowCrop(selection: selection, window: $0.frame, edgeTolerance: tol) != nil }),
                      let crop = windowCrop(selection: selection, window: targetWindow.frame, edgeTolerance: tol) else {
                    let msg = "请在同一个目标窗口内部框选滚动正文"
                    self.setStatus(msg); self.showToast(msg, symbol: "macwindow.badge.plus")
                    self.show(); return
                }
                // 若前面未通过 AX/光标点解析出 targetApp，从命中的目标窗口回填所属应用。
                if self.targetApp == nil, let ownerPID = targetWindow.owningApplication?.processID {
                    self.targetApp = NSRunningApplication(processIdentifier: ownerPID)
                }
                // 记住本次合法选区，供「按上次选区再截一次 (⌘⇧R)」复用。
                self.lastSelectionRect = rect
                self.lastSelectionScreenID = id
                // Capture the window's own surface, not the composited desktop.
                // Overlapping HUD/preview windows cannot become part of the frame.
                self.captureCrop = crop
                self.captureWindowSize = targetWindow.frame.size
                cfg.sourceRect = .zero
                cfg.width = Int((targetWindow.frame.width * screen.backingScaleFactor).rounded())
                cfg.height = Int((targetWindow.frame.height * screen.backingScaleFactor).rounded())
                cfg.ignoreShadowsSingleWindow = true
                self.filter = SCContentFilter(desktopIndependentWindow: targetWindow)
                self.begin(automatic: runAutomatic)
            } catch {
                self.hideHUD()
                self.setStatus("无法采集屏幕：\(error.localizedDescription)。请检查屏幕录制权限；不会自动重新申请。")
                self.showPermissionGuide(.screenCapture)
                self.show()
            }
        }
    }

    func scrollDown(fraction: Double) {
        guard capturing, sessionAutomatic, config != nil else { return }
        let step = Int32(max(1, captureCrop.height * abs(fraction)))
        // A positioned wheel event targets the selected scroll pane without clicking links.
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: fraction > 0 ? -step : step, wheel2: 0, wheel3: 0)
        event?.location = scrollPoint
        event?.setIntegerValueField(.eventSourceUserData, value: Self.autoScrollTag)
        event?.post(tap: .cghidEventTap)
    }

    /// 自动滚动时第一下手动上滚就停止发送滚轮事件，即使两次采样间净位移仍向下。
    private func observeUpwardScroll() -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.capturing, self.sessionAutomatic,
                  event.scrollingDeltaY > 0,
                  event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.autoScrollTag,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == self.targetApp?.processIdentifier
            else { return }
            self.switchToManualDuringCapture()
        }
    }

    /// 在后台线程完成采样、双向匹配、周期尾剥离、浮层检测与跨屏锚点恢复，避免阻塞主线程。
    private func analyzeCaptureFrame(
        image: CGImage,
        preSampledData: [UInt8]?,
        allowAnchorRecovery: Bool
    ) async -> (data: [UInt8], analysis: StitchSession.FrameAnalysis?) {
        let reference = stitchSession.previousData
        let knownTopInset = stitchSession.topInset
        let knownBottomInset = stitchSession.bottomInset
        let anchorSnapshot = allowAnchorRecovery ? stitchSession.anchors.snapshot() : []
        let currentOffset = stitchSession.currentOffset
        return await Task.detached(priority: .userInitiated) {
            let data = preSampledData ?? pixels(image)
            guard let reference else {
                return (data, nil as StitchSession.FrameAnalysis?)
            }
            let analysis = StitchSession.analyze(
                reference: reference,
                data: data,
                height: image.height,
                wantReverse: true,
                topInset: knownTopInset,
                bottomInset: knownBottomInset,
                anchorSnapshot: anchorSnapshot,
                currentOffset: currentOffset,
                allowAnchorRecovery: allowAnchorRecovery
            )
            return (data, analysis)
        }.value
    }

    /// 读取包含新接缝的一段。若跳过整段，只等待其写盘结束，无需解码。
    private func applyCaptureFrame(
        _ analysis: StitchSession.FrameAnalysis, image: CGImage, data: [UInt8], overrideForward: Int?
    ) async -> StitchSession.StepOutcome {
        let count = analysis.rollbackDistance.map { stitcher.segmentsToReopen(reversing: $0) } ?? 0
        guard count <= sealTasks.count else { return .noMatch }
        var removed: [SealedSegment] = []
        for task in sealTasks.suffix(count) {
            guard let segment = await task.value else { return .noMatch }
            removed.append(segment)
        }
        var restored: CGImage?
        if let segment = removed.first {
            restored = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(segment.fileURL as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            guard restored?.height == segment.height else { return .noMatch }
        }
        let outcome = stitchSession.apply(analysis, image: image, data: data, allowRollback: true,
                                          overrideForward: overrideForward, restoring: restored)
        if case .rolledBack = outcome, count > 0 {
            sealTasks.removeLast(count)
            for segment in removed {
                sealedTotalHeight -= segment.height
                try? FileManager.default.removeItem(at: segment.fileURL)
            }
        }
        return outcome
    }

    /// 清理所有已封存的临时分段文件与后台写盘任务。
    func clearSealedSegments() {
        for task in sealTasks { task.cancel() }
        sealTasks.removeAll()
        sealedSegments.removeAll()
        sealedTotalHeight = 0
        currentSegmentIndex = 0
        if let dir = tempSegmentDir {
            try? FileManager.default.removeItem(at: dir)
            tempSegmentDir = nil
        }
    }

    private func updateCaptureProgress() {
        statusHeader?.title = statusMenuHeader()
        hudProgress.stringValue = hudProgressText()
        refreshThumbnail()
    }

    func hudProgressText() -> String {
        let sealed = sealedSegments.count + sealTasks.count
        if sealed > 0 {
            return "第 \(sealed + 1) 段 · \(overallTotalHeight) px"
        }
        return "已截取 \(totalHeight) px"
    }

    /// 即将超出单段上限（60,000px 或 1 亿像素）时，将当前已提交内容在留白行处封存落盘并释放内存，
    /// 返回 true 表示可以继续追加当前帧；仅在已达最大分段上限（10 段）或无法切分时返回 false。
    func trySealSegmentIfNeeded(nextShift: Int, width: Int) -> Bool {
        guard totalHeight + nextShift > App.maxSegmentHeight || (totalHeight + nextShift) * width > App.maxSegmentPixels else {
            return true
        }
        let sealedCount = sealedSegments.count + sealTasks.count
        if sealedCount + 1 >= App.maxSegmentCount {
            return false
        }
        guard let sealedParts = stitchSession.sealSegment() else {
            return false
        }
        let sealedH = sealedParts.reduce(0) { $0 + $1.height }
        let sealedW = sealedParts.first?.width ?? width
        sealedTotalHeight += sealedH
        cachedStitchedImage = nil

        let dir: URL
        if let existing = tempSegmentDir {
            dir = existing
        } else {
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("LongScreencap-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            tempSegmentDir = created
            dir = created
        }
        let partNo = sealedCount + 1
        let fileURL = dir.appendingPathComponent(String(format: "part_%02d.png", partNo))
        Log.write("sealing segment #\(partNo) \(sealedW)x\(sealedH) -> \(fileURL.lastPathComponent), carry=\(totalHeight)")
        let writeTask = Task.detached(priority: .utility) { () -> SealedSegment? in
            guard let img = stitchParts(sealedParts) else { return nil }
            guard encodePNG(img, to: fileURL) else { return nil }
            return SealedSegment(fileURL: fileURL, width: img.width, height: img.height)
        }
        sealTasks.append(writeTask)
        setStatus("已自动切入第 \(partNo + 1) 段（前 \(partNo) 段已落盘）")
        return true
    }

    private static func formatAutoStepLog(
        tier: String,
        outcome: String,
        metrics: StableSnapshotMetrics,
        stitchMs: Double,
        activeStepMs: Double?,
        padMs: Double
    ) -> String {
        let renderStr = metrics.renderMs.map { String(format: "%.1f", $0) } ?? "-"
        let postLastStr = metrics.postLastFrameWaitMs.map { String(format: "%.1f", $0) } ?? "-"
        let activeStr = activeStepMs.map { String(format: "%.1f", $0) } ?? "-"
        return String(
            format: "auto step tier=%@ out=%@ new=%d render=%@ms settle=%.1fms postLast=%@ms polls=%d stitch=%.1fms active=%@ms pad=%.1fms",
            tier, outcome, metrics.receivedNewFrame ? 1 : 0, renderStr, metrics.settleMs,
            postLastStr, metrics.pollAttempts, stitchMs, activeStr, padMs
        )
    }

    /// 每次截图只创建一个会话；所有退出路径最终释放采集流并恢复菜单。
    func begin(automatic useAutomatic: Bool? = nil) {
        pendingPermissionSelection = nil
        clearSealedSegments()
        stitchSession.reset(); cachedStitchedImage = nil
        segmentEdits.removeAll()
        captureSaveToken &+= 1
        deliveryState = .unexported
        deliveredSegments.removeAll()
        discardPending = false
        sessionAutomatic = useAutomatic ?? automatic
        let legacyPace = UserDefaults.standard.bool(forKey: AutoScrollPacer.legacyPaceDefaultsKey)
        phase = .capturing; stopReason = ""
        Log.write("begin mode=\(sessionAutomatic ? "auto" : "manual") fps=\(frameRate) fraction=\(scrollFraction) legacyPace=\(legacyPace) crop=\(captureCrop)")
        paceControl?.isEnabled = false
        buildStatusMenu()
        showHUD()
        targetApp?.activate(options: [])
        if shouldHoldStopHotkeys(
            capturing: capturing,
            targetPID: targetApp?.processIdentifier,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        ) {
            registerStopHotkeys()
        } else {
            unregisterStopHotkeys()
        }
        let session = CaptureSession()
        activeSession = session
        session.buffersFrames = !sessionAutomatic
        session.frameRate = frameRate
        session.cropInPoints = captureCrop
        session.windowSize = captureWindowSize
        task = Task {
            let wheelMonitor = sessionAutomatic ? observeUpwardScroll() : nil
            var captureFailedError: Error?
            do {
                guard let filter, let config else { throw NSError(domain: "LongScreenshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少截图区域"]) }
                try await session.start(filter: filter, configuration: config)
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: sessionAutomatic ? 200_000_000 : 30_000_000)
                var unchanged = 0, failures = 0, unstable = 0
                var pacer = AutoScrollPacer(scrollFraction: scrollFraction, legacyPace: legacyPace)
                var isPaused = false
                let startedNs = DispatchTime.now().uptimeNanoseconds
                while !Task.isCancelled && (capturing || (stopping && !sessionAutomatic)) {
                    if capturing, let targetApp, NSWorkspace.shared.frontmostApplication?.processIdentifier != targetApp.processIdentifier {
                        // 切走目标应用时注销停止热键，让 Esc 在前台应用里恢复正常功能；200ms 轮询实现切回即续。
                        unregisterStopHotkeys()
                        if !isPaused {
                            isPaused = true
                            pacer.scrollSentNs = nil
                            pacer.seqBeforeScroll = nil
                            pacer.recordNonForwardStep()
                            updateHUDModeAppearance(paused: true)
                            setStatus("已暂停 · 返回目标窗口继续")
                        }
                        try await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    if isPaused {
                        isPaused = false
                        updateHUDModeAppearance(paused: false)
                    }
                    if shouldHoldStopHotkeys(
                        capturing: capturing,
                        targetPID: targetApp?.processIdentifier,
                        frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                    ) {
                        registerStopHotkeys()
                    } else {
                        unregisterStopHotkeys()
                    }
                    // 自动模式的稳定快照已带采样像素与单调时钟指标；手动模式仍在 detached 里现算。
                    var sampledData: [UInt8]?
                    var snapshotMetrics: StableSnapshotMetrics?
                    let sampledImage: CGImage?
                    if sessionAutomatic {
                        let hit = try await session.stableSnapshot(after: pacer.seqBeforeScroll, scrollSentNs: pacer.scrollSentNs)
                        guard sessionAutomatic else { continue }
                        sampledImage = hit?.image; sampledData = hit?.data; snapshotMetrics = hit?.metrics
                    } else {
                        sampledImage = try session.nextSnapshot()
                    }
                    guard let image = sampledImage else {
                        if stopping { break }
                        if stitchSession.isEmpty && DispatchTime.now().uptimeNanoseconds &- startedNs > 12_000_000_000 {
                            stopReason = "采集已启动但未收到画面，已停止"; finish(); break
                        }
                        if sessionAutomatic {
                            unstable += 1
                            // 大面积动画会让稳定快照永远落空（每次约 1.2 秒）；
                            // 约 10 秒仍无稳定帧时与匹配失败一样临时转手动，不改写用户默认设置。
                            if unstable >= 8 {
                                unstable = 0
                                sessionAutomatic = false
                                session.buffersFrames = true
                                updateHUDModeAppearance(paused: false)
                                buildStatusMenu()
                                Log.write("no stable frame for ~10s; switched to manual for this session")
                                setStatus("画面持续变化，已临时转手动 · 请手动滚动 · Esc 保存")
                                continue
                            }
                            setStatus("等待滚动动画结束 · Esc 停止")
                        }
                        try await Task.sleep(nanoseconds: sessionAutomatic ? 200_000_000 : 10_000_000)
                        continue
                    }
                    unstable = 0
                    try Task.checkCancellation()
                    let wasRecovering = pacer.recovery.attempts > 0
                    let stitchStartNs = DispatchTime.now().uptimeNanoseconds
                    let (data, analysis) = await analyzeCaptureFrame(
                        image: image, preSampledData: sampledData, allowAnchorRecovery: !sessionAutomatic || wasRecovering
                    )
                    try Task.checkCancellation()
                    let outcome: StitchSession.StepOutcome
                    var usedPeriodicOverride = false
                    if let analysis {
                        // 同一次发轮继续取稳定帧，保留原始发轮时间，不刷新尾帧、不计触底、也不再发轮。
                        if sessionAutomatic, let snapshotMetrics,
                           snapshotMetrics.needsScrollRecheck(shift: analysis.peeledShift) {
                            continue
                        }
                        for (delta, before) in analysis.peelSteps {
                            Log.write("peeled repeated period \(delta): shift \(before) -> \(before - delta)")
                        }
                        var overrideForward: Int?
                        if sessionAutomatic, let f = analysis.forward, let r = analysis.reverse, f > 0, r > 0,
                           pacer.canResolvePeriodicForward(matched: f, reverse: r, viewportHeight: image.height) != nil {
                            overrideForward = f
                            usedPeriodicOverride = true
                        }
                        let planned = overrideForward ?? ((analysis.reverse ?? 0) == 0 ? analysis.peeledShift : nil)
                        if let shift = planned, shift > 0, !trySealSegmentIfNeeded(nextShift: shift, width: image.width) {
                            stopReason = "已达最大分段上限（\(App.maxSegmentCount) 段）自动结束"
                            finish(); break
                        }
                        if sessionAutomatic, !wasRecovering, let r = analysis.rollbackDistance, r < 12 {
                            // 自动触底微回弹不裁图。用户主动上滚时监听器已切换至手动。
                            pacer.recordNonForwardStep()
                            let microEndNs = DispatchTime.now().uptimeNanoseconds
                            if let metrics = snapshotMetrics {
                                let stitchMs = Double(microEndNs &- stitchStartNs) / 1_000_000.0
                                let activeMs = pacer.scrollSentNs.map { microEndNs >= $0 ? Double(microEndNs - $0) / 1_000_000.0 : 0 }
                                Log.write(Self.formatAutoStepLog(tier: pacer.tier.label, outcome: "microRev(\(r))", metrics: metrics, stitchMs: stitchMs, activeStepMs: activeMs, padMs: 0))
                            }
                            unchanged += 1
                            if unchanged >= (stitcher.partCount > 1 ? 5 : 6) {
                                stopReason = "已滚到底部，自动结束"
                                finish(); break
                            }
                            try await Task.sleep(nanoseconds: 220_000_000)
                            continue
                        }
                        if sessionAutomatic, analysis.rollbackDistance != nil, !wasRecovering {
                            switchToManualDuringCapture()
                        }
                        outcome = await applyCaptureFrame(analysis, image: image, data: data,
                                                          overrideForward: overrideForward)
                    } else {
                        stitchSession.start(with: image, data: data)
                        outcome = .started
                    }
                    let stitchEndNs = DispatchTime.now().uptimeNanoseconds
                    let stitchMs = Double(stitchEndNs &- stitchStartNs) / 1_000_000.0
                    let activeStepMs = pacer.scrollSentNs.map { stitchEndNs >= $0 ? Double(stitchEndNs - $0) / 1_000_000.0 : 0 }
                    var outcomeTag = "other"

                    switch outcome {
                    case .started:
                        outcomeTag = "started"
                        Log.write("first frame \(image.width)x\(image.height)")
                    case .appended(let d, let top, let bottom):
                        outcomeTag = "append(\(d))"
                        Log.write("append d=\(d) top=\(top) overlay=\(bottom) total=\(overallTotalHeight)")
                        if sessionAutomatic {
                            pacer.calibrateAfterForwardStep(
                                shift: d, viewportHeight: image.height,
                                topInset: stitcher.topInset, bottomInset: stitcher.bottomInset,
                                topOverlay: top, bottomOverlay: bottom,
                                userFraction: scrollFraction, wasRecovering: wasRecovering,
                                receivedNewFrame: snapshotMetrics?.receivedNewFrame ?? true,
                                unambiguousForward: !usedPeriodicOverride,
                                activeStepMs: activeStepMs,
                                pollAttempts: snapshotMetrics?.pollAttempts
                            )
                        }
                        unchanged = 0
                    case .rolledBack(let applied, _, let viaAnchor):
                        outcomeTag = "rewind(\(applied))"
                        Log.write("rewind r=\(applied) viaAnchor=\(viaAnchor) total=\(overallTotalHeight)")
                        unchanged = 0
                        if sessionAutomatic { pacer.slowDownForRecovery(capMaxTier: !wasRecovering) }
                    case .aboveStart:
                        failures = 0
                        updateCaptureBorderWarning(nil)
                        setStatus("已回到起点 · 下滚继续 · Esc 完成")
                        if sessionAutomatic {
                            pacer.recordNonForwardStep()
                            switchToManualDuringCapture()
                        }
                        continue
                    case .refreshedTail:
                        outcomeTag = "unchanged"
                        cachedStitchedImage = nil
                        if sessionAutomatic { pacer.recordNonForwardStep() }
                        unchanged = wasRecovering ? 0 : unchanged + 1
                        if sessionAutomatic && unchanged >= (stitcher.partCount > 1 ? 5 : 6) {
                            if let metrics = snapshotMetrics {
                                Log.write(Self.formatAutoStepLog(tier: pacer.tier.label, outcome: outcomeTag, metrics: metrics, stitchMs: stitchMs, activeStepMs: activeStepMs, padMs: 0))
                            }
                            stopReason = stitcher.partCount > 1 ? "已滚到底部，自动结束" : "区域未发生滚动，请确认选中的是可滚动内容"
                            finish(); break
                        }
                    case .periodicConflict, .noMatch:
                        failures += 1
                        if failures <= 3 || failures % 20 == 0 {
                            Log.write("match failed #\(failures) height=\(totalHeight) reason=\(outcome)")
                        }
                        if !sessionAutomatic {
                            if case .periodicConflict = outcome {
                                updateCaptureBorderWarning("近似周期重复 · 已暂停防重")
                                setStatus("内容近似周期重复，已暂停防重 · 请继续滚动")
                            } else if failures >= 4 {
                                updateCaptureBorderWarning("重叠不足 · 请回到上次位置")
                                setStatus("画面重叠不足 · 请回到预览末尾再继续")
                            }
                            continue
                        }
                        pacer.recordNonForwardStep()
                        if let metrics = snapshotMetrics {
                            Log.write(Self.formatAutoStepLog(tier: pacer.tier.label, outcome: "\(outcome)", metrics: metrics, stitchMs: stitchMs, activeStepMs: activeStepMs, padMs: 0))
                        }
                        if failures >= 2 {
                            if let backStep = pacer.nextBacktrackStep() {
                                // 单次失配事件仅在首次回退时逐级收紧 maxTier，避免同一次重试连降两级。
                                pacer.slowDownForRecovery(capMaxTier: pacer.recovery.attempts == 1)
                                updateCaptureBorderWarning("自动回退重试中…")
                                setStatus("自动回退重试 · Esc 完成")
                                let dispatch = session.markScrollDispatch()
                                pacer.seqBeforeScroll = dispatch.seq
                                pacer.scrollSentNs = dispatch.sentNs
                                scrollDown(fraction: -backStep)
                                failures = 0
                                try await Task.sleep(nanoseconds: 600_000_000)
                            } else {
                                switchToManualDuringCapture()
                                updateCaptureBorderWarning("已转手动 · 向上稍退恢复重叠")
                                setStatus("已临时转手动 · 向上稍退恢复重叠 · Esc 完成")
                            }
                        } else {
                            setStatus("等待画面稳定 · Esc 完成")
                            try await Task.sleep(nanoseconds: 180_000_000)
                        }
                        continue
                    }

                    failures = 0
                    updateCaptureBorderWarning(nil)
                    pacer.recovery.recovered()
                    cachedStitchedImage = nil
                    updateCaptureProgress()
                    setStatus(sessionAutomatic ? "自动滚动中 · 上滚转手动 · Esc 完成" : "下滚继续 · 上滚缩短 · Esc 完成")
                    guard sessionAutomatic else { continue }
                    let padNs = pacer.remainingIntervalNs()
                    if let metrics = snapshotMetrics {
                        Log.write(Self.formatAutoStepLog(
                            tier: pacer.tier.label, outcome: outcomeTag, metrics: metrics,
                            stitchMs: stitchMs, activeStepMs: activeStepMs,
                            padMs: Double(padNs) / 1_000_000.0
                        ))
                    }
                    if padNs > 0 { try await Task.sleep(nanoseconds: padNs) }
                    guard sessionAutomatic else { continue }
                    let dispatch = session.markScrollDispatch()
                    pacer.seqBeforeScroll = dispatch.seq
                    pacer.scrollSentNs = dispatch.sentNs
                    let step = pacer.nextStepFraction()
                    pacer.lastSentFraction = step
                    scrollDown(fraction: step)
                    try await Task.sleep(nanoseconds: pacer.postScrollDelayNs(unchanged: unchanged))
                }
            } catch is CancellationError {
                // Always release the capture session, including cancellation during startup.
            } catch {
                captureFailedError = error
                Log.write("capture error: \((error as NSError).domain)/\((error as NSError).code) \(error.localizedDescription)")
                stopReason = "截取失败（不会自动重试）：\((error as NSError).domain) / \((error as NSError).code) · \(error.localizedDescription)"; finish()
            }
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            // stopCapture 挂起时不能让 stopping 永久卡住：在非结构化任务中停止，3 秒超时后立刻放行清理。
            session.clearBuffersAndStopReceiving()
            let stoppedInTime = await awaitWithTimeout(timeoutNs: 3_000_000_000) {
                await session.stop()
            }
            if !stoppedInTime {
                Log.write("capture session stop timed out after 3s; proceeding with cleanup")
            }
            self.activeSession = nil
            self.filter = nil
            // 等待所有后台分段写盘完成，确保预览和批量保存拿到完整分段列表。
            let pendingSeals = sealTasks
            sealTasks.removeAll()
            for t in pendingSeals {
                if let seg = await t.value {
                    sealedSegments.append(seg)
                }
            }
            // 重新以实际成功落盘的分段为准计算已封存总高。
            sealedTotalHeight = sealedSegments.reduce(0) { $0 + $1.height }
            phase = .idle
            Log.write("capture ended reason=\"\(stopReason)\" segments=\(segmentCount) height=\(overallTotalHeight)")
            task = nil
            paceControl?.isEnabled = automatic
            hideHUD()
            buildStatusMenu()
            if discardPending {
                discardPending = false
                clearResult()
                show()
                setStatus("已放弃当前截图。")
                return
            }
            show()
            if hasCapture {
                // 后台预先合成当前（最后）分段，避免 100M 像素级长图阻塞主线程弹出预览。
                let partsSnapshot = stitcher.allParts()
                let heightSnapshot = totalHeight
                if cachedStitchedImage == nil, !partsSnapshot.isEmpty, heightSnapshot > 0 {
                    let stitched = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                        stitchParts(partsSnapshot)
                    }.value
                    if hasCapture && totalHeight == heightSnapshot {
                        cachedStitchedImage = stitched
                    }
                }
                currentSegmentIndex = 0
                showPreview()
            } else if let err = captureFailedError {
                if isScreenCapturePermissionError(err) || !CGPreflightScreenCaptureAccess() {
                    showPermissionGuide(.screenCapture)
                } else {
                    let msg = stopReason.isEmpty ? "采集失败：\(err.localizedDescription)" : stopReason
                    showToast(msg, symbol: "exclamationmark.triangle", duration: 4.0)
                }
            } else if !stopReason.isEmpty && stopReason != "已手动停止" && stopReason != "已按快捷键停止" {
                showToast(stopReason, symbol: "exclamationmark.triangle", duration: 3.5)
            }
        }
    }

    @objc func finish() {
        guard capturing else { return }
        if stopReason.isEmpty { stopReason = "已手动停止" }
        setStatus(stopReason)
        stopCapture()
    }
}
