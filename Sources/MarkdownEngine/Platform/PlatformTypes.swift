#if os(iOS)
@_exported import UIKit

public typealias NSColor = UIColor
public typealias NSFont = UIFont
public typealias NSFontDescriptor = UIFontDescriptor
public typealias NSImage = UIImage
public typealias NSBezierPath = UIBezierPath
public typealias NSEdgeInsets = UIEdgeInsets
public typealias NSTextView = UITextView
public typealias NSView = UIView

extension UIColor {
    public static var labelColor: UIColor { .label }
    public static var secondaryLabelColor: UIColor { .secondaryLabel }
    public static var tertiaryLabelColor: UIColor { .tertiaryLabel }
    public static var quaternaryLabelColor: UIColor { .quaternaryLabel }
    public static var linkColor: UIColor { .link }
    public static var textColor: UIColor { .label }
    public static var textBackgroundColor: UIColor { .systemBackground }
    public static var separatorColor: UIColor { .separator }
    public static var controlAccentColor: UIColor { .tintColor }

    public convenience init(srgbRed red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }

    public convenience init(calibratedWhite white: CGFloat, alpha: CGFloat) {
        self.init(white: white, alpha: alpha)
    }

    public var cgColorValue: CGColor { cgColor }
}

extension UIFontDescriptor.SymbolicTraits {
    public static var bold: UIFontDescriptor.SymbolicTraits { .traitBold }
    public static var italic: UIFontDescriptor.SymbolicTraits { .traitItalic }
    public static var monoSpace: UIFontDescriptor.SymbolicTraits { .traitMonoSpace }
}

extension UIBezierPath {
    public convenience init(rect: CGRect, xRadius: CGFloat, yRadius: CGFloat) {
        self.init(roundedRect: rect, cornerRadius: min(xRadius, yRadius))
    }

    public func line(to point: CGPoint) {
        addLine(to: point)
    }

    public func curve(to point: CGPoint, controlPoint1: CGPoint, controlPoint2: CGPoint) {
        addCurve(to: point, controlPoint1: controlPoint1, controlPoint2: controlPoint2)
    }

    public func appendRect(_ rect: CGRect) {
        append(UIBezierPath(rect: rect))
    }

    public func appendRoundedRect(_ rect: CGRect, xRadius: CGFloat, yRadius: CGFloat) {
        append(UIBezierPath(roundedRect: rect, cornerRadius: min(xRadius, yRadius)))
    }
}
#endif

#if os(iOS)
import ObjectiveC

public typealias NSSize = CGSize
public typealias NSRect = CGRect
public typealias NSPoint = CGPoint
public typealias NSAppearance = UITraitCollection

extension NSAttributedString.Key {
    static let spellingState = NSAttributedString.Key("NSSpellingState")
}

public struct NSColorSpace: Sendable {
    public static let sRGB = NSColorSpace()
    public static let deviceRGB = NSColorSpace()
}

extension UIColor {
    public convenience init(name: String?, dynamicProvider: @escaping (UITraitCollection) -> UIColor) {
        self.init(dynamicProvider: dynamicProvider)
    }

    public func usingColorSpace(_ space: NSColorSpace) -> UIColor? {
        resolvedColor(with: .current)
    }

    private var rgbaComponents: (CGFloat, CGFloat, CGFloat, CGFloat) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        resolvedColor(with: .current).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue, alpha)
    }

    public var redComponent: CGFloat { rgbaComponents.0 }
    public var greenComponent: CGFloat { rgbaComponents.1 }
    public var blueComponent: CGFloat { rgbaComponents.2 }
    public var alphaComponent: CGFloat { rgbaComponents.3 }
}

extension UITraitCollection {
    public func performAsCurrentDrawingAppearance(_ block: () -> Void) {
        performAsCurrent(block)
    }

    public struct AppearanceName: Sendable {
        public let rawValue: String
    }

    public var name: AppearanceName {
        AppearanceName(rawValue: userInterfaceStyle == .dark ? "dark" : "light")
    }
}

extension UIImage {
    public convenience init?(systemSymbolName name: String, accessibilityDescription: String?) {
        self.init(systemName: name)
    }

    public func withSymbolConfiguration(_ configuration: UIImage.SymbolConfiguration) -> UIImage? {
        withConfiguration(configuration)
    }
}

extension NSValue {
    public convenience init(rect: CGRect) {
        self.init(cgRect: rect)
    }

    public var rectValue: CGRect { cgRectValue }
}

extension NSTextContainer {
    private static var textViewKey: UInt8 = 0

