import Foundation

/// Moves the gallery's keyboard cursor through justified rows, whose tiles
/// have different widths, so "up" and "down" pick the tile that sits most
/// directly above or below rather than the one at the same index.
enum GridNavigation {
    enum Direction { case left, right, up, down }

    struct Tile: Equatable {
        let id: String
        let minX: Double
        let maxX: Double
        var midX: Double { (minX + maxX) / 2 }
    }

    /// The tile to move to from `id`, or nil at an edge or when `id` is not laid out.
    /// Left and right follow reading order across rows; up and down stay in their column.
    static func move(from id: String, _ direction: Direction, rows: [[Tile]]) -> String? {
        guard let rowIndex = rows.firstIndex(where: { $0.contains { $0.id == id } }),
              let tileIndex = rows[rowIndex].firstIndex(where: { $0.id == id }) else { return nil }
        switch direction {
        case .left, .right:
            let flat = rows.flatMap { $0 }
            guard let position = flat.firstIndex(where: { $0.id == id }) else { return nil }
            let next = position + (direction == .left ? -1 : 1)
            return flat.indices.contains(next) ? flat[next].id : nil
        case .up, .down:
            let target = rowIndex + (direction == .up ? -1 : 1)
            guard rows.indices.contains(target), !rows[target].isEmpty else { return nil }
            let x = rows[rowIndex][tileIndex].midX
            return rows[target].min { distance(x, to: $0) < distance(x, to: $1) }?.id
        }
    }

    /// Zero when `x` falls inside the tile, so the tile directly above or below wins.
    private static func distance(_ x: Double, to tile: Tile) -> Double {
        if x < tile.minX { return tile.minX - x }
        if x > tile.maxX { return x - tile.maxX }
        return 0
    }
}
