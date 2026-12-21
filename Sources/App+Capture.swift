import Cocoa
import ScreenCaptureKit
import Carbon

// 框选、自动/手动滚动和截图生命周期。
extension App {
    private static let autoScrollTag: Int64 = 0x4C534352
    @objc func discard() {
        guard capturing || hasCapture else { return }
        discardPending = true
        if capturing { stopCapture() } else { clearResult(); setStatus("已放弃当前截图。"); show() }
    }

    /// 停止接收新帧后保持 stopping，直到队列清空、异步流停止。
    func stopCapture() {
        unregisterStopHotkeys()
        phase = .stopping
        if !sessionAutomatic, previous != nil, !discardPending {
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

    /// 预览窗或菜单栏触发“重截 / 开始新截图”时，若存在 >3000px 未保存长图，先给轻量确认防误丢。
    @objc func startNewCaptureWithConfirmation() {
        guard !capturing && !selecting && !stopping else { return }
        if hasUnsavedCapture && overallTotalHeight > 3000 {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "当前截图尚未保存"
            let segDesc = segmentCount > 1 ? "共 \(segmentCount) 段、" : ""
            alert.informativeText = "重新框选将替换已截取的 \(segDesc)\(overallTotalHeight) px 截图，确定继续？"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "放弃并重截")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        startNewCapture()
    }

    @objc func repeatLastCapture() {
        guard !capturing && !selecting && !stopping else { return }
        guard let lastRect = lastSelectionRect, let screenID = lastSelectionScreenID else {
            showToast("暂无上次选区记录，请先框选一次", symbol: "crop")
            selectArea()
            return
        }
        if hasUnsavedCapture {
            if previewWindow?.isVisible == true { showPreview(); return }
            if overallTotalHeight > 3000 {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "当前截图尚未保存"
                alert.informativeText = "按上次选区重截将替换未保存的 \(overallTotalHeight) px 截图，确定继续？"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "继续重截")
                alert.addButton(withTitle: "先看预览")
                if alert.runModal() != .alertFirstButtonReturn {
                    showPreview()
                    return
                }
            }
            clearResult()
        } else if hasCapture {
            clearResult()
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
        if hasUnsavedCapture {
            // 有未保存截图时先切回预览，避免关窗后再按 ⌘⇧9 静默覆盖。
            showPreview()
            return
        }
        if hasCapture {
            clearResult()
        }
        guard !automatic || AXIsProcessTrusted() else {
            setStatus("自动滚动需要辅助功能权限，请在系统设置中开启或切为手动滚动")
            showPermissionGuide(.accessibility)
            return
        }
        phase = .selecting
        for screen in NSScreen.screens { showRegionSelector(screen) }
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
    func showRegionSelector(_ screen: NSScreen) {
        let overlay = SelectionWindow(contentRect:screen.frame, styleMask:.borderless, backing:.buffered, defer:false)
        overlay.level = .screenSaver; overlay.isOpaque = false; overlay.backgroundColor = .clear
        let view = SelectionView(frame:NSRect(origin:.zero,size:screen.frame.size))
        view.windowGuides = visibleWindowGuides(for: screen)
        view.initialAutomatic = automatic
        view.onModeChanged = { [weak self] isAuto in
            guard let self else { return }
            self.automatic = isAuto
            UserDefaults.standard.set(!isAuto, forKey: "manualScrolling")
            self.buildStatusMenu()
        }
        overlay.contentView = view
        view.done = { [weak self] rect in
            guard let self else { return }
            self.overlays.forEach { $0.orderOut(nil) }; self.overlays.removeAll(); self.phase = .idle
            guard let rect else { self.show(); return }
            // 用户在框选浮动条里切回自动模式时再次确认辅助功能权限
            if self.automatic && !AXIsProcessTrusted() {
                self.showPermissionGuide(.accessibility)
                self.show()
                return
            }
            self.phase = .selecting
            self.startCapture(on: screen, localRect: rect)
        }
        overlays.append(overlay); NSApp.activate(ignoringOtherApps:true)
        overlay.makeKeyAndOrderFront(nil); overlay.makeFirstResponder(view)
    }

    private func startCapture(on screen: NSScreen, localRect rect: NSRect) {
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
            guard !self.automatic || self.targetApp != nil else {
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
                guard let targetWindow = candidates.first(where: { windowCrop(selection: selection, window: $0.frame) != nil }),
                      let crop = windowCrop(selection: selection, window: targetWindow.frame) else {
                    let msg = "请在同一个目标窗口内部框选滚动正文"
                    self.setStatus(msg); self.showToast(msg, symbol: "macwindow.badge.plus")
                    self.show(); return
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
                self.begin()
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

    /// 跨越切缝时只读回相邻一段。解码或裁剪失败时保留原来的分段与匹配基准。
    private func rewindCapture(to image: CGImage, data: [UInt8], shift: Int) async -> Bool {
        var restored: CGImage?
        var segmentURL: URL?
        if stitcher.needsPreviousSegment(reversing: shift) {
            guard let segment = await sealTasks.last?.value else { return false }
            restored = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(segment.fileURL as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            guard restored?.height == segment.height else { return false }
            segmentURL = segment.fileURL
        }
        guard stitcher.rewind(to: image, shift: shift, restoring: restored),
              let tail = stitcher.tailImage else { return false }
        if let restored, let segmentURL {
            sealTasks.removeLast()
            sealedTotalHeight -= restored.height
            try? FileManager.default.removeItem(at: segmentURL)
        }
        totalHeight = stitcher.totalHeight
        cachedStitchedImage = nil
        previous = tail === image ? data : pixels(tail)
        Log.write("rewind r=\(shift) total=\(overallTotalHeight)")
        return true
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
        guard let sealedParts = stitcher.sealSegment() else {
            return false
        }
        let sealedH = sealedParts.reduce(0) { $0 + $1.height }
        let sealedW = sealedParts.first?.width ?? width
        sealedTotalHeight += sealedH
        totalHeight = stitcher.totalHeight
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

    /// 每次截图只创建一个会话；所有退出路径最终释放采集流并恢复菜单。
    func begin() {
        clearSealedSegments()
        stitcher.reset(); cachedStitchedImage = nil; previous = nil; totalHeight = 0
        lastCaptureSaved = false
        discardPending = false
        sessionAutomatic = automatic
        phase = .capturing; stopReason = ""
        Log.write("begin mode=\(sessionAutomatic ? "auto" : "manual") fps=\(frameRate) fraction=\(scrollFraction) crop=\(captureCrop)")
        paceControl?.isEnabled = false
        buildStatusMenu()
        showHUD()
        registerStopHotkeys()
        targetApp?.activate(options: [])
        let session = CaptureSession()
        activeSession = session
        session.buffersFrames = !sessionAutomatic
        session.frameRate = frameRate
        session.cropInPoints = captureCrop
        session.windowSize = captureWindowSize
        task = Task {
            let wheelMonitor = sessionAutomatic ? observeUpwardScroll() : nil
            do {
                guard let filter, let config else { throw NSError(domain: "LongScreenshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少截图区域"]) }
                try await session.start(filter: filter, configuration: config)
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: sessionAutomatic ? 200_000_000 : 30_000_000)
                var unchanged = 0, failures = 0, unstable = 0
                var recovery = ScrollRecovery(fraction: scrollFraction)
                // 首步探测：当用户把步长拉到 >60% 时，先用 60% 试滚一屏测出目标 App 的真实滚轮倍率，
                // 避免 1.3x–1.6x 滚轮放大或底部固定栏导致第一脚就滚穿重叠区。
                var lastSentFraction: Double?
                var calibratedGain = false
                var measuredGain = 1.0
                var stableSteps = 0
                var accelLocked = false
                // 双向自适应自动滚动节奏：默认 180ms 间隔 + 80ms 滚后等待；偶发回退临时退回 300ms，
                // 连续稳定 4 步自动恢复高速并温和回升步长；仅在实测滚轮加速过冲时锁定 300ms。
                var minAutoScrollInterval: TimeInterval = 0.18
                var postScrollWaitNs: UInt64 = 80_000_000
                var seqBeforeScroll: UInt64?
                var lastScrollTime: Date?
                var isPaused = false
                let started = Date()
                while !Task.isCancelled && (capturing || (stopping && !sessionAutomatic)) {
                    if capturing, let targetApp, NSWorkspace.shared.frontmostApplication?.processIdentifier != targetApp.processIdentifier {
                        // 切走目标应用时注销停止热键，让 Esc 在前台应用里恢复正常功能；200ms 轮询实现切回即续。
                        unregisterStopHotkeys()
                        if !isPaused {
                            isPaused = true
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
                    if capturing { registerStopHotkeys() }
                    // 自动模式的稳定快照已带采样像素；手动模式仍在 detached 里现算。
                    var sampledData: [UInt8]?
                    let sampledImage: CGImage?
                    if sessionAutomatic {
                        let hit = try await session.stableSnapshot(after: seqBeforeScroll)
                        guard sessionAutomatic else { continue }
                        sampledImage = hit?.image; sampledData = hit?.data
                    } else {
                        sampledImage = try session.nextSnapshot()
                    }
                    guard let image = sampledImage else {
                        if stopping { break }
                        if previous == nil && Date().timeIntervalSince(started) > 12 {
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
                        try await Task.sleep(nanoseconds: sessionAutomatic ? 200_000_000 : 20_000_000)
                        continue
                    }
                    unstable = 0
                    try Task.checkCancellation()
                    let reference = previous
                    // 自动模式也检查反向位移，作为滚轮监听未收到事件时的兜底。
                    // 位移匹配、周期尾剥离与顶/底部浮层检测全部在后台线程一次性完成，避免阻塞主线程。
                    let knownTopInset = stitcher.topInset
                    let knownBottomInset = stitcher.bottomInset
                    let (data, matched, reverse, peeledShift, peelSteps, detectedOverlay, detectedTopOverlay) = await Task.detached(priority: .userInitiated) {
                        let data = sampledData ?? pixels(image)
                        guard let reference else {
                            return (data, nil as Int?, nil as Int?, nil as Int?, [(Int, Int)](), 0, 0)
                        }
                        let pair = displacementPair(reference, data, height: image.height, wantReverse: true, topInset: knownTopInset, bottomInset: knownBottomInset)
                        var effective = pair.forward
                        var steps: [(Int, Int)] = []
                        let hasReverseConflict = (pair.reverse ?? 0) > 0
                        // 分散的唯一行已确认精确距离时，不能再按末尾的局部周期削短它。
                        if !pair.confirmedByRows, !hasReverseConflict, let m = effective, m >= 12 {
                            var d = m, peels = 0
                            while peels < 3 {
                                let delta = repeatedTailLength(data, reference, height: image.height, shift: d)
                                if delta == 0 { break }
                                steps.append((delta, d))
                                d -= delta
                                peels += 1
                                if d < 1 { break }
                            }
                            effective = d >= 1 ? d : nil
                        }
                        let overlay: Int
                        let topOverlay: Int
                        if !hasReverseConflict, let d = effective, d > 0 {
                            overlay = detectBottomOverlay(reference, data, height: image.height, shift: d)
                            topOverlay = detectTopOverlay(reference, data, height: image.height, shift: d)
                        } else {
                            overlay = 0
                            topOverlay = 0
                        }
                        return (data, pair.forward, pair.reverse, effective, steps, overlay, topOverlay)
                    }.value
                    try Task.checkCancellation()
                    if previous != nil {
                        // 正反向同时匹配说明内容近似周期重复，追加有重复风险：
                        // 手动模式暂停并说明；自动模式按匹配失败走既有恢复。
                        var effective = peeledShift
                        if let r = reverse, r > 0 {
                            // 程序为恢复重叠主动发出的反向滚动、触底微回弹仍走自动恢复。
                            if matched == nil, !sessionAutomatic || (recovery.attempts == 0 && r >= 12) {
                                if sessionAutomatic { switchToManualDuringCapture() }
                                guard await rewindCapture(to: image, data: data, shift: r) else {
                                    updateCaptureBorderWarning("回滚失败 · 已保留原图")
                                    setStatus("无法回滚到该位置 · 已保留原图")
                                    continue
                                }
                                failures = 0
                                unchanged = 0
                                recovery.recovered()
                                updateCaptureBorderWarning(nil)
                                updateCaptureProgress()
                                setStatus(overallTotalHeight == image.height ? "已回到起点 · 下滚继续" : "已回退 · 下滚继续 · Esc 完成")
                                continue
                            }
                            if matched != nil {
                                if sessionAutomatic {
                                    // 自动模式先验消歧：已校准倍率且正向精准命中刚发出的预期步长、
                                    // 同时反向位移大于正向（反向重叠更窄）时，优先采信正向，避免误报周期冲突。
                                    var resolvedByExpected = false
                                    if calibratedGain, let sent = lastSentFraction, sent > 0.05 {
                                        let expected = Int((Double(image.height) * sent * measuredGain).rounded())
                                        let tol = max(24, expected / 8)
                                        if abs(matched! - expected) <= tol && r > matched! {
                                            resolvedByExpected = true
                                            effective = matched!
                                            Log.write("resolved periodic conflict via expected shift: forward=\(matched!) expected=\(expected) reverse=\(r)")
                                        }
                                    }
                                    if !resolvedByExpected {
                                        Log.write("ambiguous periodic content: forward=\(matched!) reverse=\(r); treating as failure")
                                        effective = nil
                                    }
                                } else {
                                    failures = 0
                                    updateCaptureBorderWarning("近似周期重复 · 已暂停防重")
                                    setStatus("内容近似周期重复，已暂停防重 · 请继续滚动")
                                    continue
                                }
                            }
                        }
                        for (delta, beforeD) in peelSteps {
                            Log.write("peeled repeated period \(delta): shift \(beforeD) -> \(beforeD - delta) at height=\(totalHeight)")
                        }
                        guard let d = effective else {
                            failures += 1
                            // 手动模式 1ms 一帧，失败会连续刷屏；节流防止 1MB 日志被截断。
                            if failures <= 3 || failures % 20 == 0 {
                                Log.write("match failed #\(failures) height=\(totalHeight)")
                            }
                            setStatus("等待画面稳定 · Esc 完成")
                            // 自动模式下若检测到画面已落在 previous 上方（例如撞底误回退或回退过头），
                            // 绝不继续向上越退越远，而是向前补滚回到 previous 对齐位置；
                            // 但极小反向位移（< 12px）通常是触底微回弹或底部局部动效，应按静止走探底收官，避免耗尽配额强行转手动。
                            if sessionAutomatic, matched == nil, let r = reverse, r > 0 {
                                if r < 12 {
                                    failures = 0
                                    unchanged += 1
                                    let bottomLimit = stitcher.partCount > 1 ? 5 : 6
                                    Log.write("ignored micro reverse r=\(r) at height=\(totalHeight) (unchanged=\(unchanged)/\(bottomLimit))")
                                    if unchanged >= bottomLimit {
                                        stopReason = stitcher.partCount > 1 ? "已滚到底部，自动结束" : "区域未发生滚动，请确认选中的是可滚动内容"
                                        finish(); break
                                    }
                                    try await Task.sleep(nanoseconds: 220_000_000)
                                    continue
                                }
                                if recovery.backtrackFraction() != nil {
                                    stableSteps = 0
                                    minAutoScrollInterval = 0.30
                                    postScrollWaitNs = 160_000_000
                                    let forwardStep = min(0.45, max(0.05, Double(r) / Double(image.height)))
                                    Log.write(String(format: "auto reverse detected r=%d height=%d; realigning forward fraction=%.2f", r, totalHeight, forwardStep))
                                    updateCaptureBorderWarning("正在重新对齐…")
                                    setStatus("正在重新对齐 · Esc 完成")
                                    scrollDown(fraction: forwardStep)
                                    failures = 0
                                    try await Task.sleep(nanoseconds: 500_000_000)
                                    continue
                                }
                            }
                            if sessionAutomatic && failures >= 2, let fraction = recovery.backtrackFraction() {
                                // 偶发回退临时退回保守节奏，连续稳定后自动恢复。
                                stableSteps = 0
                                minAutoScrollInterval = 0.30
                                postScrollWaitNs = 160_000_000
                                updateCaptureBorderWarning("自动回退重试中…")
                                setStatus("自动回退重试 · Esc 完成")
                                // 第 2/3 次回退适度加大步幅，防止高倍率 App 滚穿 >110% 时 14% 小步拉不回重叠区。
                                let backStep = recovery.attempts == 1 ? fraction : min(0.35, fraction * 2.0)
                                scrollDown(fraction: -backStep)
                                failures = 0
                                try await Task.sleep(nanoseconds: 600_000_000)
                            } else {
                                if sessionAutomatic && recovery.attempts >= 3 {
                                    sessionAutomatic = false
                                    session.buffersFrames = true
                                    updateHUDModeAppearance(paused: false)
                                    updateCaptureBorderWarning("已转手动 · 向上稍退恢复重叠")
                                    buildStatusMenu()
                                    Log.write("match failed after 3 backtracks; switched to manual for this session")
                                    setStatus("已临时转手动 · 向上稍退恢复重叠 · Esc 完成")
                                } else if !sessionAutomatic && failures >= 4 {
                                    updateCaptureBorderWarning("重叠不足 · 请回到上次位置")
                                    setStatus("画面重叠不足 · 请回到预览末尾再继续")
                                }
                                let retryWaitNs: UInt64 = sessionAutomatic ? (failures == 1 ? 180_000_000 : 400_000_000) : 1_000_000
                                try await Task.sleep(nanoseconds: retryWaitNs)
                            }
                            continue
                        }
                        failures = 0
                        updateCaptureBorderWarning(nil)
                        let wasRecovering = recovery.attempts > 0
                        recovery.recovered()
                        if d > 0 {
                            unchanged = 0
                            if !trySealSegmentIfNeeded(nextShift: d, width: image.width) {
                                // 已达最大分段上限（10 段），直接收官进预览。
                                stopReason = "已达最大分段上限（\(App.maxSegmentCount) 段）自动结束"
                                Log.write("max segment cap at segments=\(activeSegmentCount) height=\(overallTotalHeight) + \(d)")
                                finish(); break
                            }
                            let overlay = detectedOverlay
                            let topOverlay = detectedTopOverlay
                            // 双向自适应滚轮校准：仅用干净正向步测倍率，过冲则收紧并锁 300ms，连续稳定则恢复高速并温和回升步长。
                            if sessionAutomatic, let sent = lastSentFraction, sent > 0.05 {
                                if wasRecovering {
                                    stableSteps = 0
                                } else {
                                    let actualRatio = Double(d) / Double(image.height)
                                    let effectiveTop = max(stitcher.topInset, topOverlay)
                                    let effectiveBottom = max(stitcher.bottomInset, max(overlay, min(image.height / 4, 160)))
                                    let usableRatio = Double(max(120, image.height - effectiveTop - effectiveBottom)) / Double(image.height)
                                    let safeCeiling = min(0.75, max(0.35, usableRatio - 0.12))
                                    if !calibratedGain {
                                        calibratedGain = true
                                        measuredGain = max(0.5, actualRatio / sent)
                                        let desired = min(scrollFraction, safeCeiling * 0.88)
                                        let adjusted = min(scrollFraction, max(0.20, desired / measuredGain))
                                        recovery.fraction = adjusted
                                        Log.write(String(format: "calibrated scroll gain=%.2f actual=%.2f -> fraction=%.2f", measuredGain, actualRatio, adjusted))
                                    } else if actualRatio > safeCeiling {
                                        // 实测位移超出安全上限，说明触发了滚轮加速，锁定 300ms 间隔并收紧步长。
                                        stableSteps = 0
                                        accelLocked = true
                                        minAutoScrollInterval = 0.30
                                        postScrollWaitNs = 140_000_000
                                        measuredGain = max(measuredGain, actualRatio / sent)
                                        let tighten = max(0.20, recovery.fraction * (safeCeiling * 0.88 / actualRatio))
                                        recovery.fraction = tighten
                                        Log.write(String(format: "tightened scroll actual=%.2f > safe=%.2f -> fraction=%.2f (locked 300ms)", actualRatio, safeCeiling, tighten))
                                    } else {
                                        stableSteps += 1
                                        let restoreThreshold = accelLocked ? 4 : 2
                                        if stableSteps >= restoreThreshold {
                                            if !accelLocked && minAutoScrollInterval > 0.18 {
                                                minAutoScrollInterval = 0.18
                                                postScrollWaitNs = 80_000_000
                                                Log.write("auto pace restored: interval=0.18s wait=80ms")
                                            }
                                            let targetFrac = min(scrollFraction, max(0.20, (safeCeiling * 0.85) / measuredGain))
                                            let rampFactor = accelLocked ? 1.18 : 1.25
                                            if actualRatio < safeCeiling * 0.72 && recovery.fraction + 0.02 < targetFrac {
                                                let nextFrac = min(targetFrac, recovery.fraction * rampFactor)
                                                recovery.fraction = nextFrac
                                                Log.write(String(format: "ramped scroll fraction -> %.2f (actual=%.2f safe=%.2f)", nextFrac, actualRatio, safeCeiling))
                                            }
                                            stableSteps = 0
                                        }
                                    }
                                }
                            }
                            guard stitcher.append(image, shift: d, detectedBottomInset: overlay, detectedTopInset: topOverlay) else {
                                setStatus("拼接等待 · Esc 保存")
                                continue
                            }
                            totalHeight = stitcher.totalHeight; cachedStitchedImage = nil; self.previous = data
                            Log.write("append d=\(d) top=\(topOverlay) overlay=\(overlay) total=\(totalHeight)")
                        } else {
                            if stitcher.tailImage !== image, stitcher.refreshTail(image) {
                                cachedStitchedImage = nil
                            }
                            unchanged = wasRecovering ? 0 : unchanged + 1
                            let bottomLimit = stitcher.partCount > 1 ? 5 : 6
                            if sessionAutomatic && unchanged >= bottomLimit {
                                stopReason = stitcher.partCount > 1 ? "已滚到底部，自动结束" : "区域未发生滚动，请确认选中的是可滚动内容"
                                finish(); break
                            }
                        }
                    } else {
                        stitcher.start(with: image); totalHeight = stitcher.totalHeight; cachedStitchedImage = nil; previous = data
                        Log.write("first frame \(image.width)x\(image.height)")
                    }
                    updateCaptureProgress()
                    setStatus(sessionAutomatic ? "自动滚动中 · 上滚转手动 · Esc 完成" : "下滚继续 · 上滚缩短 · Esc 完成")
                    guard sessionAutomatic else { continue }
                    // 等待期间可能收到用户上滚，发送前再检查一次。
                    if let last = lastScrollTime {
                        let elapsed = Date().timeIntervalSince(last)
                        if elapsed < minAutoScrollInterval {
                            try await Task.sleep(nanoseconds: UInt64((minAutoScrollInterval - elapsed) * 1_000_000_000))
                        }
                    }
                    guard sessionAutomatic else { continue }
                    seqBeforeScroll = session.currentFrameSequence()
                    lastScrollTime = Date()
                    // 首步用 ≤45% 试探，避免高倍率 App 第一脚就滚穿触发 2 秒回退；校准后立刻放大到安全上限。
                    let stepToSend = (!calibratedGain && recovery.fraction > 0.45) ? 0.45 : recovery.fraction
                    lastSentFraction = stepToSend
                    scrollDown(fraction: stepToSend)
                    // 探底采用阶梯退避（180→280→400→500ms），既能接住网页懒加载，又把到底收尾从 ~5.6s 缩至 ~2.1s。
                    let autoDelayNs: UInt64
                    if unchanged > 0 {
                        let ladder: [UInt64] = [180_000_000, 280_000_000, 400_000_000, 500_000_000]
                        autoDelayNs = ladder[min(unchanged - 1, ladder.count - 1)]
                    } else {
                        autoDelayNs = postScrollWaitNs
                    }
                    try await Task.sleep(nanoseconds: autoDelayNs)
                }
            } catch is CancellationError {
                // Always release the capture session, including cancellation during startup.
            } catch {
                Log.write("capture error: \((error as NSError).domain)/\((error as NSError).code) \(error.localizedDescription)")
                stopReason = "截取失败（不会自动重试）：\((error as NSError).domain) / \((error as NSError).code) · \(error.localizedDescription)"; finish()
            }
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            // stopCapture 挂起时不能让 stopping 永久卡住；3 秒超时后强制走清理。
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await session.stop() }
                group.addTask { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                await group.next()
                group.cancelAll()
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