    var textView: UITextView? {
        get { (objc_getAssociatedObject(self, &Self.textViewKey) as? WeakTextViewBox)?.textView }
        set { objc_setAssociatedObject(self, &Self.textViewKey, WeakTextViewBox(textView: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    public var containerSize: CGSize { size }
}

private final class WeakTextViewBox {
    weak var textView: UITextView?

    init(textView: UITextView?) {
        self.textView = textView
    }
}

extension UITextView {
    var string: String { text }

    var visibleRect: CGRect { CGRect(origin: contentOffset, size: bounds.size) }

    var selectedRanges: [NSValue] { [NSValue(range: selectedRange)] }

    func setSelectedRange(_ range: NSRange) {
        selectedRange = range
        delegate?.textViewDidChangeSelection?(self)
    }

    func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        delegate?.textView?(self, shouldChangeTextIn: range, replacementText: replacementString ?? "") ?? true
    }

    func didChangeText() {
        delegate?.textViewDidChange?(self)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        textStorage.replaceCharacters(in: replacementRange, with: text)
        selectedRange = NSRange(location: replacementRange.location + (text as NSString).length, length: 0)
        delegate?.textViewDidChange?(self)
    }
}

extension UIWindow {
    var backingScaleFactor: CGFloat { screen.scale }
}

final class NSScreen {
    static let main: NSScreen? = NSScreen()

    var backingScaleFactor: CGFloat { UITraitCollection.current.displayScale }
}

public enum NSWindingRule {
    case nonZero
    case evenOdd
}

extension UIBezierPath {
    public var windingRule: NSWindingRule {
        get { usesEvenOddFillRule ? .evenOdd : .nonZero }
        set { usesEvenOddFillRule = newValue == .evenOdd }
    }
}

final class NSGraphicsContext {
    private static var pushedContexts: [[CGContext]] = []

    let cgContext: CGContext

    init(cgContext: CGContext, flipped: Bool) {
        self.cgContext = cgContext
    }

    static func saveGraphicsState() {
        pushedContexts.append([])
    }

    static func restoreGraphicsState() {
        guard let level = pushedContexts.popLast() else { return }
        for context in level.reversed() {
            context.restoreGState()
            UIGraphicsPopContext()
        }
    }

    static var current: NSGraphicsContext? {
        get { UIGraphicsGetCurrentContext().map { NSGraphicsContext(cgContext: $0, flipped: true) } }
        set {
            guard let context = newValue?.cgContext else { return }
            if pushedContexts.isEmpty { pushedContexts.append([]) }
            context.saveGState()
            UIGraphicsPushContext(context)
            pushedContexts[pushedContexts.count - 1].append(context)
        }
    }
}

public struct NSFontTraitMask: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let italicFontMask = NSFontTraitMask(rawValue: 1)
    public static let boldFontMask = NSFontTraitMask(rawValue: 2)
}

public final class NSFontManager: @unchecked Sendable {
    public static let shared = NSFontManager()

    public func convert(_ font: UIFont, toSize size: CGFloat) -> UIFont {
        font.withSize(size)
    }

    public func convert(_ font: UIFont, toHaveTrait traits: NSFontTraitMask) -> UIFont {
        var symbolic = font.fontDescriptor.symbolicTraits
        if traits.contains(.boldFontMask) { symbolic.insert(.traitBold) }
        if traits.contains(.italicFontMask) { symbolic.insert(.traitItalic) }
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(symbolic) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}
#endif

#if os(iOS)
final class NSApplicationAppearanceSource {
    var effectiveAppearance: UITraitCollection { UITraitCollection.current }
}

let NSApp = NSApplicationAppearanceSource()

extension UITextView {
    var effectiveAppearance: UITraitCollection { traitCollection }
}

extension UIEdgeInsets {
    var width: CGFloat { left }
    var height: CGFloat { top }
}

extension NSAttributedString {
    func boundingRect(with size: CGSize, options: NSStringDrawingOptions) -> CGRect {
        boundingRect(with: size, options: options, context: nil)
    }
}

extension UIImage {
    convenience init(size: CGSize, flipped: Bool, drawingHandler: @escaping (CGRect) -> Bool) {
        let format = UIGraphicsImageRendererFormat.preferred()
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            _ = drawingHandler(CGRect(origin: .zero, size: size))
        }
        if let cgImage = rendered.cgImage {
            self.init(cgImage: cgImage, scale: rendered.scale, orientation: .up)
        } else {
            self.init()
        }
    }
}
#endif
