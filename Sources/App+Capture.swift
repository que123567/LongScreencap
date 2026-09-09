import Cocoa
import ScreenCaptureKit
import Carbon

// 框选、自动/手动滚动和截图生命周期。
extension App {
    /// 仅设置请求标记，由循环在两帧之间撤销，避免干扰正在进行的拼接。
    // Remove the last appended strip, restore the previous frame's pixels and
    // scroll the target back so capture can continue from a known overlap.
    @objc func undoLastFrame() {
        guard capturing, parts.count > 1, !pixelHistory.isEmpty else { return }
        undoPending = true
    }

    @objc func discard() {
        guard capturing || !parts.isEmpty else { return }
        discardPending = true
        if capturing { stopCapture() } else { clearResult(); setStatus("已放弃当前截图。"); show() }
    }

    /// 取消工作任务后仍保持 stopping，直到异步流停止，避免启动新会话时重入。
    func stopCapture() {
        if let escapeHotKey { UnregisterEventHotKey(escapeHotKey); self.escapeHotKey = nil }
        capturing = false; stopping = true; task?.cancel()
        item.button?.title = ""
        buildStatusMenu()
    }

    @objc func selectArea() {
        guard !capturing && !selecting && !stopping else { return }
        if !parts.isEmpty { showPreview(); return }
        guard !automatic || AXIsProcessTrusted() else {
            setStatus("自动滚动尚不可用：系统对当前进程的辅助功能检查返回未允许。请检查系统设置中的应用路径；这里不会再次弹出授权申请。")
            return
        }
        selecting = true
        for screen in NSScreen.screens { showRegionSelector(screen) }
    }

