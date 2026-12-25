import Cocoa

/// 随系统深浅色外观自动刷新描边的毛玻璃容器，避免浅色模式下白色描边几乎不可见。
final class AdaptiveEffectView: NSVisualEffectView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAdaptiveBorder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAdaptiveBorder()
    }

    func updateAdaptiveBorder() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.18)
            : NSColor.black.withAlphaComponent(0.14)).cgColor
    }
}

/// 菜单内嵌轻底分组卡片：随系统深浅色自动刷新背景与描边，明确参数从属关系。
private final class MenuCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        updateAppearanceColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.07)
            : NSColor.black.withAlphaComponent(0.045)).cgColor
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.11)
            : NSColor.black.withAlphaComponent(0.07)).cgColor
    }
}

enum PermissionGuideKind {
    case accessibility
    case screenCapture
}

private struct ScrollPacePreset {
    let title: String
    let percent: Int
    let hint: String
}

private let scrollPacePresets: [ScrollPacePreset] = [
    ScrollPacePreset(title: "稳妥", percent: 25, hint: "步长 25% · 复杂网页 / 动态聊天防错位"),
    ScrollPacePreset(title: "标准", percent: 50, hint: "步长 50% · 日常网页与长文档推荐"),
    ScrollPacePreset(title: "快速", percent: 85, hint: "步长 85% · 纯静态长文章更快扫完")
]

