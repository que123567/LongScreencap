import Cocoa
import ScreenCaptureKit
import Carbon

/// 导出图片格式：默认 JPEG（90% 高清小体积，全平台兼容），可切无损 PNG 或多页 PDF。
enum ExportFormat: String, Sendable {
    case jpeg
    case png
    case pdf

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        case .pdf: return "pdf"
        }
    }
    var shortLabel: String {
        switch self {
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .pdf: return "PDF"
        }
    }
    var menuLabel: String {
        switch self {
        case .jpeg: return "JPEG（高清）"
        case .png: return "PNG（无损）"
        case .pdf: return "PDF（多页归档）"
        }
    }
}

/// 超过单段上限时封存到临时目录的分段 PNG 元数据。
struct SealedSegment: Sendable {
    let fileURL: URL
    let width: Int
    let height: Int
}

/// 单次或分段截图的交付生命周期状态：未导出、已通过剪贴板/拖拽消费、或已落盘保存为正式文件。
enum CaptureDeliveryState: Equatable, Sendable {
    case unexported
    case delivered
    case saved
}

/// 单个分段的非破坏性预览编辑状态（头尾裁剪比例 + 归一化马赛克区域）。
struct SegmentEdits: Equatable, Sendable {
    var topTrimRatio: CGFloat = 0
    var bottomTrimRatio: CGFloat = 0
    var mosaicRects: [CGRect] = []

    var isEmpty: Bool {
        topTrimRatio <= 0.001 && bottomTrimRatio <= 0.001 && mosaicRects.isEmpty
    }
}

/// 主线程上的应用协调器。共享状态在此声明，各职责在对应扩展文件中实现。
@MainActor final class App: NSObject, NSApplicationDelegate {
    static let maxSegmentHeight = 60_000
    static let maxSegmentPixels = 100_000_000
    static let maxSegmentCount = 10

