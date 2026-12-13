#if os(iOS)
import UIKit

public final class NativeTextView: UITextView {
    var configuration: MarkdownEditorConfiguration = .default {
        didSet {
            if configuration.link.drawsLinksInThemeColor {
                linkTextAttributes = [.foregroundColor: configuration.theme.link, .underlineStyle: NSUnderlineStyle.single.rawValue]
            }
        }
    }
    var baseFont: UIFont = .systemFont(ofSize: UIFont.systemFontSize)
    var layoutBridge: LayoutBridge?
    var writingToolsHiddenRemainder: NSTextRange? { nil }
    var drawsSelectedTextInOwnColors = false
    var isResizingImage = false
    var onFocusChange: ((Bool) -> Void)?

    private let layoutManagerDelegate = MarkdownLayoutManagerDelegate()
    private let placeholderLabel = UILabel()

    init() {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)
        contentStorage.primaryTextLayoutManager = layoutManager
        super.init(frame: .zero, textContainer: container)
        container.textView = self
        layoutManager.delegate = layoutManagerDelegate
        layoutBridge = LayoutBridge(layoutManager)
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var placeholder: NSAttributedString? {
        didSet {
            placeholderLabel.attributedText = placeholder
            refreshPlaceholderVisibility()
            setNeedsLayout()
        }
    }

    func refreshPlaceholderVisibility() {
        placeholderLabel.isHidden = placeholder == nil || textStorage.length > 0
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        let width = max(0, bounds.width - inset.left - inset.right)
        let size = placeholderLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        placeholderLabel.frame = CGRect(x: inset.left, y: inset.top, width: width, height: size.height)
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChange?(true) }
        return became
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }

    func characterIndex(at point: CGPoint) -> Int? {
        guard let position = closestPosition(to: point) else { return nil }
        let index = offset(from: beginningOfDocument, to: position)
        return index >= 0 ? index : nil
    }

    func rect(forCharacterRange range: NSRange) -> CGRect? {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let textRange = textRange(from: start, to: end) else { return nil }
        let rect = firstRect(for: textRange)
        return rect.isNull || rect.isInfinite ? nil : rect
    }

    func taskCheckboxHit(at point: CGPoint) -> (range: NSRange, isChecked: Bool)? {
        guard textStorage.length > 0 else { return nil }
        let boxSize = TaskCheckboxGeometry.size(for: baseFont)
        let slop: CGFloat = 10
        var hit: (range: NSRange, isChecked: Bool)?
        textStorage.enumerateAttribute(.taskCheckbox, in: NSRange(location: 0, length: textStorage.length), options: []) { value, attrRange, stop in
            guard let isChecked = value as? Bool, let anchor = rect(forCharacterRange: attrRange) else { return }
            let box = CGRect(
                x: TaskCheckboxGeometry.boxX(contentX: anchor.minX, size: boxSize),
                y: anchor.minY,
                width: boxSize,
                height: max(anchor.height, boxSize)
            ).insetBy(dx: -slop, dy: -slop)
            if box.contains(point) {
                hit = (attrRange, isChecked)
                stop.pointee = true
            }
        }
        return hit
    }
}
#endif
