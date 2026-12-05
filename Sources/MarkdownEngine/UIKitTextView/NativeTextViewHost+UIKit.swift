#if os(iOS)
import UIKit

public final class NativeTextViewHost: UIView {
    public let textView: NativeTextView
    var fitsContent = false {
        didSet {
            guard fitsContent != oldValue else { return }
            textView.panGestureRecognizer.isEnabled = !fitsContent
            textView.showsVerticalScrollIndicator = !fitsContent
            textView.scrollsToTop = !fitsContent
            attachEnclosingScrollView()
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }

    private weak var enclosingScrollView: UIScrollView?
    private var enclosingObservations: [NSKeyValueObservation] = []
    private var contentSizeObservation: NSKeyValueObservation?
    private var isPositioningWindow = false
    private var laidOutWidth: CGFloat = -1
    private var reportedHeight: CGFloat = -1

    init(textView: NativeTextView) {
        self.textView = textView
        super.init(frame: .zero)
        textView.isScrollEnabled = true
        textView.contentInsetAdjustmentBehavior = .never
        textView.alwaysBounceVertical = false
        addSubview(textView)
        contentSizeObservation = textView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.contentSizeChanged() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var intrinsicContentSize: CGSize {
        fitsContent ? CGSize(width: UIView.noIntrinsicMetric, height: contentHeight) : CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    var contentHeight: CGFloat {
        ceil(textView.contentSize.height)
    }

    func fittingHeight(for width: CGFloat) -> CGFloat {
        prepareLayout(width: width)
        return contentHeight
    }

    func documentDidReload() {
        laidOutWidth = -1
        prepareLayout(width: bounds.width)
        positionWindow()
    }

    private func prepareLayout(width: CGFloat) {
        guard width > 0, width.isFinite, abs(width - laidOutWidth) > 0.5 else { return }
        laidOutWidth = width
        if abs(textView.frame.width - width) > 0.5 {
            textView.frame.size.width = width
        }
        guard fitsContent, let layoutManager = textView.textLayoutManager else { return }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        textView.layoutIfNeeded()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        attachEnclosingScrollView()
        setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        prepareLayout(width: bounds.width)
        positionWindow()
    }

    private func attachEnclosingScrollView() {
        enclosingObservations = []
        enclosingScrollView = nil
        guard fitsContent, window != nil else { return }
        var ancestor = superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scrollView = ancestor as? UIScrollView else { return }
        enclosingScrollView = scrollView
        let reposition: (UIScrollView) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.positionWindow() }
        }
        enclosingObservations = [
            scrollView.observe(\.contentOffset, options: []) { scrollView, _ in reposition(scrollView) },
            scrollView.observe(\.bounds, options: []) { scrollView, _ in reposition(scrollView) },
            scrollView.observe(\.contentInset, options: []) { scrollView, _ in reposition(scrollView) },
        ]
    }

    private func visibleRegion() -> CGRect {
        guard fitsContent, let scrollView = enclosingScrollView else { return bounds }
        let visible = scrollView.convert(scrollView.bounds, to: self)
        let region = bounds.intersection(visible)
        if region.isNull || region.height < 1 {
            let anchor = min(max(visible.minY, 0), max(bounds.height - 1, 0))
            return CGRect(x: 0, y: anchor, width: bounds.width, height: 1)
        }
        return CGRect(x: 0, y: region.minY, width: bounds.width, height: region.height)
    }

    private func obscuredInsets(for region: CGRect) -> UIEdgeInsets {
        guard fitsContent, let scrollView = enclosingScrollView else { return .zero }
        let visible = scrollView.convert(scrollView.bounds.inset(by: scrollView.adjustedContentInset), to: self)
        let top = max(0, min(region.height, visible.minY - region.minY))
        let bottom = max(0, min(region.height - top, region.maxY - visible.maxY))
        return UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    func positionWindow() {
        guard !isPositioningWindow else { return }
        isPositioningWindow = true
        defer { isPositioningWindow = false }
        guard fitsContent else {
            if textView.frame != bounds { textView.frame = bounds }
            return
        }
        let region = visibleRegion()
        if textView.frame != region { textView.frame = region }
        let insets = obscuredInsets(for: region)
        if textView.contentInset != insets {
            textView.contentInset = insets
            textView.verticalScrollIndicatorInsets = insets
        }
        let offset = CGPoint(x: 0, y: region.minY)
        if textView.contentOffset != offset { textView.contentOffset = offset }
    }

    func textViewDidScroll() {
        guard fitsContent, !isPositioningWindow, let scrollView = enclosingScrollView else { return }
        let delta = textView.contentOffset.y - textView.frame.minY
        guard abs(delta) > 0.5 else { return }
        let inset = scrollView.adjustedContentInset
        let lowest = -inset.top
        let highest = max(lowest, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        let target = min(max(scrollView.contentOffset.y + delta, lowest), highest)
        isPositioningWindow = true
        textView.contentOffset = CGPoint(x: 0, y: textView.frame.minY)
        isPositioningWindow = false
        if abs(target - scrollView.contentOffset.y) > 0.5 {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
        }
        positionWindow()
    }

    private func contentSizeChanged() {
        guard fitsContent else { return }
        let height = contentHeight
        guard abs(height - reportedHeight) > 0.5 else { return }
        reportedHeight = height
        invalidateIntrinsicContentSize()
    }
}
#endif