    /// 将屏幕坐标换算成窗口内逻辑点；采集完整窗口后再按整数像素裁剪。
    func showRegionSelector(_ screen: NSScreen) {
        let overlay = SelectionWindow(contentRect:screen.frame, styleMask:.borderless, backing:.buffered, defer:false)
        overlay.level = .screenSaver; overlay.isOpaque = false; overlay.backgroundColor = .clear
        let view = SelectionView(frame:NSRect(origin:.zero,size:screen.frame.size)); overlay.contentView = view
        view.done = { [weak self] rect in
            guard let self else { return }
            self.overlays.forEach { $0.orderOut(nil) }; self.overlays.removeAll(); self.selecting = false
            guard let rect else { self.show(); return }
            self.selecting = true
            self.captureScreenFrame = screen.frame
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = CGRect(x:rect.minX,y:screen.frame.height-rect.maxY,width:rect.width,height:rect.height)
            cfg.width = Int(rect.width * screen.backingScaleFactor); cfg.height = Int(rect.height * screen.backingScaleFactor); cfg.showsCursor = false
            self.config = cfg
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
            let bounds = CGDisplayBounds(id)
            self.scrollPoint = CGPoint(x:bounds.minX+rect.midX,y:bounds.minY+screen.frame.height-rect.midY)
            Task { @MainActor in
            defer { self.selecting = false; self.buildStatusMenu() }
            try? await Task.sleep(nanoseconds:200_000_000)
            var element: AXUIElement?
            var pid: pid_t = 0
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(self.scrollPoint.x), Float(self.scrollPoint.y), &element) == .success, let element {
                AXUIElementGetPid(element, &pid)
            }
            self.targetApp = pid > 0 && pid != ProcessInfo.processInfo.processIdentifier ? NSRunningApplication(processIdentifier:pid) : nil
            guard !self.automatic || self.targetApp != nil else {
                self.setStatus("无法确定滚动目标，请框选其他应用的内容区域。"); self.show(); return
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
                guard content.displays.contains(where: { $0.displayID == id }) else {
                    self.hideHUD(); self.setStatus("所选屏幕已断开，请重新框选。"); self.show(); return
                }
                if self.targetApp == nil {
                    let selected = content.windows.first { $0.windowLayer == 0 && $0.frame.contains(self.scrollPoint) && $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier }
                    self.targetApp = selected?.owningApplication.flatMap { NSRunningApplication(processIdentifier:$0.processID) }
                }
                let selection = CGRect(x: bounds.minX + cfg.sourceRect.minX,
                                       y: bounds.minY + cfg.sourceRect.minY,
                                       width: cfg.sourceRect.width, height: cfg.sourceRect.height)
                let candidates = content.windows.filter {
                    $0.windowLayer == 0 &&
                    $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier &&
                    (self.targetApp == nil || $0.owningApplication?.processID == self.targetApp?.processIdentifier)
                }
                guard let targetWindow = candidates.first(where: { windowCrop(selection:selection,window:$0.frame) != nil }),
                      let crop = windowCrop(selection:selection,window:targetWindow.frame) else {
                    self.setStatus("请在同一个目标窗口内部框选滚动正文。")
                    self.show(); return
                }
                // Capture the window's own surface, not the composited desktop.
                // Overlapping HUD/preview windows cannot become part of the frame.
                self.captureCrop = crop
                self.captureWindowSize = targetWindow.frame.size
                cfg.sourceRect = .zero
                cfg.width = Int((targetWindow.frame.width * screen.backingScaleFactor).rounded())
                cfg.height = Int((targetWindow.frame.height * screen.backingScaleFactor).rounded())
                cfg.ignoreShadowsSingleWindow = true
                self.filter = SCContentFilter(desktopIndependentWindow:targetWindow)
                self.begin()
            } catch {
                self.hideHUD()
                self.setStatus("无法采集屏幕：\(error.localizedDescription)。请检查屏幕录制权限；不会自动重新申请。")
                self.show()
            }
            }
        }
        overlays.append(overlay); NSApp.activate(ignoringOtherApps:true)
        overlay.makeKeyAndOrderFront(nil); overlay.makeFirstResponder(view)
    }

    func scrollDown(fraction: Double = 0.60) {
        guard capturing, automatic, config != nil else { return }
        let step = Int32(max(1, captureCrop.height * abs(fraction)))
        // A positioned wheel event targets the selected scroll pane without clicking links.
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: fraction > 0 ? -step : step, wheel2: 0, wheel3: 0)
        event?.location = scrollPoint
        event?.post(tap: .cghidEventTap)
    }

    /// 每次截图只创建一个会话；所有退出路径最终释放采集流并恢复菜单。
    func begin() {
        parts = []; previous = nil; totalHeight = 0; pixelHistory = []
        discardPending = false; undoPending = false
        capturing = true; stopReason = ""
        distanceSlider?.isEnabled = false
        item.button?.title = ""
        buildStatusMenu()
        showHUD()
        RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature:0x4C534352,id:2), GetApplicationEventTarget(), 0, &escapeHotKey)
        targetApp?.activate(options: [])
        let session = CaptureSession()
        session.buffersFrames = !automatic
        session.frameRate = frameRate
        session.cropInPoints = captureCrop
        session.windowSize = captureWindowSize
        task = Task {
            do {
                guard let filter, let config else { throw NSError(domain: "LongScreenshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少截图区域"]) }
                try await session.start(filter: filter, configuration: config)
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds:automatic ? 800_000_000 : 30_000_000)
                var unchanged = 0, failures = 0
                var recovery = ScrollRecovery(fraction:scrollFraction)
                let started = Date()
                while !Task.isCancelled && capturing {
                    // Undo is requested from the HUD (same MainActor) and
                    // executed here at a safe point between iterations.
                    if undoPending {
                        undoPending = false
                        if parts.count > 1, let restored = pixelHistory.popLast(), let removed = parts.last {
                            let d = removed.height
                            parts.removeLast()
                            previous = restored
                            session.resetPending()
                            totalHeight -= d
                            unchanged = 0; failures = 0
                            scrollDown(fraction: -Double(d) / Double(captureCrop.height))
                            hudProgress.stringValue = "已截取 \(totalHeight) px"
                            lastThumb = nil
                            refreshThumbnail()
                            lastThumb = Date()
                        }
                        continue
                    }
                    if let targetApp, NSWorkspace.shared.frontmostApplication?.processIdentifier != targetApp.processIdentifier {
                        setStatus("已暂停 · 返回目标继续")
                        try await Task.sleep(nanoseconds:900_000_000)
                        continue
                    }
                    let sampled = automatic ? try await session.stableSnapshot() : try session.nextSnapshot()
                    guard let image = sampled else {
                        if previous == nil && Date().timeIntervalSince(started) > 12 {
                            stopReason = "采集已启动但未收到画面，已停止"; finish(); break
                        }
                        if automatic { setStatus("等待滚动动画结束 · Esc") }
                        try await Task.sleep(nanoseconds:automatic ? 200_000_000 : 20_000_000)
                        continue
                    }
                    try Task.checkCancellation()
                    let reference = previous
                    let (data, matched) = await Task.detached(priority: .userInitiated) {
                        let data = pixels(image)
                        return (data, reference.flatMap { displacement($0,data,height:image.height) })
                    }.value
                    try Task.checkCancellation()
                    if let previous {
                        guard let d = matched else {
                            failures += 1
                            setStatus("等待画面稳定 · ⌘⇧X")
                            if automatic && failures >= 2, let fraction = recovery.backtrackFraction() {
                                setStatus("自动回退重试 · Esc")
                                scrollDown(fraction:-fraction)
                                failures = 0
                                try await Task.sleep(nanoseconds:600_000_000)
                            } else {
                                if automatic && recovery.attempts >= 3 {
                                    automatic = false
                                    session.buffersFrames = true
                                    session.resetPending()
                                    setStatus("已转手动 · 向上稍退恢复 · Esc 保存")
                                } else if !automatic && failures >= 4 {
                                    setStatus("画面重叠不足 · 请向上回滚到预览末尾，再向下继续 · Esc 结束")
                                }
                                try await Task.sleep(nanoseconds:automatic ? 400_000_000 : 1_000_000)
                            }
                            continue
                        }
                        failures = 0
                        let wasRecovering = recovery.attempts > 0
                        recovery.recovered()
                        if d > 0 {
                            unchanged = 0
                            if totalHeight + d > 60000 || (totalHeight+d)*image.width > 100_000_000 {
                                setStatus("已到图片尺寸上限，暂停滚动，请按 Esc 保存。")
                                try await Task.sleep(nanoseconds:900_000_000)
                                continue
                            }
                            guard appendFrame(image,shift:d,parts:&parts) else {
                                setStatus("拼接等待 · Esc 保存")
                                try await Task.sleep(nanoseconds:900_000_000)
                                continue
                            }
                            pixelHistory.append(previous)
                            if pixelHistory.count > 10 { pixelHistory.removeFirst() }
                            totalHeight = parts.reduce(0) { $0+$1.height }; self.previous = data
                        } else {
                            unchanged = wasRecovering ? 0 : unchanged+1
                            if automatic && unchanged >= 8 {
                                stopReason = parts.count > 1 ? "连续滚动后画面不再变化，已自动结束" : "区域未发生滚动，已保存当前画面；请确认选中的是可滚动内容"
                                finish(); break
                            }
                        }
                    } else {
                        parts = [image]; totalHeight = image.height; previous = data
                    }
                    item.button?.title = ""
                    statusHeader?.title = statusMenuHeader()
                    hudProgress.stringValue = "已截取 \(totalHeight) px · \(automatic ? "自动" : "手动")滚动"
                    setStatus("\(automatic ? "自动" : "手动")滚动 · 已截取 \(totalHeight) 像素高度")
                    if lastThumb == nil || Date().timeIntervalSince(lastThumb!) > 0.6 {
                        lastThumb = Date(); refreshThumbnail()
                    }
                    scrollDown(fraction:recovery.fraction)
                    // Keep a longer bottom-probe delay so lazy loading is not mistaken for the end.
                    try await Task.sleep(nanoseconds:automatic ? (unchanged > 0 ? 900_000_000 : 350_000_000) : 1_000_000)
                }
            } catch is CancellationError {
                // Always release the capture session, including cancellation during startup.
            } catch {
                stopReason = "截取失败（不会自动重试）：\((error as NSError).domain) / \((error as NSError).code) · \(error.localizedDescription)"; finish()
            }
            await session.stop()
            self.filter = nil
            stopping = false
            task = nil
            distanceSlider?.isEnabled = automatic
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
            if !parts.isEmpty {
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
