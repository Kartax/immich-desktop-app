import XCTest
@testable import ImmichDesktop

@MainActor
final class GalleryViewModelTests: XCTestCase {
    func testInitialLoadStartsInAllPhotosAndFetchesOnlyOnePage() async throws {
        let fixture = try Fixture([
            .get("/api/timeline/buckets"): .json([]),
            .search(.init()): .page(["timeline-new", "timeline-old"], next: 2),
        ])
        let model = fixture.model

        await model.initialLoad()

        XCTAssertEqual(model.destination, .allPhotos)
        XCTAssertEqual(model.assets.map(\.id), ["timeline-new", "timeline-old"])
        guard case .loaded = model.phase else { return XCTFail("Expected a loaded timeline") }
        XCTAssertEqual(fixture.server.searches, [.init()])
    }

    func testMonthJumpClearsSelectionAndReturningToAllPhotosRestoresLatestTimeline() async throws {
        let latest = GallerySearch()
        let december = GallerySearch(takenBefore: "2025-01-01T00:00:00.000Z")
        let olderDecember = GallerySearch(page: 2, takenBefore: "2025-01-01T00:00:00.000Z")
        let fixture = try Fixture([
            .search(latest): .page(["latest-photo"]),
            .search(december): .page(["december-photo"], next: 2),
            .search(olderDecember): .page(["older-december-photo"]),
            .get("/api/people"): .json(["people": []]),
        ])
        let model = fixture.model
        await model.initialLoad()
        model.toggleSelection(of: "latest-photo", withShift: false)
        XCTAssertEqual(model.selectedAssetIDs, ["latest-photo"])

        await model.jump(toMonth: "2024-12")
        XCTAssertEqual(model.destination, .allPhotos)
        XCTAssertEqual(model.assets.map(\.id), ["december-photo"])
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertEqual(fixture.server.searches, [latest, december])

        let first = try XCTUnwrap(model.assets.last)
        await model.loadMoreIfNeeded(after: first)
        XCTAssertEqual(model.assets.map(\.id), ["december-photo", "older-december-photo"])

        await model.navigate(to: .people)
        await model.jump(toMonth: "2024-12")
        XCTAssertEqual(model.destination, .people)
        await model.navigate(to: .allPhotos)

        XCTAssertEqual(model.assets.map(\.id), ["latest-photo"])
        XCTAssertEqual(fixture.server.searches, [latest, december, olderDecember, latest])
    }

    func testPeopleShowsOnlyVisibleNamedPeopleAndOpensTheirAssets() async throws {
        let fixture = try Fixture([
            .get("/api/people"): .json(["people": [
                ["id": "person-ada", "name": "Ada", "isHidden": false],
                ["id": "person-june", "name": "June"],
                ["id": "person-hidden", "name": "Hidden", "isHidden": true],
                ["id": "person-blank", "name": "", "isHidden": false],
                ["id": "person-unnamed", "isHidden": false],
            ]]),
            .search(.init(personIDs: ["person-ada"])): .page(["ada-portrait"]),
        ])
        let model = fixture.model
        await model.initialLoad()

        await model.navigate(to: .people)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Ada", "June"])
        XCTAssertEqual(fixture.server.searches, [.init()])
        let ada = try XCTUnwrap(model.entries.first { $0.title == "Ada" })
        XCTAssertEqual(ada.destination, .person(id: "person-ada", name: "Ada"))

        await model.navigate(to: ada.destination)
        XCTAssertEqual(model.assets.map(\.id), ["ada-portrait"])

        await model.goBack()
        XCTAssertEqual(model.destination, .people)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Ada", "June"])
    }

