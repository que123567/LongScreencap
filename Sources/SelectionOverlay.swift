import Cocoa

// 框选覆盖层只处理输入与绘制，不申请权限或管理采集会话。
final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class SelectionView: NSView {
    var start: NSPoint?, selection = NSRect.zero
    var done: ((NSRect?) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil) }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(start.x,p.x), y: min(start.y,p.y), width: abs(start.x-p.x), height: abs(start.y-p.y)); needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        // 过小选区只清空重来，不结束框选会话；合法尺寸才回调 done。
        guard selection.width >= 100 && selection.height >= 100 else {
            selection = .zero; start = nil; needsDisplay = true; return
        }
        done?(selection); start = nil
    }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { done?(nil) } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.3).setFill(); bounds.fill()
        NSColor.systemMint.withAlphaComponent(0.18).setFill(); selection.fill()
        NSColor.systemMint.setStroke(); let path = NSBezierPath(rect: selection); path.lineWidth = 2; path.stroke()
        if !selection.isEmpty {
            // 非 flipped 坐标系：标签优先放选区上方，放不下则放进选区内部顶部。
            let attrs: [NSAttributedString.Key: Any] = [.font:NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor:NSColor.white]
            let sizeText = "\(Int(selection.width)) × \(Int(selection.height))" as NSString
            let textSize = sizeText.size(withAttributes: attrs)
            let padH: CGFloat = 6, padV: CGFloat = 3
            let w = textSize.width + padH*2, h = textSize.height + padV*2
            let x = min(max(selection.minX, bounds.minX + 4), bounds.maxX - w - 4)
            let y = selection.maxY + 8 + h <= bounds.maxY ? selection.maxY + 8 : selection.maxY - h - 6
            let bg = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 4, yRadius: 4)
            NSColor.black.withAlphaComponent(0.6).setFill(); bg.fill()
            sizeText.draw(at: NSPoint(x: x + padH, y: y + padV), withAttributes: attrs)
        }
        let text = "拖动框选滚动内容 · 避开固定标题和侧栏 · 过小会重选 · Esc 取消"
        (text as NSString).draw(at: NSPoint(x: 30, y: bounds.height-65), withAttributes: [.font:NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor:NSColor.white])
    }
}