    var statusText = "图片仅在本机处理，无需联网。"
    var statusInfo: NSMenuItem?
    // 选区是窗口内逻辑点坐标，由采集层换算为实际像素。
    var captureCrop = CGRect.zero
    var captureWindowSize = CGSize.zero
    var captureSelectionScreenRect = NSRect.zero
    var lastSelectionRect: NSRect?
    var lastSelectionScreenID: CGDirectDisplayID?
    var lastTargetBundleID: String?
    var lastTargetAppName: String?
    // 采集期目标窗口平移跟踪基准（仅纯平移时跟随更新滚轮落点与外部呼吸框）。
    var targetWindowID: CGWindowID = 0
    var targetWindowInitialCGOrigin: CGPoint = .zero
    var initialSelectionScreenRect: NSRect = .zero
    var initialScrollPoint: CGPoint = .zero
    // 框选确认后若因缺辅助功能权限弹出引导，暂存选区供“改用手动开始”直接沿用。
    var pendingPermissionSelection: (screenID: CGDirectDisplayID, localRect: NSRect)?
    var frameRate = 60
    var exportFormat: ExportFormat = .jpeg
    var hud: HUDWindow?
    var hudStatus: NSTextField!, hudProgress: NSTextField!, hudThumb: NSImageView!, hudPlaceholder: NSTextField!
    var hudDot: NSView?, hudModeBadge: NSTextField?, hudManualButton: NSButton?
    var hudSpinner: NSProgressIndicator?
    var hudSealBanner: NSTextField?
    var hudSealTask: Task<Void, Never>?
    var hudDiscardButton: NSButton?
    var hudDiscardArmed = false
    var hudDiscardResetTask: Task<Void, Never>?
    var hudCollapseButton: NSButton?
    var hudThumbBox: NSView?
    var hudTailOverflowLabel: NSTextField?
    var hudUserCollapsed = false
    var hudAppSwitchCollapsed = false
    // 按钮栈和缩略图盒高度约束：主操作顶部锚定，缩略图在下方做恒宽末尾跟随。
    var hudButtons: NSStackView!, hudThumbHeight: NSLayoutConstraint?
    var captureBorderWindow: CaptureBorderWindow?
    var captureBorderView: CaptureBorderView?
    var toastWindow: NSPanel?
    var toastTask: Task<Void, Never>?
    var toastActionHandler: (() -> Void)?
    var permissionPanel: NSPanel?
    var floatingThumbnailPanel: NSPanel?
    var floatingThumbPrewarmTask: Task<Void, Never>?
    var floatingThumbCachedURL: URL?
    var floatingThumbCachedFormat: ExportFormat?
    var floatingThumbCachedToken: UInt64 = 0
    var selectionAutoStart = true
    var postCapturePresentation: PostCapturePresentation = .floatingThumbnail
    var didAutoFallbackToManual = false
    var currentCaptureUUID = UUID()
    var recentHistoryItems: [RecentCaptureRecord] = []
    var tempHistoryDir: URL?
    var previewWindow: NSPanel?, previewImage: NSImageView?, previewScroll: NSScrollView?, previewSizeLabel: NSTextField!, previewReasonLabel: NSTextField?
    var statusHeader: NSMenuItem?
    var menuBadgeView: NSView?
    var captureScreenFrame = NSRect.zero
    var discardPending = false
    var deliveryState: CaptureDeliveryState = .unexported
    var deliveredSegments: Set<Int> = []
    var recentTempDragURLs: [URL] = []
    var lastCaptureSaved: Bool { deliveryState == .saved }
    var isCaptureDelivered: Bool { deliveryState != .unexported }
    // 每次新采集、清空结果或新增预览编辑时递增，用于拦截迟到的后台保存/复制回调污染当前交付状态。
    var captureSaveToken: UInt64 = 0
    var scrollFraction = 0.50
    // 用户持久化的默认模式；单次截图降级手动只改 sessionAutomatic，不污染后续截图。
    var automatic = true
    var sessionAutomatic = true
    weak var activeSession: CaptureSession?
    var overlays: [NSWindow] = []
    var task: Task<Void, Never>?, filter: SCContentFilter?, config: SCStreamConfiguration?
    var stitchSession = StitchSession()
    var stitcher: StitchAssembler { stitchSession.assembler }
    var totalHeight: Int { stitchSession.totalHeight }
    var cachedStitchedImage: CGImage?
    // 超长截图自动切段落盘：已封存分段 + 后台写盘中的任务 + 累计已封存高度。
    var sealedSegments: [SealedSegment] = []
    var sealTasks: [Task<SealedSegment?, Never>] = []
    var sealedTotalHeight = 0
    var tempSegmentDir: URL?
    var currentSegmentIndex = 0
    // 按分段索引持久化预览编辑（裁剪与马赛克），切换分段或重开预览时不丢失。
    var segmentEdits: [Int: SegmentEdits] = [:]
    var activeSegmentCount: Int { sealedSegments.count + sealTasks.count + (stitcher.isEmpty ? 0 : 1) }
    var segmentCount: Int { sealedSegments.count + (stitcher.isEmpty ? 0 : 1) }
    var overallTotalHeight: Int { sealedTotalHeight + totalHeight }
    var hasCapture: Bool { !stitcher.isEmpty || !sealedSegments.isEmpty }
    var hasUnsavedCapture: Bool { hasCapture && !isCaptureDelivered }
    var hasAnyPreviewEdits: Bool { segmentEdits.values.contains { !$0.isEmpty } }
    var item: NSStatusItem!
    var scrollPoint = CGPoint.zero
    var targetApp: NSRunningApplication?
    var startHotKey: EventHotKeyRef?
    var repeatHotKey: EventHotKeyRef?
    var hotKey: EventHotKeyRef?
    var escapeHotKey: EventHotKeyRef?
    var discardHotKey: EventHotKeyRef?
    var appSwitchObserver: NSObjectProtocol?
    var upwardScrollAccumPt: CGFloat = 0
    var lastUpwardScrollTs: TimeInterval = 0
    var manualResumeRequested = false
    var stopReason = ""
    // 生命周期：空闲/等待保存 → 框选 → 采集中 → 停止清理 → 空闲。
    // 单一枚举代替多个布尔，非法组合（框选中又在停止清理）在编译期就无法表示。
    enum Phase { case idle, selecting, capturing, stopping }
    var phase: Phase = .idle
    var capturing: Bool { phase == .capturing }
    var selecting: Bool { phase == .selecting }
    var stopping: Bool { phase == .stopping }


