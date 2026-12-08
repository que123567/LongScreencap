import Cocoa

// 菜单、持久化设置和单色图标。
extension App {
    @objc func changeDistance() {
        guard automatic && !capturing && !selecting && !stopping else { return }
        let percent = (distanceSlider.doubleValue / 5).rounded() * 5
        distanceSlider.doubleValue = percent
        scrollFraction = percent / 100
        UserDefaults.standard.set(percent, forKey:"scrollDistancePercent")
        distanceLabel.stringValue = "每次滚动距离：选区高度的 \(Int(percent))%"
    }

    @objc func changeMode(_ sender: NSMenuItem) {
        guard !capturing && !selecting && !stopping else { return }
        automatic = sender.tag == 0
        distanceSlider?.isEnabled = automatic && !capturing && !stopping
        UserDefaults.standard.set(!automatic,forKey:"manualScrolling")
        setStatus(automatic ? "自动滚动：匹配后继续，Esc 结束。" : "手动滚动：请向下滚动，每次保留重叠；停顿不会结束，Esc 保存。")
        buildStatusMenu()
    }

    @objc func changeFrameRate(_ sender: NSMenuItem) {
        guard !capturing && !selecting && !stopping, [30,60,90,120].contains(sender.tag) else { return }
        frameRate = sender.tag
        UserDefaults.standard.set(frameRate,forKey:"captureFrameRate")
        setStatus("采集频率：每秒 \(frameRate) 帧，下一次截图生效。")
        buildStatusMenu()
    }

    @objc func openAccessibilitySettings() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openScreenCaptureSettings() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // 截取中或已有未保存结果时，退出前弹确认；两个 quit 菜单项都经此代理。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let title: String, detail: String
        if capturing || stopping {
            title = "正在截取长截图"; detail = "退出将丢弃当前进度，确定退出？"
        } else if hasCapture {
            title = "截图尚未保存"; detail = "退出将丢弃已截取的图片，确定退出？"
        } else {
            return .terminateNow
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle:"退出")
        alert.addButton(withTitle:"取消")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // Share status between the menu, tooltip and capture HUD.
    func setStatus(_ text: String) {
        statusText = text
        statusInfo?.title = String(text.prefix(28))
        statusInfo?.toolTip = text
        hudStatus?.stringValue = text
        item.button?.toolTip = "LongScreencap · " + text
    }

    func statusMenuHeader() -> String {
        if capturing { return "截取中 · \(totalHeight) px · Esc/⌘⇧X 停止" }
        if hasCapture { return "已截取 \(totalHeight) px · 未保存" }
        return "LongScreencap"
    }