// 菜单、持久化设置、单色图标、可交互 Toast 与权限引导卡片。
extension App: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === item?.menu else { return }
        menu.item(withTag: 9001)?.isHidden = !(automatic && !AXIsProcessTrusted())
        menu.item(withTag: 9002)?.isHidden = CGPreflightScreenCaptureAccess()
    }
    private var currentScrollPaceIndex: Int {
        if scrollFraction <= 0.375 { return 0 }
        if scrollFraction <= 0.675 { return 1 }
        return 2
    }

    @objc func changeScrollPace(_ sender: NSSegmentedControl) {
        guard automatic && !capturing && !selecting && !stopping else { return }
        let idx = min(max(0, sender.selectedSegment), scrollPacePresets.count - 1)
        let preset = scrollPacePresets[idx]
        scrollFraction = Double(preset.percent) / 100.0
        UserDefaults.standard.set(Double(preset.percent), forKey: "scrollDistancePercent")
        paceValueLabel?.stringValue = "\(preset.title) · \(preset.percent)%"
        paceHintLabel?.stringValue = preset.hint
    }

    @objc func changeMode(_ sender: NSMenuItem) {
        guard !capturing && !selecting && !stopping else { return }
        automatic = sender.tag == 0
        paceControl?.isEnabled = automatic && !capturing && !stopping
        UserDefaults.standard.set(!automatic, forKey: "manualScrolling")
        setStatus(automatic ? "自动滚动：匹配后继续，Esc 结束。" : "手动滚动：请向下滚动，每次保留重叠；停顿不会结束，Esc 保存。")
        buildStatusMenu()
    }

    @objc func changeFrameRate(_ sender: NSMenuItem) {
        guard !capturing && !selecting && !stopping, [30, 60, 90, 120].contains(sender.tag) else { return }
        frameRate = sender.tag
        UserDefaults.standard.set(frameRate, forKey: "captureFrameRate")
        setStatus("采集频率：每秒 \(frameRate) 帧，下一次截图生效。")
        buildStatusMenu()
    }

    @objc func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openScreenCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func dismissPermissionGuide() {
        permissionPanel?.orderOut(nil)
        permissionPanel = nil
    }

    @objc func permissionGuideOpenAccessibility() {
        dismissPermissionGuide()
        openAccessibilitySettings()
    }

    @objc func permissionGuideOpenScreenCapture() {
        dismissPermissionGuide()
        openScreenCaptureSettings()
    }

    @objc func permissionGuideUseManual() {
        dismissPermissionGuide()
        guard !capturing && !selecting && !stopping else { return }
        if let pending = pendingPermissionSelection {
            pendingPermissionSelection = nil
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == pending.screenID
            }) {
                showToast("已改用手动滚动，沿用刚才选区开始截图", symbol: "hand.draw")
                phase = .selecting
                startCapture(on: screen, localRect: pending.localRect, automatic: false)
                return
            }
        }
        automatic = false
        UserDefaults.standard.set(true, forKey: "manualScrolling")
        buildStatusMenu()
        showToast("已切换为手动滚动，框选后请手动向下滚动", symbol: "hand.draw")
        selectArea()
    }

    /// 权限缺失时弹出可交互的轻量原生引导卡片，替代不可点击的 Toast 死胡同。
    func showPermissionGuide(_ kind: PermissionGuideKind) {
        dismissPermissionGuide()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let width: CGFloat = 400
        let height: CGFloat = 148
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        let effect = AdaptiveEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.updateAdaptiveBorder()
        panel.contentView = effect

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
            root.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            root.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),
        ])

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        let iconWrap = NSView()
        iconWrap.wantsLayer = true
        iconWrap.layer?.cornerRadius = 8
        iconWrap.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16).cgColor
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconWrap.widthAnchor.constraint(equalToConstant: 32),
            iconWrap.heightAnchor.constraint(equalToConstant: 32),
        ])
        if let sym = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "权限提示") {
            let iv = NSImageView(image: sym)
            iv.contentTintColor = .systemOrange
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconWrap.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: iconWrap.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: iconWrap.centerYAnchor),
            ])
        }

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4

        let titleStr = kind == .accessibility ? "自动滚动需要“辅助功能”权限" : "采集画面需要“屏幕录制”权限"
        let descStr = kind == .accessibility
            ? "开启后即可自动翻页并拼接。如不想开启，也可直接切为「手动滚动」立即开始（无需此权限）。"
            : "请在系统设置中勾选 LongScreencap 后重新开始截取。应用不录音、不联网。"

        let titleField = NSTextField(labelWithString: titleStr)
        titleField.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleField.textColor = .labelColor

        let descField = NSTextField(wrappingLabelWithString: descStr)
        descField.font = .systemFont(ofSize: 11.5)
        descField.textColor = .secondaryLabelColor
        descField.preferredMaxLayoutWidth = width - 76

        textStack.addArrangedSubview(titleField)
        textStack.addArrangedSubview(descField)

        header.addArrangedSubview(iconWrap)
        header.addArrangedSubview(textStack)
        root.addArrangedSubview(header)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        btnRow.addArrangedSubview(spacer)

        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(dismissPermissionGuide))
        cancelBtn.bezelStyle = .rounded
        btnRow.addArrangedSubview(cancelBtn)

        if kind == .accessibility {
            let manualBtn = NSButton(title: "改用手动开始", target: self, action: #selector(permissionGuideUseManual))
            manualBtn.bezelStyle = .rounded
            btnRow.addArrangedSubview(manualBtn)
        }

        let openAction = kind == .accessibility ? #selector(permissionGuideOpenAccessibility) : #selector(permissionGuideOpenScreenCapture)
        let openBtn = NSButton(title: "打开系统设置…", target: self, action: openAction)
        openBtn.bezelStyle = .rounded
        openBtn.bezelColor = .controlAccentColor
        btnRow.addArrangedSubview(openBtn)

        root.addArrangedSubview(btnRow)
        btnRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        effect.layoutSubtreeIfNeeded()
        let fitH = max(136, effect.fittingSize.height)
        let origin = NSPoint(x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.maxY - fitH - 44)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: fitH)), display: true)
        panel.orderFrontRegardless()
        permissionPanel = panel
    }

    // 截取中或已有未导出结果时，退出前弹确认；已保存或已复制/拖出的结果不再打扰。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let title: String, detail: String
        if capturing || stopping {
            title = "正在截取长截图"; detail = "退出将丢弃当前进度，确定退出？"
        } else if hasUnsavedCapture {
            title = "截图尚未导出或保存"
            if segmentCount > 1 && !deliveredSegments.isEmpty {
                detail = "共 \(segmentCount) 段截图仅导出了 \(deliveredSegments.count) 段，退出将丢弃其余分段，确定退出？"
            } else {
                detail = "退出将丢弃已截取的图片，确定退出？"
            }
        } else {
            return .terminateNow
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    private func menuStatusAttributed(_ text: String) -> NSAttributedString {
        let clipped = text.count > 34 ? String(text.prefix(33)) + "…" : text
        return NSAttributedString(string: clipped, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
    }

    // Share status between the menu, tooltip and capture HUD.
    func setStatus(_ text: String) {
        statusText = text
        statusInfo?.attributedTitle = menuStatusAttributed(text)
        statusInfo?.toolTip = text
        hudStatus?.stringValue = text
        item.button?.toolTip = "LongScreencap · " + text
    }

    func statusMenuHeader() -> String {
        if capturing {
            if activeSegmentCount > 1 { return "截取中 · 第 \(activeSegmentCount) 段 · \(overallTotalHeight) px" }
            return "截取中 · \(totalHeight) px · Esc 完成"
        }
        if hasCapture {
            let suffix: String
            switch deliveryState {
            case .saved:
                suffix = "已保存"
            case .delivered:
                suffix = "已导出"
            case .unexported:
                if segmentCount > 1 && !deliveredSegments.isEmpty {
                    suffix = "已导出 \(deliveredSegments.count)/\(segmentCount) 段"
                } else {
                    suffix = "待导出"
                }
            }
            if segmentCount > 1 { return "已截取 \(segmentCount) 段 · 总高 \(overallTotalHeight) px · \(suffix)" }
            return "已截取 \(totalHeight) px · \(suffix)"
        }
        return "LongScreencap"
    }

    private func symbolImage(_ name: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    @objc private func triggerToastAction() {
        let handler = toastActionHandler
        toastActionHandler = nil
        toastTask?.cancel()
        toastWindow?.orderOut(nil)
        toastWindow = nil
        handler?()
    }

    /// 轻量级非激活浮动提示条；提供 actionTitle 时可点击执行快捷动作（如「在 Finder 中显示」）。
    func showToast(_ message: String, symbol: String? = nil, duration: TimeInterval = 2.6, actionTitle: String? = nil, onAction: (() -> Void)? = nil) {
        toastTask?.cancel()
        toastWindow?.orderOut(nil)
        toastActionHandler = onAction
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let panel = HUDWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 42), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = (actionTitle == nil)
        panel.hasShadow = true

        let effect = AdaptiveEffectView(frame: panel.contentView!.bounds)
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 18
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.8
        effect.updateAdaptiveBorder()
        panel.contentView = effect

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 15),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -15),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -8),
        ])

        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.contentTintColor = .labelColor
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            stack.addArrangedSubview(iv)
        }
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        stack.addArrangedSubview(label)

        if let actionTitle {
            let btn = NSButton(title: actionTitle, target: self, action: #selector(triggerToastAction))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.bezelColor = .controlAccentColor
            stack.addArrangedSubview(btn)
        }

        effect.layoutSubtreeIfNeeded()
        let fit = effect.fittingSize
        let w = min(screen.visibleFrame.width - 60, max(160, fit.width))
        let h = max(36, fit.height)
        let origin = NSPoint(x: screen.visibleFrame.midX - w / 2, y: screen.visibleFrame.maxY - h - 32)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: w, height: h)), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        toastWindow = panel

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1
        }
        let stay = actionTitle == nil ? duration : max(duration, 4.2)
        toastTask = Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(nanoseconds: UInt64(stay * 1_000_000_000))
            guard !Task.isCancelled, let panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    panel.orderOut(nil)
                    if self?.toastWindow === panel {
                        self?.toastWindow = nil
                        self?.toastActionHandler = nil
                    }
                }
            })
        }
    }

    /// 重建时创建新控件，避免旧菜单销毁时移走复用控件，留下空白。
    func buildStatusMenu() {
        updateMenuBarIconState()
        let menu = NSMenu(); menu.autoenablesItems = false; menu.delegate = self
        let header = NSMenuItem.sectionHeader(title: statusMenuHeader())
        statusHeader = header; menu.addItem(header)

        func action(_ title: String, _ selector: Selector, symbol: String? = nil, key: String = "", mods: NSEvent.ModifierFlags = [], enabled: Bool = true) {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            if !key.isEmpty { entry.keyEquivalentModifierMask = mods }
            entry.target = self; entry.isEnabled = enabled
            if let symbol { entry.image = symbolImage(symbol) }
            menu.addItem(entry)
        }

        if capturing {
            action("完成并预览…", #selector(finish), symbol: "checkmark.circle")
            if sessionAutomatic {
                action("切换为手动滚动", #selector(switchToManualDuringCapture), symbol: "hand.draw")
            }
            action("放弃截图", #selector(discard), symbol: "trash")
        } else if hasCapture {
            action("查看预览…", #selector(showPreview), symbol: "eye", enabled: !stopping)
            action("复制图片", #selector(copyToClipboard), symbol: "doc.on.clipboard", key: "c", mods: [.command], enabled: !stopping)
            action("保存 \(exportFormat.shortLabel)…", #selector(save), symbol: "square.and.arrow.down", key: "s", mods: [.command], enabled: !stopping)
            menu.addItem(.separator())
            action("开始新截图", #selector(startNewCaptureWithConfirmation), symbol: "crop", key: "9", mods: [.command, .shift], enabled: !stopping)
            if lastSelectionRect != nil {
                action("按上次选区再截一次", #selector(repeatLastCapture), symbol: "arrow.clockwise", key: "r", mods: [.command, .shift], enabled: !stopping)
            }
            action("放弃截图", #selector(discardWithConfirmation), symbol: "trash", enabled: !stopping)
        } else {
            action("框选区域并开始", #selector(selectArea), symbol: "crop", key: "9", mods: [.command, .shift], enabled: !selecting && !stopping)
            if lastSelectionRect != nil {
                action("按上次选区再截一次", #selector(repeatLastCapture), symbol: "arrow.clockwise", key: "r", mods: [.command, .shift], enabled: !selecting && !stopping)
            }
        }

        let editable = !capturing && !selecting && !stopping
        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "滚动方式"))

        paceContainerView = nil
        paceControl = nil
        paceValueLabel = nil
        paceHintLabel = nil

        let autoItem = NSMenuItem(title: "自动滚动", action: #selector(changeMode(_:)), keyEquivalent: "")
        autoItem.target = self; autoItem.tag = 0; autoItem.isEnabled = editable
        autoItem.image = symbolImage("arrow.down.circle")
        autoItem.state = automatic ? .on : .off
        menu.addItem(autoItem)

        if automatic {
            let preset = scrollPacePresets[currentScrollPaceIndex]
            let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 274, height: 76))
            wrapper.autoresizingMask = [.width]

            let card = MenuCardView(frame: .zero)
            card.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(card)

            let titleField = NSTextField(labelWithString: "滚动节奏")
            titleField.font = .systemFont(ofSize: 11, weight: .medium)
            titleField.textColor = .secondaryLabelColor
            titleField.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(titleField)

            let valueField = NSTextField(labelWithString: "\(preset.title) · \(preset.percent)%")
            valueField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            valueField.textColor = .labelColor
            valueField.alignment = .right
            valueField.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(valueField)

            let seg = NSSegmentedControl(labels: scrollPacePresets.map(\.title), trackingMode: .selectOne, target: self, action: #selector(changeScrollPace(_:)))
            seg.controlSize = .small
            seg.segmentStyle = .rounded
            seg.segmentDistribution = .fillEqually
            seg.selectedSegment = currentScrollPaceIndex
            seg.isEnabled = editable
            seg.setAccessibilityLabel("自动滚动节奏档位")
            seg.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(seg)

            let hintField = NSTextField(labelWithString: preset.hint)
            hintField.font = .systemFont(ofSize: 10.5)
            hintField.textColor = .secondaryLabelColor
            hintField.lineBreakMode = .byTruncatingTail
            hintField.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(hintField)

            NSLayoutConstraint.activate([
                card.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 26),
                card.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -14),
                card.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 2),
                card.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -4),

                titleField.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9),
                titleField.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
                valueField.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -9),
                valueField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

                seg.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
                seg.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
                seg.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 5),

                hintField.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9),
                hintField.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -9),
                hintField.topAnchor.constraint(equalTo: seg.bottomAnchor, constant: 4),
            ])

            paceContainerView = wrapper
            paceControl = seg
            paceValueLabel = valueField
            paceHintLabel = hintField

            let paceItem = NSMenuItem()
            paceItem.view = wrapper
            menu.addItem(paceItem)
        }

        let manualItem = NSMenuItem(title: "手动滚动", action: #selector(changeMode(_:)), keyEquivalent: "")
        manualItem.target = self; manualItem.tag = 1; manualItem.isEnabled = editable
        manualItem.image = symbolImage("hand.draw")
        manualItem.state = !automatic ? .on : .off
        menu.addItem(manualItem)

        if !automatic {
            let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 274, height: 48))
            wrapper.autoresizingMask = [.width]

            let card = MenuCardView(frame: .zero)
            card.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(card)

            let hintField = NSTextField(wrappingLabelWithString: "框选后用滚轮或触控板慢慢下滑，适合飞书、Notion 等特殊容器。")
            hintField.font = .systemFont(ofSize: 10.5)
            hintField.textColor = .secondaryLabelColor
            hintField.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(hintField)

            NSLayoutConstraint.activate([
                card.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 26),
                card.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -14),
                card.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 2),
                card.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -4),
                hintField.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9),
                hintField.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -9),
                hintField.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
                hintField.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
            ])

            paceContainerView = wrapper
            let manualHintItem = NSMenuItem()
            manualHintItem.view = wrapper
            menu.addItem(manualHintItem)
        }

        menu.addItem(.separator())

        let fmtItem = NSMenuItem(title: "保存格式 · \(exportFormat.menuLabel)", action: nil, keyEquivalent: "")
        fmtItem.image = symbolImage("photo")
        let fmtMenu = NSMenu(); fmtMenu.autoenablesItems = false
        for (tag, spec) in [
            (0, (ExportFormat.jpeg, "JPEG（高清小体积 · 推荐分享）")),
            (1, (ExportFormat.png, "PNG（无损原图）")),
            (2, (ExportFormat.pdf, "PDF（多页归档）"))
        ] {
            let entry = NSMenuItem(title: spec.1, action: #selector(changeExportFormat(_:)), keyEquivalent: "")
            entry.target = self; entry.tag = tag; entry.isEnabled = !stopping
            entry.state = exportFormat == spec.0 ? .on : .off
            fmtMenu.addItem(entry)
        }
        fmtItem.submenu = fmtMenu; menu.addItem(fmtItem)

        let advancedItem = NSMenuItem(title: "高级选项 · \(frameRate) fps", action: nil, keyEquivalent: "")
        advancedItem.image = symbolImage("slider.horizontal.3")
        let advancedMenu = NSMenu(); advancedMenu.autoenablesItems = false
        advancedMenu.addItem(NSMenuItem.sectionHeader(title: "采集帧率"))
        for fps in [30, 60, 90, 120] {
            let suffix = fps == 60 ? "（推荐）" : ""
            let entry = NSMenuItem(title: "\(fps) 帧/秒\(suffix)", action: #selector(changeFrameRate(_:)), keyEquivalent: "")
            entry.target = self; entry.tag = fps; entry.isEnabled = editable
            entry.state = frameRate == fps ? .on : .off
            advancedMenu.addItem(entry)
        }
        advancedItem.submenu = advancedMenu; menu.addItem(advancedItem)

        // 权限直达：只打开系统设置对应面板，绝不主动请求授权；常驻隐藏并在 menuWillOpen 动态刷新。
        let axItem = NSMenuItem(title: "需要辅助功能权限 · 前往设置…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        axItem.target = self; axItem.tag = 9001; axItem.image = symbolImage("lock.shield")
        axItem.isHidden = !(automatic && !AXIsProcessTrusted())
        menu.addItem(axItem)

        let scItem = NSMenuItem(title: "需要屏幕录制权限 · 前往设置…", action: #selector(openScreenCaptureSettings), keyEquivalent: "")
        scItem.target = self; scItem.tag = 9002; scItem.image = symbolImage("lock.shield")
        scItem.isHidden = CGPreflightScreenCaptureAccess()
        menu.addItem(scItem)

        // 仅在录制中展示实时状态行，空闲态不再残留一次性操作提示（改由 Toast 承接）。
        statusInfo = nil
        if capturing {
            menu.addItem(.separator())
            let info = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            info.attributedTitle = menuStatusAttributed(statusText)
            info.isEnabled = false; info.toolTip = statusText; statusInfo = info; menu.addItem(info)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 LongScreencap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        quit.image = symbolImage("power")
        menu.addItem(quit)
        item.menu = menu
    }

    @objc func changeExportFormat(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: exportFormat = .png
        case 2: exportFormat = .pdf
        default: exportFormat = .jpeg
        }
        UserDefaults.standard.set(exportFormat.rawValue, forKey: "exportFormat")
        updatePreviewSaveButtonTitle()
        refreshPreviewDragStateAfterFormatChange()
        buildStatusMenu()
    }

    /// 穿透鼠标事件的菜单栏右上角状态徽章点，让主图标始终保持 `isTemplate = true` 自适应深浅色菜单栏。
    private final class MenuBarBadgeDotView: NSView {
        var badgeColor: NSColor? {
            didSet {
                isHidden = (badgeColor == nil)
                needsDisplay = true
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let color = badgeColor else { return }
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let cutout = isDark ? NSColor.black.withAlphaComponent(0.65) : NSColor.white.withAlphaComponent(0.92)
            cutout.setFill()
            NSBezierPath(ovalIn: bounds).fill()
            color.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 1.0, dy: 1.0)).fill()
        }
    }

    func updateMenuBarIconState() {
        guard let btn = item?.button else { return }
        if btn.image == nil || btn.image?.isTemplate != true {
            btn.image = menuBarIcon()
        }
        let dot: MenuBarBadgeDotView
        if let existing = menuBadgeView as? MenuBarBadgeDotView {
            dot = existing
        } else {
            let created = MenuBarBadgeDotView(frame: .zero)
            created.translatesAutoresizingMaskIntoConstraints = false
            btn.addSubview(created)
            NSLayoutConstraint.activate([
                created.widthAnchor.constraint(equalToConstant: 7.2),
                created.heightAnchor.constraint(equalToConstant: 7.2),
                created.centerXAnchor.constraint(equalTo: btn.centerXAnchor, constant: 6.2),
                created.topAnchor.constraint(equalTo: btn.topAnchor, constant: 2.8),
            ])
            menuBadgeView = created
            dot = created
        }
        if capturing {
            dot.badgeColor = .systemRed
        } else if hasUnsavedCapture {
            dot.badgeColor = .systemBlue
        } else {
            dot.badgeColor = nil
        }
    }

    func menuBarIcon(capturing active: Bool = false, hasUnsaved: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath(); path.lineWidth = 1.6; path.lineCapStyle = .round; path.lineJoinStyle = .round
            for points in [[NSPoint(x: 6, y: 16), NSPoint(x: 2, y: 16), NSPoint(x: 2, y: 12)],
                           [NSPoint(x: 12, y: 16), NSPoint(x: 16, y: 16), NSPoint(x: 16, y: 12)],
                           [NSPoint(x: 2, y: 6), NSPoint(x: 2, y: 2), NSPoint(x: 6, y: 2)],
                           [NSPoint(x: 16, y: 6), NSPoint(x: 16, y: 2), NSPoint(x: 12, y: 2)],
                           [NSPoint(x: 9, y: 13), NSPoint(x: 9, y: 5)],
                           [NSPoint(x: 6, y: 8), NSPoint(x: 9, y: 5), NSPoint(x: 12, y: 8)]] {
                path.move(to: points[0]); for point in points.dropFirst() { path.line(to: point) }
            }
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
