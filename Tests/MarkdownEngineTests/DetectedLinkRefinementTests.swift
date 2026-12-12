import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Flight and shipment links appear in a hosted editor after background detection", .serialized)
struct DetectedLinkRefinementTests {
    private static let document = "Boarding DL 404 at noon. Return parcel 1Z999AA10123456784 before Friday."
    private static let flightLocation = (document as NSString).range(of: "DL 404").location + 1
    private static let trackingLocation = (document as NSString).range(of: "1Z999AA10123456784").location + 4

    private static func findTextView(_ root: NSView?) -> NativeTextView? {
        guard let root else { return nil }
        if let scrollView = root as? NSScrollView, let textView = scrollView.nativeTextView { return textView }
        for sub in root.subviews {
            if let found = findTextView(sub) { return found }
        }
        return nil
    }

    @Test("the editor restyles a flight number and a tracking number into links once background detection finishes")
    func hostedEditorLinksFlightAndTrackingNumbers() async {
        guard #available(macOS 26.0, *) else { return }
        let links = await MainRunLoop.callout { () -> [URL?] in
            _ = NSApplication.shared
            var configuration = MarkdownEditorConfiguration.default
            configuration.link.detectedLinkTypes = .all
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 700, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NativeTextViewWrapper(
                text: .constant(Self.document), configuration: configuration, fontSize: 14, documentId: "detected-link-refinement"
            ))
            window.orderFrontRegardless()
            defer { window.close() }
            var flight: URL?
            var tracking: URL?
            for _ in 0..<20 {
                MainRunLoop.spin(0.1)
                guard let storage = Self.findTextView(window.contentView)?.textStorage, storage.length > Self.trackingLocation else { continue }
                flight = storage.attribute(.link, at: Self.flightLocation, effectiveRange: nil) as? URL
                tracking = storage.attribute(.link, at: Self.trackingLocation, effectiveRange: nil) as? URL
                if flight != nil, tracking != nil { break }
            }
            return [flight, tracking]
        }
        #expect(links.first == URL(string: "https://www.flightaware.com/live/flight/DL404"))
        #expect(links.last??.host == "trackingshipment.apple.com")
    }
}
