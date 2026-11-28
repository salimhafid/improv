import Foundation
import Observation

/// Fetches a JSON feed and keeps a local "last-good" copy so a tab shows content
/// instantly on launch and survives being offline. One generic replaces the
/// three near-identical per-feed services.
///
/// Application Support (not Caches) persists across launches and isn't purged
/// under storage pressure, so the app always opens with the last data.
struct FeedService<Payload: Decodable> {
    enum FeedError: LocalizedError {
        case badResponse(Int)
        var errorDescription: String? {
            switch self {
            case .badResponse(let code): return "The server responded with an error (\(code))."
            }
        }
    }

    private let feedURL: URL
    /// A second address for the same file that is not behind the CDN's
    /// 5-minute cache (GitHub's contents API, which reads the branch itself).
    /// Rate-limited per IP address, so only `fetchRemote(uncached:)` uses it.
    private let uncachedURL: URL?
    private let cacheURL: URL
    private let session: URLSession

    init(feed: URL, uncachedFeed: URL? = nil, cacheName: String, session: URLSession = .shared) {
        self.feedURL = feed
        self.uncachedURL = uncachedFeed
        self.cacheURL = AppSupport.file(cacheName)
        self.session = session
    }

    /// Fetch fresh data and refresh the on-disk cache. The default protocol
    /// cache policy lets URLSession honor the feed's ETag/max-age — an
    /// unchanged feed costs a ~0-byte 304 revalidation instead of a
    /// re-download — but inside the CDN's max-age window it also answers
    /// straight out of `URLCache`, offline included. Explicit refreshes pass
    /// `.reloadRevalidatingCacheData` so they always reach the origin.
    ///
    /// `uncached` asks for the copy on the branch right now rather than the
    /// CDN's (which can be 5 minutes behind a publish and ignores cache
    /// busters): a class alert names a class published seconds ago. If that
    /// address is unavailable or refuses (its rate limit), the CDN copy is
    /// fetched as usual.
    func fetchRemote(policy: URLRequest.CachePolicy = .useProtocolCachePolicy,
                     uncached: Bool = false) async throws -> Payload {
        if uncached, let uncachedURL {
            var request = URLRequest(url: uncachedURL)
            // Revalidates with the ETag: an unchanged file is a 304, which
            // also doesn't count against the rate limit.
            request.cachePolicy = .reloadRevalidatingCacheData
            request.timeoutInterval = 15
            request.setValue("application/vnd.github.raw", forHTTPHeaderField: "Accept")
            if let payload = try? await fetch(request) { return payload }
            try Task.checkCancellation()
        }
        var request = URLRequest(url: feedURL)
        request.cachePolicy = policy
        request.timeoutInterval = 20
        return try await fetch(request)
    }

    private func fetch(_ request: URLRequest) async throws -> Payload {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw FeedError.badResponse(http.statusCode)
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        try Task.checkCancellation()
        try? data.write(to: cacheURL, options: .atomic)   // best-effort last-good cache
        return payload
    }

    /// Last-good payload from disk, if any.
    func cachedPayload() -> Payload? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }
}

/// One refresh at a time per feed, including its disk-cache read and write.
@MainActor
@Observable
final class FeedLoader<Payload: Decodable & Sendable> {
    enum Phase: Equatable {
        case loading, loaded, offline, failed(String)
    }

    private(set) var phase: Phase = .loading
    private let service: FeedService<Payload>
    @ObservationIgnored private var checkedDisk = false
    @ObservationIgnored private var hasPayload = false
    @ObservationIgnored private var lastFetched: Date?
    @ObservationIgnored private var inFlight: Freshness?
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(_ service: FeedService<Payload>) {
        self.service = service
    }

    static func isStale(lastFetched: Date?, now: Date, maxAge: TimeInterval) -> Bool {
        guard let lastFetched else { return true }
        let age = now.timeIntervalSince(lastFetched)
        return age > maxAge || age < 0
    }

