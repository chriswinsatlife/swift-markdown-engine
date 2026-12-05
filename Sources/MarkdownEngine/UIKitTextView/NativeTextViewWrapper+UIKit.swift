#if os(iOS)
import SwiftUI
import UIKit

public struct NativeTextViewWrapper: UIViewRepresentable {
    public typealias Coordinator = NativeTextViewCoordinator

    @Binding public var text: String
    public var configuration: MarkdownEditorConfiguration
    public var fontName: String
    public var fontSize: CGFloat
    public var documentId: String
    public var isEditable: Bool
    public var isFocused: Binding<Bool>?
    public var onLinkClick: ((String) -> Void)?
    public var placeholder: NSAttributedString?
    public var configureTextView: ((UITextView) -> Void)?

    public init(
        text: Binding<String>,
        configuration: MarkdownEditorConfiguration = .default,
        fontName: String = "SF Pro",
        fontSize: CGFloat = 16,
        documentId: String = "default",
        isEditable: Bool = true,
        isFocused: Binding<Bool>? = nil,
        onLinkClick: ((String) -> Void)? = nil,
        placeholder: NSAttributedString? = nil,
        configureTextView: ((UITextView) -> Void)? = nil
    ) {
        self._text = text
        self.configuration = configuration
        self.fontName = fontName
        self.fontSize = fontSize
        self.documentId = documentId
        self.isEditable = isEditable
        self.isFocused = isFocused
        self.onLinkClick = onLinkClick
        self.placeholder = placeholder
        self.configureTextView = configureTextView
    }

    public func makeCoordinator() -> NativeTextViewCoordinator {
        NativeTextViewCoordinator(parent: self)
    }

    public func makeUIView(context: Context) -> NativeTextView {
        let textView = NativeTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.backgroundColor = .clear
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.keyboardDismissMode = .interactive
        textView.adjustsFontForContentSizeCategory = false
        textView.dataDetectorTypes = []
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.accessibilityIdentifier = "MarkdownEditor"
        textView.onFocusChange = { [weak coordinator] focused in coordinator?.reportFocusChange(focused) }
        coordinator.installTapRecognizer(on: textView)
        coordinator.apply(parent: self, to: textView, forceRebuild: true)
        configureTextView?(textView)
        return textView
    }

    public func updateUIView(_ textView: NativeTextView, context: Context) {
        context.coordinator.apply(parent: self, to: textView, forceRebuild: false)
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: NativeTextView, context: Context) -> CGSize? {
        guard configuration.heightBehavior == .fitsContent else { return nil }
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    public static func dismantleUIView(_ textView: NativeTextView, coordinator: NativeTextViewCoordinator) {
        coordinator.flushBinding(from: textView)
    }
}
#endif
