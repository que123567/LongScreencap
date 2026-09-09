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
    override func mouseUp(with event: NSEvent) { done?(selection.width >= 100 && selection.height >= 100 ? selection : nil) }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { done?(nil) } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.3).setFill(); bounds.fill()
        NSColor.systemMint.withAlphaComponent(0.18).setFill(); selection.fill()
        NSColor.systemMint.setStroke(); let path = NSBezierPath(rect: selection); path.lineWidth = 2; path.stroke()
        let text = "拖动框选滚动内容 · 避开固定标题和侧栏 · Esc 取消"
        (text as NSString).draw(at: NSPoint(x: 30, y: bounds.height-65), withAttributes: [.font:NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor:NSColor.white])
    }
}

