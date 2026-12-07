import AppKit
import Foundation
import InjectionLite

@_cdecl("development_hot_reload_start")
public func developmentHotReloadStart() {
    setvbuf(stdout, nil, _IOLBF, 0)
    setvbuf(stderr, nil, _IONBF, 0)
    DispatchQueue.main.async {
        HotReloadEventLog.shared.start()
    }
}

private final class HotReloadEventLog {
    static let shared = HotReloadEventLog()

    private var handle: FileHandle?
    private var compilingFile: String?
    private var compilationStart = Date()
    private var observer: NSObjectProtocol?

    func start() {
        guard let path = ProcessInfo.processInfo.environment["HOT_RELOAD_EVENT_LOG"] else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        handle = FileHandle(forWritingAtPath: path)
        handle?.seekToEndOfFile()
        record(["event": "started", "process": Int(getpid())], at: Date())
        Recompiler.onCompilationEvent = { file, status, detail in
            let occurred = Date()
            DispatchQueue.main.async {
                if status == "compiling" {
                    self.compilingFile = file
                    self.compilationStart = occurred
                }
                var fields: [String: Any] = ["event": status, "file": file]
                if let detail { fields["detail"] = detail }
                self.record(fields, at: occurred)
            }
        }
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("INJECTION_BUNDLE_NOTIFICATION"),
            object: nil,
            queue: .main
        ) { _ in
            let occurred = Date()
            DispatchQueue.main.async {
                guard let file = self.compilingFile else { return }
                self.record([
                    "event": "reloaded",
                    "file": file,
                    "milliseconds": Int(occurred.timeIntervalSince(self.compilationStart) * 1000),
                ], at: occurred)
                NotificationCenter.default.post(name: Notification.Name("DevelopmentHotReloadDidReload"), object: nil)
                for window in NSApplication.shared.windows {
                    window.contentView?.needsLayout = true
                    window.contentView?.needsDisplay = true
                }
                self.compilingFile = nil
            }
        }
    }

    private func record(_ fields: [String: Any], at occurred: Date) {
        var entry = fields
        entry["time"] = occurred.timeIntervalSince1970
        guard let handle,
              let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        handle.write(data + Data("\n".utf8))
    }
}