    func testPlacesDistinguishesSameNamedCitiesAndBackRetracesTheHierarchy() async throws {
        let unitedStatesName = "United States & Territories + Islands"
        let fixture = try Fixture([
            .suggestions("country"): .json([unitedStatesName, "Canada"]),
            .suggestions("city", country: "Canada"): .json(["Vancouver", "Toronto"]),
            .suggestions("city", country: unitedStatesName): .json(["Vancouver", "Seattle"]),
            .search(.init(country: "Canada", city: "Vancouver")): .page(["vancouver-bc"]),
            .search(.init(country: unitedStatesName, city: "Vancouver")): .page(["vancouver-wa"]),
        ])
        let model = fixture.model
        await model.initialLoad()

        await model.navigate(to: .places)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Canada", unitedStatesName])
        let canada = try XCTUnwrap(model.entries.first { $0.title == "Canada" })
        XCTAssertEqual(canada.destination, .country("Canada"))
        await model.navigate(to: canada.destination)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Toronto", "Vancouver"])
        XCTAssertEqual(fixture.server.searches, [.init()])
        let vancouverBC = try XCTUnwrap(model.entries.first { $0.title == "Vancouver" })
        XCTAssertEqual(vancouverBC.destination, .city(country: "Canada", city: "Vancouver"))
        await model.navigate(to: vancouverBC.destination)
        XCTAssertEqual(model.assets.map(\.id), ["vancouver-bc"])

        await model.goBack()
        XCTAssertEqual(model.destination, .country("Canada"))
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Toronto", "Vancouver"])
        await model.goBack()
        XCTAssertEqual(model.destination, .places)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Canada", unitedStatesName])

        let unitedStates = try XCTUnwrap(model.entries.first { $0.title == unitedStatesName })
        await model.navigate(to: unitedStates.destination)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Seattle", "Vancouver"])
        let vancouverWA = try XCTUnwrap(model.entries.first { $0.title == "Vancouver" })
        XCTAssertEqual(vancouverWA.destination, .city(country: unitedStatesName, city: "Vancouver"))
        await model.navigate(to: vancouverWA.destination)
        XCTAssertEqual(model.assets.map(\.id), ["vancouver-wa"])

        await model.navigate(to: .places)
        XCTAssertEqual(model.destination, .places)
        XCTAssertEqual(model.entries.map(\.title).sorted(), ["Canada", unitedStatesName])
    }

    func testAlbumIncludesArchivedAssetsAndKeepsSelectionAcrossDemandPaging() async throws {
        let first = GallerySearch(visibility: nil, albumIDs: ["album-trip"])
        let second = GallerySearch(page: 2, visibility: nil, albumIDs: ["album-trip"])
        let fixture = try Fixture([
            .get("/api/albums"): .json([["id": "album-trip", "albumName": "Road Trip", "assetCount": 3]]),
            .search(first): .page(["album-first", "album-shared"], next: 2),
            .search(second): .page(["album-shared", "album-archived"]),
        ])
        let model = fixture.model
        await model.initialLoad()

        await model.navigate(to: .albums)
        XCTAssertEqual(model.entries.map(\.title), ["Road Trip"])
        XCTAssertEqual(fixture.server.searches, [.init()])
        let album = try XCTUnwrap(model.entries.first)
        XCTAssertEqual(album.destination, .album(id: "album-trip", name: "Road Trip"))
        await model.navigate(to: album.destination)
        XCTAssertEqual(model.assets.map(\.id), ["album-first", "album-shared"])
        XCTAssertEqual(fixture.server.searches, [.init(), first])
        model.toggleSelection(of: "album-first", withShift: false)

        let lastOnFirstPage = try XCTUnwrap(model.assets.last)
        await model.loadMoreIfNeeded(after: lastOnFirstPage)
        XCTAssertEqual(model.assets.map(\.id), ["album-first", "album-shared", "album-archived"])
        XCTAssertEqual(model.selectedAssetIDs, ["album-first"])
        model.toggleSelection(of: "album-archived", withShift: true)
        XCTAssertEqual(model.selectedAssetIDs, ["album-first", "album-shared", "album-archived"])
        let lastOnSecondPage = try XCTUnwrap(model.assets.last)
        await model.loadMoreIfNeeded(after: lastOnSecondPage)
        XCTAssertEqual(fixture.server.searches, [.init(), first, second])

        await model.goBack()
        XCTAssertEqual(model.destination, .albums)
        XCTAssertEqual(model.entries.map(\.title), ["Road Trip"])
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
    }

