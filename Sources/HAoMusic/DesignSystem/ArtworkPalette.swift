import CoreGraphics
import SwiftUI

/// Dominant-color extraction for artwork-driven backgrounds
/// (kaset's ColorExtractor approach: tiny bitmap, saturation-weighted averages).
///
/// Review 2026-12-05: the old extractor averaged every vivid pixel into ONE
/// hue (weighted circular mean). A cover with two or three distinct colors —
/// gold + green + red on a holiday cover — averages them into a muddy brown,
/// because the hues cancel each other out. It also capped saturation at 0.72.
/// The samples are now clustered (k-means, k = 3) and the primary is the most
/// *vivid* cluster, not the average of all of them; the secondary is the
/// cluster furthest in hue, so the gradient actually spans the cover's colors.
struct ArtworkColors: Equatable {
    var primary: Color
    var secondary: Color
    /// Weighted mean brightness of the sampled pixels (0…1), before the
    /// floor below. Scrims scale with it so bright covers get a stronger
    /// scrim and dark covers keep the approved deep-blue wash.
    var brightness: CGFloat = 0.2

    static let fallback = ArtworkColors(
        primary: Color(red: 0.16, green: 0.16, blue: 0.20),
        secondary: Color(red: 0.09, green: 0.09, blue: 0.12),
        brightness: 0.2
    )
}

enum ArtworkPalette {
    private static var cache: [String: ArtworkColors] = [:]

    @MainActor
    static func extract(from image: PlatformImage, cacheKey: String) -> ArtworkColors {
        if let cached = cache[cacheKey] {
            return cached
        }
        let colors = compute(from: image)
        if cache.count > 200 { cache.removeAll() }
        cache[cacheKey] = colors
        return colors
    }

    // MARK: - Sampling

    private struct Sample {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let hue: CGFloat
        let saturation: CGFloat
        let value: CGFloat
        let weight: CGFloat
    }

    private struct Cluster {
        var r: CGFloat
        var g: CGFloat
        var b: CGFloat
        var weight: CGFloat
    }

    private struct Accumulator {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var weight: CGFloat = 0
    }

    private static func compute(from image: PlatformImage) -> ArtworkColors {
        guard let cgImage = image.cgImageRef else { return .fallback }
        let size = 10
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * size
        let bitsPerComponent = 8
        var rawData = [UInt8](repeating: 0, count: size * size * bytesPerPixel)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &rawData,
            width: size,
            height: size,
            bitsPerComponent: bitsPerComponent,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return .fallback }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var samples: [Sample] = []
        samples.reserveCapacity(size * size)
        for y in 0..<size {
            for x in 0..<size {
                let offset = (y * size + x) * bytesPerPixel
                let r = CGFloat(rawData[offset]) / 255.0
                let g = CGFloat(rawData[offset + 1]) / 255.0
                let b = CGFloat(rawData[offset + 2]) / 255.0
                let a = CGFloat(rawData[offset + 3]) / 255.0
                guard a > 0.1 else { continue }

                let color = hsv(r: r, g: g, b: b)
                // Weight vivid mid-brightness pixels highest.
                let weight = max(color.saturation * (1 - abs(color.value - 0.55)), 0.01)
                samples.append(
                    Sample(r: r, g: g, b: b,
                           hue: color.hue, saturation: color.saturation,
                           value: color.value, weight: weight)
                )
            }
        }
        guard !samples.isEmpty else { return .fallback }

        let clusters = cluster(samples, maximumCount: 3)
        guard !clusters.isEmpty else { return .fallback }

        // Primary: the cluster that carries the most vivid color, not the
        // mean of them all. Weight keeps huge flat areas from winning over a
        // smaller bright patch, saturation keeps gray backgrounds from
        // becoming the primary.
        var best: (cluster: Cluster, hue: CGFloat, saturation: CGFloat, value: CGFloat, score: CGFloat)?
        for cluster in clusters {
            let color = hsv(r: cluster.r, g: cluster.g, b: cluster.b)
            let score = cluster.weight * (0.25 + color.saturation * 0.75)
            if let current = best, score <= current.score { continue }
            best = (cluster, color.hue, color.saturation, color.value, score)
        }
        guard let primary = best else { return .fallback }