    func refreshIfStale(maxAge: TimeInterval, uncached: Bool = false,
                        apply: @escaping (Payload) -> Void) async {
        guard !Task.isCancelled else { return }
        // Navigation can cancel one view while another still needs this feed.
        await Task {
            guard Self.isStale(lastFetched: lastFetched, now: Date(), maxAge: maxAge) else { return }
            await refresh(force: false, uncached: uncached, apply: apply)
        }.value
    }

    /// How current a refresh has to be, weakest first: whatever the HTTP
    /// cache allows, revalidated with the CDN, or read past the CDN.
    enum Freshness: Int, Comparable {
        case automatic, revalidated, uncached
        static func < (a: Freshness, b: Freshness) -> Bool { a.rawValue < b.rawValue }
    }

    /// `force` is what the caller needs (a pull or an alert must reach the
    /// server); `uncached` reads past the CDN when a list is already shown.
    /// An automatic check may ask for that too without needing it.
    func refresh(force: Bool, uncached: Bool = false, apply: (Payload) -> Void) async {
        let wanted: Freshness = force ? (uncached ? .uncached : .revalidated) : .automatic
        // Share equivalent requests. A pull or alert arriving during a weaker
        // check still needs its own, after the first request has finished.
        while let running = inFlight {
            let finished = await withCheckedContinuation { waiters.append($0) }
            if finished && running >= wanted { return }
        }
        guard !Task.isCancelled else { return }
        let policy: URLRequest.CachePolicy = force ? .reloadRevalidatingCacheData : .useProtocolCachePolicy
        inFlight = force ? .revalidated : .automatic
        var finished = false
        defer {
            inFlight = nil
            let waiting = waiters
            waiters.removeAll()
            for waiter in waiting { waiter.resume(returning: finished) }
        }
        if !checkedDisk {
            let service = self.service
            let cached = await Task.detached(priority: .utility) { service.cachedPayload() }.value
            guard !Task.isCancelled else { return }
            checkedDisk = true
            if let cached {
                apply(cached)
                hasPayload = true
                phase = .loaded
            }
        }
        do {
            // With nothing on screen yet the CDN is the quicker answer; the
            // slower uncached read is for bringing a shown list up to date.
            let pastCDN = uncached && hasPayload
            if pastCDN { inFlight = .uncached }
            let payload = try await service.fetchRemote(policy: policy, uncached: pastCDN)
            try Task.checkCancellation()
            apply(payload)
            hasPayload = true
            lastFetched = Date()
            phase = .loaded
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            lastFetched = nil
            phase = hasPayload ? .offline : .failed(error.localizedDescription)
        }
        finished = true
    }
}

// The three live feeds, committed to the repo by the scrape workflow (UCB and
// WGIS classes hourly, UCB shows hourly, everything else daily, and classes
// again right after the watcher detects a new one) and served from GitHub's
// raw CDN.
private func liveFeed(_ file: String) -> URL {
    URL(string: "https://raw.githubusercontent.com/salimhafid/improv/main/docs/\(file)")!
}

/// The same file through GitHub's contents API: the branch as it is now.
private func uncachedFeed(_ file: String) -> URL {
    URL(string: "https://api.github.com/repos/salimhafid/improv/contents/docs/\(file)?ref=main")!
}

extension FeedService where Payload == ShowsPayload {
    static var shows: FeedService { FeedService(feed: liveFeed("shows.json"), cacheName: "shows.cache.json") }
}
extension FeedService where Payload == ClassesPayload {
    static var classes: FeedService {
        FeedService(feed: liveFeed("classes.json"), uncachedFeed: uncachedFeed("classes.json"),
                    cacheName: "classes.cache.json")
    }
}
extension FeedService where Payload == TalentPayload {
    static var talent: FeedService { FeedService(feed: liveFeed("talent.json"),  cacheName: "talent.cache.json") }
}
