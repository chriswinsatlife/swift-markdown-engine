#if canImport(DataDetection)
import DataDetection
import Foundation

@available(macOS 26.0, iOS 26.0, *)
enum SystemDataDetection {
    static func matches(in text: String, types: DetectedLinkTypes) async -> [(range: NSRange, url: URL)] {
        let matchTypes = types.systemMatchTypes
        guard !matchTypes.isEmpty else { return [] }
        var found: [(range: NSRange, url: URL)] = []
        for await match in text.dataDetectorMatches(matchTypes) {
            guard match.preferredHighlightStyle != .hidden,
                  let range = match.range,
                  let url = linkURL(for: match.details) else { continue }
            found.append((NSRange(range, in: text), url))
        }
        return found
    }

    static func linkURL(for details: DataDetector.Match.SemanticDetails) -> URL? {
        switch details {
        case .flightNumber(let flight):
            return MarkdownASTStyler.flightStatusURL(airlineCode: flight.airlineCode, flightNumber: flight.flightNumber)
        case .shipmentTrackingNumber(let shipment):
            return shipment.trackingURL
        default:
            return nil
        }
    }
}

@available(macOS 26.0, iOS 26.0, *)
extension DetectedLinkTypes {
    var systemMatchTypes: DataDetector.MatchType {
        var types: DataDetector.MatchType = []
        if contains(.flightNumbers) { types.insert(.flightNumber) }
        if contains(.shipmentTrackingNumbers) { types.insert(.shipmentTrackingNumber) }
        return types
    }
}
#endif
