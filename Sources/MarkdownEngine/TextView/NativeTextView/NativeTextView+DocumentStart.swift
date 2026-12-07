#if os(macOS)
import AppKit

extension NativeTextView {
    func documentStartKey(for command: Selector) -> DocumentStartKey? {
        let selection = selectedRange()
        guard !hasMarkedText(), selection.length == 0 else { return nil }
        if command == #selector(NSResponder.moveLeft(_:)), selection.location == 0 { return .moveLeft }
        if command == #selector(NSResponder.moveUp(_:)), isOnFirstVisualLine(characterIndex: selection.location) { return .moveUp }
        return nil
    }

    private func isOnFirstVisualLine(characterIndex index: Int) -> Bool {
        guard index > 0 else { return true }
        let text = string as NSString
        guard let firstLineTop = visualLineTop(characterIndex: 0) else { return false }
        let probe: Int
        if index < text.length {
            probe = index
        } else if text.character(at: index - 1) == 0x0A {
            return false
        } else {
            probe = index - 1
        }
        guard let caretLineTop = visualLineTop(characterIndex: probe) else { return false }
        return abs(caretLineTop - firstLineTop) < 0.5
    }

    private func visualLineTop(characterIndex index: Int) -> CGFloat? {
        guard let textLayoutManager, let contentManager = textLayoutManager.textContentManager,
              let location = contentManager.location(textLayoutManager.documentRange.location, offsetBy: index) else { return nil }
        var top: CGFloat?
        textLayoutManager.enumerateTextSegments(in: NSTextRange(location: location), type: .standard, options: []) { _, frame, _, _ in
            if frame.height > 0 { top = frame.minY }
            return false
        }
        return top
    }
}
#endif