    /// 重建时创建新控件，避免旧菜单销毁时移走复用控件，留下空白。
    // The status item carries a menu instead of an action, so clicking it never
    // stops the capture by accident. Rebuild it whenever the state changes.
    func buildStatusMenu() {
        let menu = NSMenu(); menu.autoenablesItems = false
        let header = NSMenuItem(title:statusMenuHeader(),action:nil,keyEquivalent:"")
        header.isEnabled = false; statusHeader = header; menu.addItem(header)
        func action(_ title: String, _ selector: Selector, enabled: Bool = true) {
            let entry = NSMenuItem(title:title,action:selector,keyEquivalent:"")
            entry.target = self; entry.isEnabled = enabled
            if selector == #selector(selectArea) { entry.keyEquivalent = "9"; entry.keyEquivalentModifierMask = [.command,.shift] }
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        if capturing {
            action("停止并预览…", #selector(finish))
            action("放弃截图", #selector(discard))
        } else if hasCapture {
            action("查看截图…", #selector(showPreview), enabled:!stopping)
            action("保存 PNG…", #selector(save), enabled:!stopping)
            action("放弃截图", #selector(discard), enabled:!stopping)
        } else {
            action("框选区域并开始", #selector(selectArea), enabled:!selecting && !stopping)
        }
        let editable = !capturing && !selecting && !stopping
        menu.addItem(.separator())
        for (tag,title) in ["自动滚动","手动滚动"].enumerated() {
            let entry = NSMenuItem(title:title,action:#selector(changeMode(_:)),keyEquivalent:"")
            entry.target = self; entry.tag = tag; entry.isEnabled = editable
            entry.state = (automatic == (tag == 0)) ? .on : .off; menu.addItem(entry)
        }
        if automatic {
            // Fresh custom controls on every rebuild: old menu items must not detach reused views.
            distanceView = NSView(frame:NSRect(x:0,y:0,width:280,height:48))
            distanceLabel = NSTextField(labelWithString:"每次滚动距离：选区高度的 \(Int(scrollFraction*100))%")
            distanceLabel.frame = NSRect(x:18,y:27,width:248,height:18)
            distanceView.addSubview(distanceLabel)
            distanceSlider = NSSlider(value:scrollFraction*100,minValue:25,maxValue:85,target:self,action:#selector(changeDistance))
            distanceSlider.frame = NSRect(x:18,y:4,width:244,height:22)
            distanceSlider.numberOfTickMarks = 13; distanceSlider.allowsTickMarkValuesOnly = true
            distanceSlider.isContinuous = true; distanceSlider.isEnabled = editable
            distanceSlider.setAccessibilityLabel("每次滚动距离百分比")
            distanceView.addSubview(distanceSlider)
            let distance = NSMenuItem(); distance.view = distanceView; menu.addItem(distance)
        }
        let rate = NSMenuItem(title:"采集帧率 · \(frameRate) 帧/秒",action:nil,keyEquivalent:"")
        let choices = NSMenu(); choices.autoenablesItems = false
        for fps in [30,60,90,120] {
            let entry = NSMenuItem(title:"\(fps) 帧/秒",action:#selector(changeFrameRate(_:)),keyEquivalent:"")
            entry.target = self; entry.tag = fps; entry.isEnabled = editable
            entry.state = frameRate == fps ? .on : .off; choices.addItem(entry)
        }
        rate.submenu = choices; menu.addItem(rate)
        // 权限直达：只打开系统设置对应面板，绝不主动请求授权。
        if automatic && !AXIsProcessTrusted() {
            action("需要辅助功能权限 · 打开系统设置…", #selector(openAccessibilitySettings))
        }
        if !CGPreflightScreenCaptureAccess() {
            action("需要屏幕录制权限 · 打开系统设置…", #selector(openScreenCaptureSettings))
        }
        menu.addItem(.separator())
        let info = NSMenuItem(title:String(statusText.prefix(28)),action:nil,keyEquivalent:"")
        info.isEnabled = false; info.toolTip = statusText; statusInfo = info; menu.addItem(info)
        let hint = NSMenuItem(title:"框选正文，避开固定栏 · Esc 结束",action:nil,keyEquivalent:"")
        hint.isEnabled = false; menu.addItem(hint)
        menu.addItem(.separator())
        let quit = NSMenuItem(title:"退出 LongScreencap",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        quit.target = NSApp; menu.addItem(quit)
        item.menu = menu
    }

    func menuBarIcon() -> NSImage {
        let image = NSImage(size:NSSize(width:18,height:18),flipped:false) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath(); path.lineWidth = 1.6; path.lineCapStyle = .round; path.lineJoinStyle = .round
            for points in [[NSPoint(x:6,y:16),NSPoint(x:2,y:16),NSPoint(x:2,y:12)],
                           [NSPoint(x:12,y:16),NSPoint(x:16,y:16),NSPoint(x:16,y:12)],
                           [NSPoint(x:2,y:6),NSPoint(x:2,y:2),NSPoint(x:6,y:2)],
                           [NSPoint(x:16,y:6),NSPoint(x:16,y:2),NSPoint(x:12,y:2)],
                           [NSPoint(x:9,y:13),NSPoint(x:9,y:5)],
                           [NSPoint(x:6,y:8),NSPoint(x:9,y:5),NSPoint(x:12,y:8)]] {
                path.move(to:points[0]); for point in points.dropFirst() { path.line(to:point) }
            }
            path.stroke(); return true
        }
        image.isTemplate = true; return image
    }
}
