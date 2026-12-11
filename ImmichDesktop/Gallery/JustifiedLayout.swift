import Foundation

/// Breaks a run of thumbnails into rows of equal height that fill the container
/// width, the way the Immich web timeline does. Pure geometry, no UI.
enum JustifiedLayout {
    struct Row: Equatable {
        /// Indices of the items in this row.
        let range: Range<Int>
        let height: Double
        /// One width per item in `range`.
        let widths: [Double]
    }

    /// Extreme panoramas and slivers are clamped so one image cannot squash or
    /// stretch a whole row.
    static let ratioRange = 0.25...4.0

    /// Rows are closed as soon as they reach the container width, choosing whichever
    /// of "with" or "without" the last item lands closer to `targetHeight`.
    /// The last row keeps the target height and is left-aligned.
    /// A missing or invalid aspect ratio (unknown size) is laid out as a square.
    static func rows(aspectRatios: [Double?], width: Double, targetHeight: Double,
                     spacing: Double = 0) -> [Row] {
        guard width > 0, targetHeight > 0, !aspectRatios.isEmpty else { return [] }
        let ratios = aspectRatios.map(sanitized)
        var rows: [Row] = []
        var start = 0
        var sum = 0.0

        func height(_ ratioSum: Double, count: Int) -> Double {
            (width - spacing * Double(count - 1)) / ratioSum
        }
        func close(_ end: Int, _ ratioSum: Double, _ rowHeight: Double) {
            rows.append(Row(range: start..<end, height: rowHeight,
                            widths: ratios[start..<end].map { $0 * rowHeight }))
            start = end
            sum = 0
        }

        var i = 0
        while i < ratios.count {
            sum += ratios[i]
            let count = i - start + 1
            let full = height(sum, count: count)
            guard full <= targetHeight else { i += 1; continue }
            if count > 1 {
                let previousSum = sum - ratios[i]
                let without = height(previousSum, count: count - 1)
                if without - targetHeight < targetHeight - full {
                    // Leave item i for the next row and look at it again there.
                    close(i, previousSum, without)
                    continue
                }
            }
            close(i + 1, sum, full)
            i += 1
        }
        if start < ratios.count {
            let rowHeight = min(targetHeight, height(sum, count: ratios.count - start))
            close(ratios.count, sum, rowHeight)
        }
        return rows
    }

    private static func sanitized(_ ratio: Double?) -> Double {
        guard let ratio, ratio.isFinite, ratio > 0 else { return 1 }
        return min(max(ratio, ratioRange.lowerBound), ratioRange.upperBound)
    }
}
