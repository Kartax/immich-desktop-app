import SwiftUI
import MapKit

/// Immich's memories ("On this day" and the like), newest first.
struct MemoriesView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    @State private var memories: [ImmichMemory]?
    @State private var failure: String?

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load Memories", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let memories, memories.isEmpty {
                ContentUnavailableView("No Memories Yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Immich creates memories from photos taken on this day in earlier years."))
            } else if let memories {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 18)], spacing: 22) {
                        ForEach(memories) { memory in
                            let title = Self.title(for: memory)
                            Button {
                                onOpen(GalleryCollection(source: .assets(ids: memory.assets.map(\.id)), title: title))
                            } label: {
                                CoverTile(loader: loader, assetID: memory.assets.first?.id, title: title,
                                          subtitle: "\(memory.assets.count) \(memory.assets.count == 1 ? "item" : "items")")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(20)
                }
            } else {
                ProgressView("Loading Memories…")
            }
        }
        .task { await load() }
    }

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            memories = try await client.memories()
                .filter { !$0.assets.isEmpty }
                .sorted { $0.memoryAt > $1.memoryAt }
        } catch {
            failure = error.localizedDescription
        }
    }

    /// "3 years ago · Dec 10" for on-this-day memories, else the memory's date.
    static func title(for memory: ImmichMemory, now: Date = Date()) -> String {
        let date = AssetEditDates.parse(memory.memoryAt)
        let day = date.map { $0.formatted(.dateTime.month(.abbreviated).day()) }
        if let year = memory.data?.year {
            let years = Calendar.current.component(.year, from: now) - year
            let ago = years == 1 ? "1 year ago" : "\(years) years ago"
            return [ago, day].compactMap { $0 }.joined(separator: " · ")
        }
        return date?.formatted(date: .abbreviated, time: .omitted) ?? "Memory"
    }
}

enum AssetEditDates {
    static func parse(_ string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: string)
    }
}

/// Every geotagged photo on a map. Nearby markers merge into one bubble per grid
/// cell of the visible region; clicking a bubble lists its photos.
struct PhotoMapView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    @State private var markers: [ImmichMapMarker]?
    @State private var failure: String?
    @State private var region: MKCoordinateRegion?
    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load the Map", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let markers, markers.isEmpty {
                ContentUnavailableView("No Photos with a Location", systemImage: "map")
            } else if let markers {
                Map(position: $position) {
                    ForEach(MapClusters.clusters(markers, in: region)) { cluster in
                        Annotation("", coordinate: cluster.coordinate) {
                            Button {
                                onOpen(GalleryCollection(source: .assets(ids: cluster.ids), title: cluster.title))
                            } label: {
                                ClusterBubble(loader: loader, cluster: cluster)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { region = $0.region }
            } else {
                ProgressView("Loading the Map…")
            }
        }
        .task { await load() }
    }

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            markers = try await client.mapMarkers()
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct ClusterBubble: View {
    let loader: ThumbnailLoader
    let cluster: MapClusters.Cluster

    var body: some View {
        AsyncTileImage { try await loader.image(for: cluster.ids[0]) }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.white, lineWidth: 2))
            .overlay(alignment: .topTrailing) {
                if cluster.ids.count > 1 {
                    Text("\(cluster.ids.count)")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 8, y: -8)
                }
            }
            .shadow(radius: 2)
    }
}

/// Grid clustering of map markers, so a whole library stays responsive on the map.
enum MapClusters {
    struct Cluster: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let ids: [String]
        let title: String
    }

    /// Cells are 1/8 of the visible span; without a region yet, the whole world.
    static func clusters(_ markers: [ImmichMapMarker], in region: MKCoordinateRegion?,
                         cellsAcross: Double = 8) -> [Cluster] {
        let latStep = max((region?.span.latitudeDelta ?? 180) / cellsAcross, 0.0005)
        let lonStep = max((region?.span.longitudeDelta ?? 360) / cellsAcross, 0.0005)
        var cells: [String: [ImmichMapMarker]] = [:]
        var order: [String] = []
        for marker in markers {
            let key = "\(Int((marker.lat / latStep).rounded(.down))):\(Int((marker.lon / lonStep).rounded(.down)))"
            if cells[key] == nil { order.append(key) }
            cells[key, default: []].append(marker)
        }
        return order.map { key in
            let members = cells[key]!
            let lat = members.map(\.lat).reduce(0, +) / Double(members.count)
            let lon = members.map(\.lon).reduce(0, +) / Double(members.count)
            let place = members.first { $0.city != nil }.map { [$0.city, $0.country].compactMap { $0 }.joined(separator: ", ") }
            return Cluster(id: key, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                           ids: members.map(\.id), title: place ?? "Map")
        }
    }
}
