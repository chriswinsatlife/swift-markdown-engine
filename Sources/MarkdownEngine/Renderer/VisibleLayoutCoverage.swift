#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import ObjectiveC

final class VisibleLayoutCoverage {
    private static var associationKey: UInt8 = 0

    private(set) var coveredEnd: Int?
    private(set) var earliestChange: Int?
    private var containerWidth: CGFloat = -1
    private weak var observedStorage: NSTextStorage?
    private var storageObserver: NSObjectProtocol?

    deinit {
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
    }

    static func existing(for textLayoutManager: NSTextLayoutManager) -> VisibleLayoutCoverage? {
        objc_getAssociatedObject(textLayoutManager, &associationKey) as? VisibleLayoutCoverage
    }

    static func attached(to textLayoutManager: NSTextLayoutManager) -> VisibleLayoutCoverage {
        if let coverage = existing(for: textLayoutManager) { return coverage }
        let coverage = VisibleLayoutCoverage()
        objc_setAssociatedObject(textLayoutManager, &associationKey, coverage, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return coverage
    }

    static func noteChange(in fragment: NSTextLayoutFragment) {
        guard let textLayoutManager = fragment.textLayoutManager, let coverage = existing(for: textLayoutManager),
              coverage.coveredEnd != nil else { return }
        let offset = textLayoutManager.offset(from: textLayoutManager.documentRange.location, to: fragment.rangeInElement.location)
        coverage.noteChange(at: offset)
    }

    func noteChange(at offset: Int) {
        let clamped = max(0, offset)
        earliestChange = min(earliestChange ?? clamped, clamped)
    }

    func noteFullLayout(storage: NSTextStorage?, containerWidth width: CGFloat, documentLength: Int) {
        observe(storage)
        earliestChange = nil
        containerWidth = width
        coveredEnd = documentLength
    }

    func walkStartOffset(storage: NSTextStorage?, containerWidth width: CGFloat) -> Int {
        observe(storage)
        let change = earliestChange
        earliestChange = nil
        guard width == containerWidth, let coveredEnd else {
            containerWidth = width
            self.coveredEnd = nil
            return 0
        }
        return max(0, min(coveredEnd, change ?? coveredEnd) - 1)
    }

    func finishWalk(coveredEnd end: Int) {
        coveredEnd = end
    }

    private func observe(_ storage: NSTextStorage?) {
        guard storage !== observedStorage else { return }
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
        storageObserver = nil
        observedStorage = storage
        coveredEnd = nil
        earliestChange = nil
        guard let storage else { return }
        storageObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { [weak self] notification in
            guard let self, let edited = notification.object as? NSTextStorage else { return }
            let range = edited.editedRange
            self.noteChange(at: range.location == NSNotFound ? 0 : range.location)
        }
    }
}
