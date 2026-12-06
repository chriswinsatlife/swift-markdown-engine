#if os(macOS)
import AppKit

extension NativeTextView {
    private static var firstEditPreparationScheduled = false

    static func prepareFirstEditAfterCurrentEvent() {
        guard !firstEditPreparationScheduled else { return }
        firstEditPreparationScheduled = true
        DispatchQueue.main.async {
            FirstEditPreparation.perform()
        }
    }
}

private final class FirstEditPreparation: NSObject, NSTextViewDelegate {
    private static var retained: (preparation: FirstEditPreparation, textView: NSTextView)?

    private let preparationUndoManager = UndoManager()

    func undoManager(for view: NSTextView) -> UndoManager? {
        preparationUndoManager
    }

    static func perform() {
        _ = NSSpellChecker.shared
        let preparation = FirstEditPreparation()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.isEditable = true
        textView.allowsUndo = true
        textView.isAutomaticDataDetectionEnabled = true
        textView.delegate = preparation
        textView.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        retained = (preparation, textView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            retained?.textView.delegate = nil
            retained = nil
        }
    }
}
#endif
