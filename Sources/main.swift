import Cocoa

// 入口只负责启动菜单栏应用并保持代理存活。
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App(); app.delegate = delegate; app.setActivationPolicy(.accessory); app.run()
}
