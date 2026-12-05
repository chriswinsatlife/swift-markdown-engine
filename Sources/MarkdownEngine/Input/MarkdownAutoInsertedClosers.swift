#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

final class MarkdownAutoInsertedClosers {
    var locations: [Int] = []
    var expectedLength = 0
}

extension MarkdownLists {

    private static let autoInsertedClosersByTextView = NSMapTable<NSTextView, MarkdownAutoInsertedClosers>.weakToStrongObjects()

    static let typeOverClosers: Set<String> = ["]", ")", "}"]

    static func recordAutoInsertedCloser(_ textView: NSTextView, at location: Int) {
        let closers: MarkdownAutoInsertedClosers
        if let existing = autoInsertedClosersByTextView.object(forKey: textView) {
            closers = existing
        } else {
            closers = MarkdownAutoInsertedClosers()
            autoInsertedClosersByTextView.setObject(closers, forKey: textView)
        }
        closers.locations.append(location)
        closers.expectedLength = (textView.string as NSString).length
    }

    static func discardAutoInsertedClosersAfterUntrackedEdits(_ textView: NSTextView) {
        guard let closers = autoInsertedClosersByTextView.object(forKey: textView), !closers.locations.isEmpty else { return }
        if closers.expectedLength != (textView.string as NSString).length { closers.locations.removeAll() }
    }

    static func moveAutoInsertedClosers(_ textView: NSTextView, replacing range: NSRange, insertedLength: Int, resultingLength: Int) {
        guard let closers = autoInsertedClosersByTextView.object(forKey: textView) else { return }
        let delta = insertedLength - range.length
        closers.locations = closers.locations.compactMap { location in
            if range.length > 0, location >= range.location, location < NSMaxRange(range) { return nil }
            return location >= NSMaxRange(range) ? location + delta : location
        }
        closers.expectedLength = resultingLength
    }

    static func typeOverAutoInsertedCloser(_ textView: NSTextView, range: NSRange, replacement: String) -> Bool {
        guard range.length == 0, typeOverClosers.contains(replacement),
              let closers = autoInsertedClosersByTextView.object(forKey: textView),
              let index = closers.locations.firstIndex(of: range.location) else { return false }
        closers.locations.remove(at: index)
        let ns = textView.string as NSString
        guard range.location < ns.length,
              ns.substring(with: NSRange(location: range.location, length: 1)) == replacement else { return false }
        if let coordinator = textView.delegate as? NativeTextViewWrapper.Coordinator {
            coordinator.pendingEditCount = 0
        }
        textView.setSelectedRange(NSRange(location: range.location + 1, length: 0))
        return true
    }
}