    /// 恢复设置并注册快捷键；事件 ID 区分开始和停止，不能将所有按键都当作停止。
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        let menu = NSMenu(); let appMenu = NSMenu(); appMenu.addItem(withTitle: "退出LongScreencap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let root = NSMenuItem(); root.submenu = appMenu; menu.addItem(root); NSApp.mainMenu = menu
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = menuBarIcon()
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityLabel("LongScreencap 截图菜单")
        automatic = !UserDefaults.standard.bool(forKey:"manualScrolling")
        let savedFPS = UserDefaults.standard.integer(forKey:"captureFrameRate")
        frameRate = [30,60,90,120].contains(savedFPS) ? savedFPS : 60
        if let rawFmt = UserDefaults.standard.string(forKey: "exportFormat"),
           let fmt = ExportFormat(rawValue: rawFmt) {
            exportFormat = fmt
        } else {
            exportFormat = .jpeg
        }
        let savedDistance = UserDefaults.standard.object(forKey:"scrollDistancePercent") as? Double ?? 50
        let percent = min(85,max(25,savedDistance)); scrollFraction = percent / 100
        selectionAutoStart = !UserDefaults.standard.bool(forKey: "manualConfirmSelection")
        if let rawPost = UserDefaults.standard.string(forKey: "postCapturePresentation"),
           let mode = PostCapturePresentation(rawValue: rawPost) {
            postCapturePresentation = mode
        } else {
            postCapturePresentation = .floatingThumbnail
        }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else { return OSStatus(eventNotHandledErr) }
            var handled = false
            MainActor.assumeIsolated {
                let owner = Unmanaged<App>.fromOpaque(context).takeUnretainedValue()
                if key.id == 3 {
                    handled = true
                    owner.item.menu?.cancelTracking()
                    owner.selectArea()
                } else if key.id == 4 {
                    handled = true
                    owner.item.menu?.cancelTracking()
                    owner.repeatLastCapture()
                } else {
                    // 停止与放弃热键随前台应用动态注册/注销；未命中时返回 eventNotHandledErr，绝不吞掉前台应用的 Esc。
                    guard shouldHoldStopHotkeys(
                        capturing: owner.capturing,
                        targetPID: owner.targetApp?.processIdentifier,
                        frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                    ) else { return }
                    handled = true
                    if key.id == 5 {
                        owner.requestHUDDiscard(viaHotkey: true)
                    } else {
                        owner.handleStopHotkey(isEscape: key.id == 2)
                    }
                }
            }
            return handled ? noErr : OSStatus(eventNotHandledErr)
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), nil)
        let shortcutResult = RegisterEventHotKey(UInt32(kVK_ANSI_9), UInt32(cmdKey | shiftKey), EventHotKeyID(signature:0x4C534352,id:3), GetApplicationEventTarget(), 0, &startHotKey)
        if shortcutResult != noErr {
            setStatus("⌘⇧9 注册失败，可能已被其他应用占用；仍可从菜单开始。")
            showToast("快捷键 ⌘⇧9 被占用，可从菜单栏启动", symbol: "exclamationmark.triangle")
        }
        // 使用 ⌘⇧8 作为「按上次选区再截一次」全局热键，避免占用浏览器高频强制刷新 ⌘⇧R。
        _ = RegisterEventHotKey(UInt32(kVK_ANSI_8), UInt32(cmdKey | shiftKey), EventHotKeyID(signature:0x4C534352,id:4), GetApplicationEventTarget(), 0, &repeatHotKey)
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWorkspaceActiveAppChanged()
            }
        }
        buildStatusMenu()
        show()
    }

    @objc func show() { buildStatusMenu() }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appSwitchObserver = nil
        }
        if let dir = tempSegmentDir {
            try? FileManager.default.removeItem(at: dir)
            tempSegmentDir = nil
        }
        for url in recentTempDragURLs {
            try? FileManager.default.removeItem(at: url)
        }
        recentTempDragURLs.removeAll()
        cleanupRecentHistoryOnQuit()
    }
}
