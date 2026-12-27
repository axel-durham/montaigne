import Foundation
import UIKit

/// Extracts a warm, expressive palette from an article or book cover using k-means clustering.
/// Follows Celine Nguyen's Montaigne color strategy: ignores near-white, near-black, and grayscale
/// pixels unless the image itself is predominantly monochrome.
actor ColorExtractor {
    static let shared = ColorExtractor()

    struct ExtractedPalette: Sendable {
        let primaryHex: String
        let secondaryHex: String
        let allHexes: [String]
    }

    private var urlCache: [String: ExtractedPalette] = [:]

    func palette(forImageURL urlString: String?, fallbackHex: String = "#8C5E47") async -> ExtractedPalette {
        guard let urlString, let url = URL(string: urlString) else {
            return Self.fallbackPalette(from: fallbackHex)
        }
        if let cached = urlCache[urlString] {
            return cached
        }

        do {
            let data: Data
            if let localFile = LocalCoverStore.resolveLocalFileURL(from: urlString) {
                data = try Data(contentsOf: localFile)
            } else if url.isFileURL {
                data = try Data(contentsOf: url)
            } else {
                var request = URLRequest(url: url)
                request.timeoutInterval = 10
                let (fetched, _) = try await URLSession.shared.data(for: request)
                data = fetched
            }
            guard let image = UIImage(data: data), let cgImage = image.cgImage else {
                return Self.fallbackPalette(from: fallbackHex)
            }
            let extracted = extractKMeansPalette(from: cgImage, fallbackHex: fallbackHex)
            urlCache[urlString] = extracted
            return extracted
        } catch {
            return Self.fallbackPalette(from: fallbackHex)
        }
    }

    func extractKMeansPalette(from cgImage: CGImage, k: Int = 5, fallbackHex: String = "#8C5E47") -> ExtractedPalette {
        let sampleSize = 48
        let bytesPerPixel = 4
        let bytesPerRow = sampleSize * bytesPerPixel
        var rawData = [UInt8](repeating: 0, count: sampleSize * sampleSize * bytesPerPixel)

        guard let context = CGContext(
            data: &rawData,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return Self.fallbackPalette(from: fallbackHex)
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        struct RGBPoint {
            var r: Double
            var g: Double
            var b: Double
            var saturation: Double
            var brightness: Double
        }

        var chromaticPoints: [RGBPoint] = []
        var allVisiblePoints: [RGBPoint] = []

        for idx in stride(from: 0, to: rawData.count, by: bytesPerPixel) {
            let alpha = Double(rawData[idx + 3]) / 255.0
            if alpha < 0.5 { continue }

            let r = Double(rawData[idx]) / 255.0
            let g = Double(rawData[idx + 1]) / 255.0
            let b = Double(rawData[idx + 2]) / 255.0

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let brightness = maxC
            let saturation = maxC == 0 ? 0 : delta / maxC

            let pt = RGBPoint(r: r, g: g, b: b, saturation: saturation, brightness: brightness)
            allVisiblePoints.append(pt)

            let isNearWhite = brightness > 0.92 && saturation < 0.14
            let isNearBlack = brightness < 0.11
            let isGrayscale = saturation < 0.14
            if !isNearWhite && !isNearBlack && !isGrayscale {
                chromaticPoints.append(pt)
            }
        }

        // If the image is predominantly black-and-white, allow mid-tone monochrome pixels.
        let usePoints: [RGBPoint]
        if Double(chromaticPoints.count) >= Double(max(1, allVisiblePoints.count)) * 0.08 && chromaticPoints.count >= k {
            usePoints = chromaticPoints
        } else {
            let midtones = allVisiblePoints.filter { $0.brightness >= 0.16 && $0.brightness <= 0.86 }
            usePoints = midtones.isEmpty ? allVisiblePoints : midtones
        }

        guard !usePoints.isEmpty else {
            return Self.fallbackPalette(from: fallbackHex)
        }

        let clusterCount = min(k, usePoints.count)
        let strideStep = max(1, usePoints.count / clusterCount)
        var centroids: [(r: Double, g: Double, b: Double)] = (0..<clusterCount).map { i in
            let p = usePoints[min(i * strideStep, usePoints.count - 1)]
            return (p.r, p.g, p.b)
        }

        var assignments = [Int](repeating: 0, count: usePoints.count)

        for _ in 0..<10 {
            var changed = false
            for (index, p) in usePoints.enumerated() {
                var bestCluster = 0
                var bestDistance = Double.greatestFiniteMagnitude
                for (cIdx, c) in centroids.enumerated() {
                    let dr = p.r - c.r
                    let dg = p.g - c.g
                    let db = p.b - c.b
                    let dist = dr * dr + dg * dg + db * db
                    if dist < bestDistance {
                        bestDistance = dist
                        bestCluster = cIdx
                    }
                }
                if assignments[index] != bestCluster {
                    assignments[index] = bestCluster
                    changed = true
                }
            }

            var sumR = [Double](repeating: 0, count: clusterCount)
            var sumG = [Double](repeating: 0, count: clusterCount)
            var sumB = [Double](repeating: 0, count: clusterCount)
            var counts = [Int](repeating: 0, count: clusterCount)

            for (index, p) in usePoints.enumerated() {
                let c = assignments[index]
                sumR[c] += p.r
                sumG[c] += p.g
                sumB[c] += p.b
                counts[c] += 1
            }

            for c in 0..<clusterCount where counts[c] > 0 {
                let n = Double(counts[c])
                centroids[c] = (sumR[c] / n, sumG[c] / n, sumB[c] / n)
            }

            if !changed { break }
        }

        var clusterCounts = [Int](repeating: 0, count: clusterCount)
        for c in assignments { clusterCounts[c] += 1 }

        // Rank clusters by visual presence (size + gentle saturation preference)
        let ranked = (0..<clusterCount)
            .filter { clusterCounts[$0] > 0 }
            .map { c -> (hex: String, score: Double) in
                let col = centroids[c]
                let maxC = max(col.r, col.g, col.b)
                let minC = min(col.r, col.g, col.b)
                let sat = maxC == 0 ? 0 : (maxC - minC) / maxC
                let proportion = Double(clusterCounts[c]) / Double(usePoints.count)
                let score = proportion * (0.55 + sat * 0.9)
                return (Self.hexString(r: col.r, g: col.g, b: col.b), score)
            }
            .sorted { $0.score > $1.score }

        let hexes = ranked.map(\.hex)
        guard let first = hexes.first else {
            return Self.fallbackPalette(from: fallbackHex)
        }
        let second = hexes.dropFirst().first ?? first
        return ExtractedPalette(primaryHex: first, secondaryHex: second, allHexes: hexes)
    }

    static func hexString(r: Double, g: Double, b: Double) -> String {
        let ri = max(0, min(255, Int((r * 255.0).rounded())))
        let gi = max(0, min(255, Int((g * 255.0).rounded())))
        let bi = max(0, min(255, Int((b * 255.0).rounded())))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    static func fallbackPalette(from hex: String) -> ExtractedPalette {
        ExtractedPalette(primaryHex: hex, secondaryHex: "#D9C9BA", allHexes: [hex, "#D9C9BA"])
    }
}
