import AppKit
import Vision

// All rectangles use the viewer's flipped, point-sized coordinate space.
struct ChromeAnchor {
    let text: String
    let center: CGPoint
}

struct IconSample {
    let center: CGPoint
    let pixels: [UInt8]

    static func grayscale(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 144)
        bytes.withUnsafeMutableBytes { pointer in
            let context = CGContext(data: pointer.baseAddress, width: 12, height: 12, bitsPerComponent: 8,
                                    bytesPerRow: 12, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        return bytes
    }

    func matches(_ image: CGImage, offset: CGFloat, dx: CGFloat = 0) -> Bool {
        let rect = CGRect(x: center.x + dx - 8, y: center.y + offset - 8, width: 16, height: 16)
        guard rect.minX >= 0, rect.minY >= 0, rect.maxY <= CGFloat(image.height), let crop = image.cropping(to: rect) else { return false }
        let actual = Self.grayscale(crop)
        let mean = pixels.reduce(0) { $0 + Int($1) } / pixels.count
        let other = actual.reduce(0) { $0 + Int($1) } / actual.count
        let contrast = pixels.reduce(0) { $0 + abs(Int($1) - mean) }
        let error = zip(actual, pixels).reduce(0) { $0 + abs(Int($1.0) - other - Int($1.1) + mean) }
        return contrast > 144 * 14 && error < contrast / 2
    }
}

enum ChromeFault: Hashable { case top, left }

enum VisualChrome {
    static func words(_ image: CGImage, region: CGRect, leadingEdge: Bool = false) throws -> [ChromeAnchor] {
        guard let strip = image.cropping(to: region) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.01
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: strip).perform([request])
        return (request.results ?? []).compactMap {
            guard let text = $0.topCandidates(1).first, text.confidence >= 0.5 else { return nil }
            let box = $0.boundingBox
            return ChromeAnchor(text: text.string, center: CGPoint(x: region.minX + (leadingEdge ? box.minX : box.midX) * region.width,
                                                                    y: region.minY + (1 - box.midY) * region.height))
        }
    }

    static func displaced(_ expected: [ChromeAnchor], observed: [ChromeAnchor], hidden: Bool, horizontal: Bool) -> Bool {
        var matches = Set<String>()
        var offsets = [CGFloat]()
        for anchor in expected {
            let key = anchor.text.lowercased().prefix(12)
            guard key.count >= 6, !matches.contains(String(key)) else { continue }
            let candidates = observed.filter { $0.text.lowercased().contains(key) &&
                (horizontal ? abs($0.center.x - anchor.center.x) < 85 : abs($0.center.y - anchor.center.y) < 85) }
            guard candidates.count == 1, let hit = candidates.first else { continue }
            matches.insert(String(key))
            offsets.append(horizontal ? hit.center.y - anchor.center.y : hit.center.x - anchor.center.x)
        }
        return offsets.contains { offset in
            (hidden || abs(offset) > 14) && offsets.filter { abs($0 - offset) < 8 }.count >= 2
        }
    }
}