    func testEmptyAlbumIsDistinguishedFromFailedAlbumLoad() async throws {
        let fixture = try Fixture([
            .search(.init(visibility: nil, albumIDs: ["empty-album"])): .page([]),
            .search(.init(visibility: nil, albumIDs: ["failed-album"])): .json([:], status: 503),
        ])
        let model = fixture.model
        await model.initialLoad()

        await model.navigate(to: .album(id: "empty-album", name: "Empty"))
        guard case .empty = model.phase else { return XCTFail("Expected an empty album") }
        XCTAssertTrue(model.assets.isEmpty)

        await model.navigate(to: .album(id: "failed-album", name: "Unavailable"))
        guard case .error(let message) = model.phase else { return XCTFail("Expected a load failure") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertTrue(model.assets.isEmpty)
    }

    func testLateSuccessfulFirstPageCannotReplaceCurrentGrid() async throws {
        try await assertObsoleteFirstPageIsIgnored(.page(["obsolete-portrait"]))
    }

    func testLateFailedFirstPageCannotReplaceCurrentGridPhase() async throws {
        try await assertObsoleteFirstPageIsIgnored(.json([:], status: 503))
    }

    func testLateDemandPageCannotAppendToCurrentGrid() async throws {
        let gate = ResponseGate()
        let fixture = try Fixture([
            .search(.init(personIDs: ["old-person"])): .page(["old-first"], next: 2),
            .search(.init(page: 2, personIDs: ["old-person"])): .page(["old-next"]).held(by: gate),
            .search(.init(visibility: nil, albumIDs: ["current-album"])): .page(["current-asset"]),
        ])
        let model = fixture.model
        await model.initialLoad()
        await model.navigate(to: .person(id: "old-person", name: "Old Person"))
        let last = try XCTUnwrap(model.assets.last)
        let oldLoad = Task { await model.loadMoreIfNeeded(after: last) }
        await fulfillment(of: [gate.requested], timeout: 3)

        await model.navigate(to: .album(id: "current-album", name: "Current Album"))
        gate.release()
        await oldLoad.value

        XCTAssertEqual(model.destination, .album(id: "current-album", name: "Current Album"))
        XCTAssertEqual(model.assets.map(\.id), ["current-asset"])
        guard case .loaded = model.phase else { return XCTFail("Expected the current album to stay loaded") }
    }

    private func assertObsoleteFirstPageIsIgnored(_ reply: GalleryReply) async throws {
        let gate = ResponseGate()
        let fixture = try Fixture([
            .search(.init(personIDs: ["old-person"])): reply.held(by: gate),
            .search(.init(country: "Canada", city: "Vancouver")): .page(["current-city-asset"]),
        ])
        let model = fixture.model
        await model.initialLoad()
        let oldLoad = Task { await model.navigate(to: .person(id: "old-person", name: "Old Person")) }
        await fulfillment(of: [gate.requested], timeout: 3)
        switch model.phase {
        case .loading: break
        default: XCTFail("Expected the pending grid to be loading")
        }

        await model.navigate(to: .city(country: "Canada", city: "Vancouver"))
        model.toggleSelection(of: "current-city-asset", withShift: false)
        gate.release()
        await oldLoad.value

        XCTAssertEqual(model.destination, .city(country: "Canada", city: "Vancouver"))
        XCTAssertEqual(model.assets.map(\.id), ["current-city-asset"])
        XCTAssertEqual(model.selectedAssetIDs, ["current-city-asset"])
        guard case .loaded = model.phase else { return XCTFail("Expected the current city to stay loaded") }
    }
}

private final class Fixture {
    let model: GalleryViewModel
    let server: GalleryServer
    private let host: String
    private let session: URLSession

    @MainActor
    init(_ replies: [GalleryEndpoint: GalleryReply]) throws {
        host = "gallery-\(UUID().uuidString.lowercased()).invalid"
        server = GalleryServer(replies: replies.merging([
            .get("/api/timeline/buckets"): .json([]),
            .search(.init()): .page([]),
        ]) { specified, _ in specified })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GalleryHTTPProtocol.self]
        session = URLSession(configuration: config)
        let client = try XCTUnwrap(ImmichClient(serverURL: "https://\(host)", apiKey: "test-only", session: session))
        GalleryHTTPProtocol.register(host: host, server: server)
        model = GalleryViewModel(makeClient: { client })
    }

    deinit {
        session.invalidateAndCancel()
        GalleryHTTPProtocol.unregister(host: host)
    }
}

private struct GallerySearch: Hashable {
    var page = 1
    var withExif = true
    var visibility: String? = "timeline"
    var personIDs: [String]?
    var albumIDs: [String]?
    var country: String?
    var city: String?
    var takenBefore: String?
}

private enum GalleryEndpoint: Hashable {
    case get(String, query: Set<URLQueryItem> = [])
    case search(GallerySearch)

    static func suggestions(_ type: String, country: String? = nil) -> Self {
        var query: Set<URLQueryItem> = [.init(name: "type", value: type)]
        if let country { query.insert(.init(name: "country", value: country)) }
        return .get("/api/search/suggestions", query: query)
    }

