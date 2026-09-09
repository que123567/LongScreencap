import Cocoa
import ScreenCaptureKit
import Carbon

/// 主线程上的应用协调器。共享状态在此声明，各职责在对应扩展文件中实现。
@MainActor final class App: NSObject, NSApplicationDelegate {
    var statusText = "图片仅在本机处理，无需联网。"
    var statusInfo: NSMenuItem?
    // 选区是窗口内逻辑点坐标，由采集层换算为实际像素。
    var captureCrop = CGRect.zero
    var captureWindowSize = CGSize.zero
    var frameRate = 60
    var distanceView: NSView!
    var hud: HUDWindow?
    var hudStatus: NSTextField!, hudProgress: NSTextField!, hudThumb: NSImageView!, hudPlaceholder: NSTextField!
    var previewWindow: NSPanel?, previewImage: NSImageView?, previewScroll: NSScrollView?, previewSizeLabel: NSTextField!
    var statusHeader: NSMenuItem?
    var captureScreenFrame = NSRect.zero
    var discardPending = false, undoPending = false
    var pixelHistory: [[UInt8]] = []
    var lastThumb: Date?
    var distanceSlider: NSSlider!
    var distanceLabel: NSTextField!
    var scrollFraction = 0.50
    var automatic = true
    var overlays: [NSWindow] = []
    var task: Task<Void, Never>?, filter: SCContentFilter?, config: SCStreamConfiguration?
    // 完整首帧 + 新增条带；previous 仅在成功拼接后推进。
    var parts: [CGImage] = [], previous: [UInt8]?, totalHeight = 0
    var item: NSStatusItem!, capturing = false
    var scrollPoint = CGPoint.zero
    var targetApp: NSRunningApplication?
    var startHotKey: EventHotKeyRef?
    var hotKey: EventHotKeyRef?
    var escapeHotKey: EventHotKeyRef?
    var stopReason = ""
    // 生命周期：框选 → 采集中 → 停止清理 → 空闲/等待保存。
    var selecting = false
    var stopping = false


    /// 恢复设置并注册快捷键；事件 ID 区分开始和停止，不能将所有按键都当作停止。
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        let menu = NSMenu(); let appMenu = NSMenu(); appMenu.addItem(withTitle: "退出LongScreencap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let root = NSMenuItem(); root.submenu = appMenu; menu.addItem(root); NSApp.mainMenu = menu
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = ""
        item.button?.image = menuBarIcon()
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityLabel("LongScreencap 截图菜单")
        automatic = !UserDefaults.standard.bool(forKey:"manualScrolling")
        let savedFPS = UserDefaults.standard.integer(forKey:"captureFrameRate")
        frameRate = [30,60,90,120].contains(savedFPS) ? savedFPS : 60
        let savedDistance = UserDefaults.standard.object(forKey:"scrollDistancePercent") as? Double ?? 50
        let percent = min(85,max(25,savedDistance)); scrollFraction = percent / 100
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                let owner = Unmanaged<App>.fromOpaque(context).takeUnretainedValue()
                if key.id == 3 {
                    owner.item.menu?.cancelTracking()
                    owner.selectArea()
                } else if owner.capturing { owner.stopReason = "已按快捷键停止"; owner.finish() }
            }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_X), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: 0x4C534352, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        let shortcutResult = RegisterEventHotKey(UInt32(kVK_ANSI_9), UInt32(cmdKey | shiftKey), EventHotKeyID(signature:0x4C534352,id:3), GetApplicationEventTarget(), 0, &startHotKey)
        if shortcutResult != noErr { setStatus("⌘⇧9 注册失败，可能已被其他应用占用；仍可从菜单开始。") }
        buildStatusMenu()
        show()
    }

    @objc func show() { buildStatusMenu() }
}
