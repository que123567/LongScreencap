import Cocoa

/// 诊断日志：默认关闭。`defaults write local.captain.long-screenshot debugLog -bool true` 开启。
/// 只写本地文件，用于复盘拼接失败、滚动异常和权限问题；关闭时不产生任何字符串开销。
enum Log {
    private static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/LongScreencap.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    static func write(_ message: @autoclosure () -> String) {
        guard UserDefaults.standard.bool(forKey: "debugLog") else { return }
        let line = formatter.string(from: Date()) + " " + message() + "\n"
        guard let data = line.data(using: .utf8) else { return }
        // 文件超过 1 MB 时从头开始，避免长期开启挤占磁盘。
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
