import SwiftUI

/// Web-style timeline scrubber on the gallery's right edge: the whole library's
/// months stacked top (newest) to bottom, each as tall as its share of photos.
/// Hovering names the month; clicking re-anchors the timeline there.
struct TimelineScrubber: View {
    static let width: CGFloat = 56

    /// Newest first, as `GalleryViewModel.yearGroups` provides them.
    let years: [GalleryViewModel.YearGroup]
    /// Month of the topmost visible row, marked on the track.
    let currentMonth: String?
    /// Month key to jump to, or nil for the latest photos.
    let onSelect: (String?) -> Void

    @State private var hoverY: CGFloat?

    private struct Segment {
        let id: String       // "2025-06"
        let label: String    // "June 2025"
        let minY: CGFloat
        let maxY: CGFloat
    }

    private static let minimumLabelGap: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let segments = Self.segments(years, height: geo.size.height)
            ZStack(alignment: .topLeading) {
                ForEach(Self.yearLabels(segments), id: \.year) { label in
                    Text(label.year)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .position(x: Self.width / 2, y: label.y + 6)
                }
                if let current = segments.first(where: { $0.id == currentMonth }) {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 20, height: 3)
                        .position(x: Self.width - 14, y: current.minY + 1.5)
                }
                if let hoverY, let segment = Self.segment(at: hoverY, in: segments) {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: Self.width, height: 1)
                        .position(x: Self.width / 2, y: hoverY)
                    Text(segment.label)
                        .font(.caption.weight(.medium))
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        // Right-aligned against the track, extending over the grid.
                        .frame(width: 160, alignment: .trailing)
                        .position(x: Self.width - 80 - 6, y: max(12, hoverY - 16))
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverY = point.y
                case .ended: hoverY = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { value in
                guard let segment = Self.segment(at: value.location.y, in: segments) else { return }
                onSelect(segment.id == segments.first?.id ? nil : segment.id)
            })
            .accessibilityElement()
            .accessibilityLabel("Timeline")
            .accessibilityHint("Click a position to jump to that month")
        }
        .frame(width: Self.width)
    }

    private static func segments(_ years: [GalleryViewModel.YearGroup], height: CGFloat) -> [Segment] {
        let months = years.flatMap { year in year.months.map { (year: year.id, month: $0) } }
        let total = months.reduce(0) { $0 + $1.month.count }
        guard total > 0, height > 0 else { return [] }
        var y: CGFloat = 0
        return months.map { entry in
            let h = height * CGFloat(entry.month.count) / CGFloat(total)
            defer { y += h }
            return Segment(id: entry.month.id, label: "\(entry.month.title) \(entry.year)",
                           minY: y, maxY: y + h)
        }
    }

    private static func segment(at y: CGFloat, in segments: [Segment]) -> Segment? {
        segments.first { y < $0.maxY } ?? segments.last
    }

    /// One label at the top of each year, skipping years too close to the previous label.
    private static func yearLabels(_ segments: [Segment]) -> [(year: String, y: CGFloat)] {
        var labels: [(year: String, y: CGFloat)] = []
        var seen = Set<String>()
        for segment in segments {
            let year = String(segment.id.prefix(4))
            guard seen.insert(year).inserted else { continue }
            if let last = labels.last, segment.minY - last.y < minimumLabelGap { continue }
            labels.append((year, segment.minY))
        }
        return labels
    }
}