    init(request: URLRequest) throws {
        guard let url = request.url else { throw URLError(.badURL) }
        if request.httpMethod == "GET" {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            // Mimic the server's form decoding: only an encoded '+' stays a plus.
            let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
            components?.percentEncodedQuery = query
            self = .get(url.path, query: Set(components?.queryItems ?? []))
        } else if request.httpMethod == "POST", url.path == "/api/search/metadata" {
            let body = try request.httpBody ?? Self.readBody(request.httpBodyStream)
            guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let page = json["page"] as? Int,
                  let withExif = json["withExif"] as? Bool,
                  json["visibility"] == nil || json["visibility"] is String,
                  json["takenBefore"] == nil || json["takenBefore"] is String else {
                throw URLError(.cannotDecodeContentData)
            }
            self = .search(.init(page: page, withExif: withExif, visibility: json["visibility"] as? String,
                                 personIDs: json["personIds"] as? [String], albumIDs: json["albumIds"] as? [String],
                                 country: json["country"] as? String, city: json["city"] as? String,
                                 takenBefore: json["takenBefore"] as? String))
        } else {
            throw URLError(.unsupportedURL)
        }
    }

    private static func readBody(_ stream: InputStream?) throws -> Data {
        guard let stream else { throw URLError(.requestBodyStreamExhausted) }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let capacity = 4096
        var buffer = [UInt8](repeating: 0, count: capacity)
        while true {
            let count = stream.read(&buffer, maxLength: capacity)
            guard count >= 0 else { throw stream.streamError ?? URLError(.requestBodyStreamExhausted) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private struct GalleryReply {
    let status: Int
    let body: Data
    var gate: ResponseGate?

    static func json(_ value: Any, status: Int = 200) -> Self {
        Self(status: status, body: try! JSONSerialization.data(withJSONObject: value))
    }

    static func page(_ ids: [String], next: Int? = nil) -> Self {
        let items: [[String: Any]] = ids.map { id in
            ["id": id, "type": "IMAGE", "originalFileName": "\(id).jpg", "exifInfo": ["fileSizeInByte": 1024]]
        }
        var assets: [String: Any] = ["items": items]
        if let next { assets["nextPage"] = String(next) }
        return json(["assets": assets])
    }

    func held(by gate: ResponseGate) -> Self {
        var reply = self
        reply.gate = gate
        return reply
    }
}

private final class ResponseGate {
    let requested = XCTestExpectation(description: "Held Immich request arrived")
    private let lock = NSLock()
    private var pending: (() -> Void)?
    private var released = false

    init() {
        requested.assertForOverFulfill = true
    }

    func receive(_ send: @escaping () -> Void) {
        let sendNow = lock.withLock {
            if released || pending != nil { return true }
            pending = send
            return false
        }
        requested.fulfill()
        if sendNow { send() }
    }

    func release() {
        let send = lock.withLock {
            released = true
            let send = pending
            pending = nil
            return send
        }
        send?()
    }
}

private final class GalleryServer {
    private let replies: [GalleryEndpoint: GalleryReply]
    private let lock = NSLock()
    private var receivedSearches: [GallerySearch] = []
    var searches: [GallerySearch] { lock.withLock { receivedSearches } }

    init(replies: [GalleryEndpoint: GalleryReply]) {
        self.replies = replies
    }

    func reply(to request: URLRequest) throws -> GalleryReply {
        let endpoint = try GalleryEndpoint(request: request)
        if case .search(let search) = endpoint {
            lock.withLock { receivedSearches.append(search) }
        }
        guard let reply = replies[endpoint] else {
            XCTFail("Unexpected Immich request: \(endpoint)")
            throw URLError(.unsupportedURL)
        }
        return reply
    }
}

private final class GalleryHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var servers: [String: GalleryServer] = [:]
    private let responseLock = NSRecursiveLock()
    private var stopped = false

    static func register(host: String, server: GalleryServer) {
        registryLock.withLock { servers[host] = server }
    }

    static func unregister(host: String) {
        registryLock.withLock { _ = servers.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let server = request.url?.host.flatMap { host in
            Self.registryLock.withLock { Self.servers[host] }
        }
        do {
            guard let server else { throw URLError(.unsupportedURL) }
            let reply = try server.reply(to: request)
            let send: () -> Void = { [weak self, status = reply.status, body = reply.body] in
                self?.complete(status: status, body: body)
            }
            if let gate = reply.gate {
                gate.receive(send)
            } else {
                send()
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        responseLock.withLock { stopped = true }
    }

    private func complete(status: Int, body: Data) {
        responseLock.withLock {
            guard !stopped, let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