        // Secondary: the cluster furthest away in hue (circular distance), so
        // the gradient spans the cover instead of repeating one hue. Ties and
        // near-hue picks fall back to a small hue rotation, as before.
        var secondaryHue = primary.hue
        var secondarySaturation = primary.saturation
        var secondaryValue = primary.value
        var farthest: CGFloat = 0
        for cluster in clusters where cluster.r != primary.cluster.r
            || cluster.g != primary.cluster.g
            || cluster.b != primary.cluster.b {
            let color = hsv(r: cluster.r, g: cluster.g, b: cluster.b)
            let distance = hueDistance(primary.hue, color.hue)
            if distance > farthest {
                farthest = distance
                secondaryHue = color.hue
                secondarySaturation = color.saturation
                secondaryValue = color.value
            }
        }
        if farthest < 0.06 {
            secondaryHue = (primary.hue + 0.08).truncatingRemainder(dividingBy: 1)
        }

        let primaryColor = Color(
            hue: primary.hue,
            saturation: min(max(primary.saturation * 1.15, 0), 0.9),
            brightness: min(max(primary.value, 0.20), 0.5)
        )
        let secondaryColor = Color(
            hue: secondaryHue,
            saturation: min(max(secondarySaturation * 1.05, 0), 0.8),
            brightness: min(max(secondaryValue * 0.6, 0.12), 0.28)
        )

        let weightSum = samples.reduce(CGFloat(0)) { $0 + $1.weight }
        let meanBrightness = weightSum > 0
            ? samples.reduce(CGFloat(0)) { $0 + $1.value * $1.weight } / weightSum
            : 0.2

        return ArtworkColors(
            primary: primaryColor,
            secondary: secondaryColor,
            brightness: min(max(meanBrightness, 0), 1)
        )
    }

    // MARK: - Clustering

    /// Weighted k-means over the RGB samples. Three clusters are enough to
    /// keep a two-color cover from collapsing into one hue and cheap enough
    /// for a 100-pixel input.
    private static func cluster(_ samples: [Sample], maximumCount: Int) -> [Cluster] {
        let count = min(maximumCount, samples.count)
        guard count > 0 else { return [] }

        // Seeds: the heaviest samples that are far enough apart in RGB.
        var seeds: [Sample] = []
        for sample in samples.sorted(by: { $0.weight > $1.weight }) {
            if seeds.count == count { break }
            if seeds.allSatisfy({ rgbDistance($0, sample) > 0.16 }) {
                seeds.append(sample)
            }
        }
        if seeds.isEmpty, let first = samples.first { seeds = [first] }
        while seeds.count < count {
            seeds.append(seeds[seeds.count % seeds.count])
        }

        var centres = seeds.map { Cluster(r: $0.r, g: $0.g, b: $0.b, weight: 0) }
        for _ in 0..<8 {
            var sums = Array(repeating: Accumulator(), count: centres.count)
            for sample in samples {
                var bestIndex = 0
                var bestDistance = CGFloat.greatestFiniteMagnitude
                for (index, centre) in centres.enumerated() {
                    let dr = centre.r - sample.r
                    let dg = centre.g - sample.g
                    let db = centre.b - sample.b
                    let distance = dr * dr + dg * dg + db * db
                    if distance < bestDistance {
                        bestDistance = distance
                        bestIndex = index
                    }
                }
                sums[bestIndex].r += sample.r * sample.weight
                sums[bestIndex].g += sample.g * sample.weight
                sums[bestIndex].b += sample.b * sample.weight
                sums[bestIndex].weight += sample.weight
            }
            for index in centres.indices where sums[index].weight > 0 {
                let total = sums[index].weight
                centres[index] = Cluster(
                    r: sums[index].r / total,
                    g: sums[index].g / total,
                    b: sums[index].b / total,
                    weight: total
                )
            }
        }
        return centres.filter { $0.weight > 0 }
    }

    // MARK: - Color math

    private static func rgbDistance(_ a: Sample, _ b: Sample) -> CGFloat {
        let dr = a.r - b.r
        let dg = a.g - b.g
        let db = a.b - b.b
        return sqrt(dr * dr + dg * dg + db * db)
    }

    private static func hueDistance(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let raw = abs(a - b)
        return min(raw, 1 - raw)
    }

    private static func hsv(r: CGFloat, g: CGFloat, b: CGFloat)
        -> (hue: CGFloat, saturation: CGFloat, value: CGFloat) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let saturation: CGFloat = maxC == 0 ? 0 : delta / maxC
        var hue: CGFloat = 0
        if delta > 0.00001 {
            if r == maxC {
                hue = (g - b) / delta
            } else if g == maxC {
                hue = 2 + (b - r) / delta
            } else {
                hue = 4 + (r - g) / delta
            }
            hue /= 6.0
            if hue < 0 { hue += 1.0 }
        }
        return (hue, saturation, maxC)
    }
}
