import Cocoa

// 框选覆盖层只处理输入与绘制，不申请权限或管理采集会话。
final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class SelectionView: NSView {
    var start: NSPoint?, selection = NSRect.zero
    var done: ((NSRect?) -> Void)?
    private var warningText: String?
    private var warningReset: DispatchWorkItem?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        warningText = nil
        warningReset?.cancel()
        start = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDown(with event: NSEvent) {
        done?(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(start.x - p.x), height: abs(start.y - p.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        // 过小选区清空并给出即时提示，不结束框选会话；合法尺寸才回调 done。
        guard selection.width >= 100 && selection.height >= 100 else {
            selection = .zero; start = nil
            showTooSmallWarning()
            return
        }
        done?(selection); start = nil
    }

    private func showTooSmallWarning() {
        warningReset?.cancel()
        warningText = "选区过小（需 ≥ 100 × 100），请重新拖动框选"
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in
            self?.warningText = nil
            self?.needsDisplay = true
        }
        warningReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { done?(nil) } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }

    override func draw(_ dirtyRect: NSRect) {
        // 挖空遮罩：选区外 38% 压暗，选区内 100% 透亮原图，方便精准对齐边界。
        let maskPath = NSBezierPath(rect: bounds)
        if !selection.isEmpty {
            maskPath.appendRect(selection)
            maskPath.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.38).setFill()
        maskPath.fill()

        if !selection.isEmpty {
            // 外圈细白边 + 强调色主边框，确保在浅色 IDE 和深色终端上都清晰锐利。
            let outer = NSBezierPath(rect: selection.insetBy(dx: -0.75, dy: -0.75))
            NSColor.white.withAlphaComponent(0.75).setStroke()
            outer.lineWidth = 1
            outer.stroke()

            let border = NSBezierPath(rect: selection)
            NSColor.controlAccentColor.setStroke()
            border.lineWidth = 1.5
            border.stroke()

            // 四角 L 形精致角标。
            let arm = min(14.0, selection.width * 0.25, selection.height * 0.25)
            let corners = NSBezierPath()
            corners.lineWidth = 2.5
            corners.lineCapStyle = .round
            corners.lineJoinStyle = .round
            let minX = selection.minX, maxX = selection.maxX, minY = selection.minY, maxY = selection.maxY
            // 左下
            corners.move(to: NSPoint(x: minX, y: minY + arm)); corners.line(to: NSPoint(x: minX, y: minY)); corners.line(to: NSPoint(x: minX + arm, y: minY))
            // 右下
            corners.move(to: NSPoint(x: maxX - arm, y: minY)); corners.line(to: NSPoint(x: maxX, y: minY)); corners.line(to: NSPoint(x: maxX, y: minY + arm))
            // 左上
            corners.move(to: NSPoint(x: minX, y: maxY - arm)); corners.line(to: NSPoint(x: minX, y: maxY)); corners.line(to: NSPoint(x: minX + arm, y: maxY))
            // 右上
            corners.move(to: NSPoint(x: maxX - arm, y: maxY)); corners.line(to: NSPoint(x: maxX, y: maxY)); corners.line(to: NSPoint(x: maxX, y: maxY - arm))
            NSColor.white.setStroke()
            corners.stroke()

            // 尺寸胶囊（等宽数字，拖动不抖动）：优先放选区上方，放不下则放进选区内部顶部。
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let sizeText = "\(Int(selection.width)) × \(Int(selection.height))" as NSString
            let textSize = sizeText.size(withAttributes: attrs)
            let padH: CGFloat = 8, padV: CGFloat = 4
            let w = textSize.width + padH * 2, h = textSize.height + padV * 2
            let x = min(max(selection.minX, bounds.minX + 6), bounds.maxX - w - 6)
            let y = selection.maxY + 8 + h <= bounds.maxY ? selection.maxY + 8 : selection.maxY - h - 8
            let pill = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 6, yRadius: 6)
            NSColor.black.withAlphaComponent(0.75).setFill(); pill.fill()
            NSColor.white.withAlphaComponent(0.2).setStroke(); pill.lineWidth = 0.5; pill.stroke()
            sizeText.draw(at: NSPoint(x: x + padH, y: y + padV), withAttributes: attrs)
        }

        // 屏幕顶部居中的半透明黑磨砂胶囊提示条，在纯白 IDE 和深色窗口上均高对比可读。
        let isWarn = warningText != nil
        let tip = (warningText ?? "拖动框选滚动区域 · 避开顶部固定栏 · 右键或 Esc 取消") as NSString
        let tipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isWarn ? NSColor.systemYellow : NSColor.white
        ]
        let tipSize = tip.size(withAttributes: tipAttrs)
        let padH: CGFloat = 16, padV: CGFloat = 8
        let pillW = tipSize.width + padH * 2
        let pillH = tipSize.height + padV * 2
        let pillRect = NSRect(x: (bounds.width - pillW) / 2, y: bounds.height - pillH - 28, width: pillW, height: pillH)
        let tipBg = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
        NSColor.black.withAlphaComponent(0.74).setFill(); tipBg.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke(); tipBg.lineWidth = 0.5; tipBg.stroke()
        tip.draw(at: NSPoint(x: pillRect.minX + padH, y: pillRect.minY + padV), withAttributes: tipAttrs)
    }
}
