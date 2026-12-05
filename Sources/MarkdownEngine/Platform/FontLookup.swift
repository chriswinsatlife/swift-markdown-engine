#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

extension NSFont {
    static func named(_ name: String, size: CGFloat) -> NSFont? {
        #if os(iOS)
        if name.isEmpty || name.hasPrefix(".") { return nil }
        #endif
        return NSFont(name: name, size: size)
    }
}
