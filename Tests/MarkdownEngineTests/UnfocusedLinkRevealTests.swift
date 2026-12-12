import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Unfocused editor reveals no link syntax", .serialized)
struct UnfocusedLinkRevealTests {
    private static let document = "Read [the doc](https://example.com/doc)"
    private static let labelLocation = (document as NSString).range(of: "the doc").location + 2
    private static let targetLocation = (document as NSString).range(of: "example").location

    private static func findTextView(_ root: NSView?) -> NativeTextView? {
        guard let root else { return nil }
        if let scrollView = root as? NSScrollView, let textView = scrollView.nativeTextView { return textView }
        for sub in root.subviews {
            if let found = findTextView(sub) { return found }
        }
        return nil
    }

    private struct LinkState: Equatable {
        var caret: Int
        var labelLink: URL?
        var targetFontSize: CGFloat
    }

    private static func state(of textView: NativeTextView) -> LinkState {
        let storage = textView.textStorage!
        return LinkState(
            caret: textView.selectedRange().location,
            labelLink: storage.attribute(.link, at: labelLocation, effectiveRange: nil) as? URL,
            targetFontSize: (storage.attribute(.font, at: targetLocation, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
        )
    }

    @Test("a link at the caret is a closed clickable link while the editor is unfocused, opens on focus, and closes on blur")
    func linkAtCaretFollowsFocus() async {
        let states = await MainRunLoop.callout { () -> [LinkState] in
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 600, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NativeTextViewWrapper(
                text: .constant(Self.document), fontSize: 14, documentId: "unfocused-link"
            ))
            window.orderFrontRegardless()
            MainRunLoop.spin()
            defer { window.close() }
            guard let textView = Self.findTextView(window.contentView) else { return [] }
            textView.setSelectedRange(NSRange(location: (Self.document as NSString).length, length: 0))
            MainRunLoop.spin()
            let unfocused = Self.state(of: textView)
            window.makeFirstResponder(textView)
            MainRunLoop.spin()
            let focused = Self.state(of: textView)
            window.makeFirstResponder(nil)
            MainRunLoop.spin()
            let blurred = Self.state(of: textView)
            return [unfocused, focused, blurred]
        }
        #expect(states.count == 3)
        guard states.count == 3 else { return }
        let url = URL(string: "https://example.com/doc")
        #expect(states.allSatisfy { $0.caret == 39 })
        #expect(states[0].labelLink == url)
        #expect(states[0].targetFontSize < 1)
        #expect(states[1].labelLink == nil)
        #expect(states[1].targetFontSize == 14)
        #expect(states[2].labelLink == url)
        #expect(states[2].targetFontSize < 1)
    }
}
