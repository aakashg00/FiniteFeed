import Foundation

enum Tab: String, Codable, CaseIterable {
    case forYou, following, trending, reels
    case headlines // X headlines: refreshed separately, shown in Trending
    case stories   // Instagram stories: refreshed on their own, shown on Home (not a picker tab)
}

enum Source: String, Codable, CaseIterable, Identifiable {
    case x
    case instagram
    case tiktok

    var id: String { rawValue }
    var name: String {
        switch self { case .x: "X"; case .instagram: "Instagram"; case .tiktok: "TikTok" }
    }
    var badge: String {
        switch self { case .x: "X"; case .instagram: "IG"; case .tiktok: "TT" }
    }
    /// Tabs in the picker.
    var tabs: [Tab] {
        switch self {
        case .x: [.forYou, .following, .trending]
        case .instagram: [.forYou, .following, .reels]
        case .tiktok: [.forYou, .following]
        }
    }
    /// Picker tabs plus independently refreshed content shown inside them.
    var jobs: [Tab] {
        switch self {
        case .x: tabs + [.headlines]
        case .instagram: tabs + [.stories]
        case .tiktok: tabs
        }
    }
    func label(_ t: Tab) -> String {
        switch t {
        case .forYou:
            switch self { case .x: return "For you"; case .instagram: return "Home"; case .tiktok: return "For You" }
        case .following: return "Following"
        case .trending: return "Trending"
        case .headlines: return "Headlines"
        case .reels: return "Reels"
        case .stories: return "Stories"
        }
    }
    var cookieDomain: String {
        switch self { case .x: "x.com"; case .instagram: "instagram.com"; case .tiktok: "tiktok.com" }
    }
    var profileBase: String {
        switch self { case .x: "https://x.com/"; case .instagram: "https://www.instagram.com/"; case .tiktok: "https://www.tiktok.com/@" }
    }
    var loginURL: URL {
        switch self {
        case .x: URL(string: "https://x.com/i/flow/login")!
        case .instagram: URL(string: "https://www.instagram.com/accounts/login/")!
        case .tiktok: URL(string: "https://www.tiktok.com/login")!
        }
    }
    var snapshotFile: String {
        switch self { case .x: "snapshot.json"; case .instagram: "snapshot-instagram.json"; case .tiktok: "snapshot-tiktok.json" }
    }
    var dmURL: URL {
        switch self {
        case .x: URL(string: "https://x.com/messages")!
        case .instagram: URL(string: "https://www.instagram.com/direct/inbox/")!
        case .tiktok: URL(string: "https://www.tiktok.com/messages")!
        }
    }
    /// TikTok's mobile site keeps pushing the app, so its pages are loaded as desktop Safari.
    var userAgent: String { self == .tiktok ? TikTok.userAgent : XClient.userAgent }
    /// Whole feeds that are full-screen swipe players (Instagram Reels, both TikTok tabs).
    func isPager(_ t: Tab) -> Bool { self == .tiktok || (self == .instagram && t == .reels) }
}

struct Author: Codable, Hashable {
    var name: String
    var handle: String
    var avatar: String?
    var followers: Int? = nil
}

struct MediaItem: Codable, Hashable {
    var type: String   // photo | video | animated_gif
    var src: String    // image (for videos: the thumbnail)
    var video: String? = nil  // video file, when we have one (Instagram)
}

struct LinkItem: Codable, Hashable {
    var short: String
    var expanded: String
    var display: String
}

struct Stats: Codable, Hashable {
    var replies: Int
    var reposts: Int
    var likes: Int
    var views: Int?
}

struct Post: Codable, Identifiable, Hashable {
    var id: String
    var url: URL
    var author: Author
    var text: String
    var links: [LinkItem]
    var media: [MediaItem]
    var createdAt: Date?
    var stats: Stats
    var repostedBy: Author?
    var quote: [Post]   // empty, or the one quoted post
    var liked: Bool? = nil
    var reposted: Bool? = nil

    var isInstagram: Bool { url.host?.hasSuffix("instagram.com") == true }
    var isTikTok: Bool { url.host?.hasSuffix("tiktok.com") == true }
    var source: Source { isTikTok ? .tiktok : isInstagram ? .instagram : .x }
    /// Instagram and TikTok have comments (a flat list); X has replies (posts).
    var hasComments: Bool { isInstagram || isTikTok }
}

struct Trend: Codable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    var context: String?   // e.g. "Trending in United States"
    var meta: String?      // e.g. "12.3K posts"
}

/// A news headline from X's Explore page.
struct Headline: Codable, Hashable, Identifiable {
    var id: String { title }
    var title: String
    var summary: String?
    var meta: String?      // e.g. "News · 2 hours ago · 12K posts"
}

/// An Instagram comment.
struct Comment: Codable, Hashable, Identifiable {
    var id: String
    var author: Author
    var text: String
    var likes: Int
    var createdAt: Date?
}

struct StoryItem: Codable, Hashable, Identifiable {
    var id: String
    var image: String
    var video: String?
    var takenAt: Date?
}

struct StoryReel: Codable, Hashable, Identifiable {
    var id: String          // username
    var user: Author
    var items: [StoryItem]
}

struct Snapshot: Codable {
    var forYou: [Post]
    var following: [Post]
    var fetchedAt: Date
    var method: String  // "direct API" or "web view"
    var reels: [Post]? = nil         // Instagram only
    var stories: [StoryReel]? = nil  // Instagram only
    var trends: [Trend]? = nil       // X only
    var headlines: [Headline]? = nil // X only
    var followingNote: String? = nil // e.g. "Top 20 of 143 posts since Tue 9:02 PM"
    var tabFetchedAt: [String: Date]? = nil   // when each tab was actually fetched (shown in the UI)
    var tabScheduledFrom: [String: Date]? = nil // what each tab's 12-hour schedule counts from (shared when in sync)
    var tabMethod: [String: String]? = nil

    func isEmpty(_ t: Tab) -> Bool {
        switch t {
        case .forYou: return forYou.isEmpty
        case .following: return following.isEmpty
        case .trending: return (trends ?? []).isEmpty
        case .headlines: return (headlines ?? []).isEmpty
        case .reels: return (reels ?? []).isEmpty
        case .stories: return stories == nil   // nil = never fetched; [] = fetched, nobody posted
        }
    }

    /// When this tab was last fetched (older snapshots only have one time for everything).
    func fetchedAt(_ t: Tab) -> Date? {
        if let d = tabFetchedAt?[t.rawValue] { return d }
        return isEmpty(t) ? nil : fetchedAt
    }

    func method(_ t: Tab) -> String { tabMethod?[t.rawValue] ?? method }

    /// What this tab's refresh schedule counts from.
    func scheduledFrom(_ t: Tab) -> Date? { tabScheduledFrom?[t.rawValue] ?? fetchedAt(t) }
}

/// How to call one of X's timeline endpoints. Discovered from X's JS,
/// or learned from a real request the fallback web view saw.
struct QueryTemplate: Codable {
    var queryId: String
    var method: String          // GET or POST
    var features: String        // JSON object
    var fieldToggles: String    // JSON object
    var variables: String       // JSON object
}

enum TemplateStore {
    private static let key = "queryTemplates"
    private static let bearerKey = "bearerToken"

    static var templates: [String: QueryTemplate] {
        get {
            guard let d = UserDefaults.standard.data(forKey: key),
                  let t = try? JSONDecoder().decode([String: QueryTemplate].self, from: d) else { return [:] }
            return t
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key)
        }
    }

    static var bearer: String? {
        get { UserDefaults.standard.string(forKey: bearerKey) }
        set { UserDefaults.standard.set(newValue, forKey: bearerKey) }
    }

    /// Save the exact request X's own page made, so direct mode can reuse it.
    static func learn(op: String, request: [String: Any]) {
        guard let urlString = request["url"] as? String,
              let url = URL(string: urlString, relativeTo: URL(string: "https://x.com")),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return }
        let parts = comps.path.split(separator: "/")
        guard parts.count >= 2 else { return }
        let queryId = String(parts[parts.count - 2])
        let method = (request["method"] as? String ?? "GET").uppercased()

        var src: [String: Any] = [:]
        if method == "GET" {
            for item in comps.queryItems ?? [] {
                if let v = item.value, let obj = JSON.parse(v) { src[item.name] = obj }
            }
        } else if let body = request["body"] as? String, let obj = JSON.parse(body) as? [String: Any] {
            src = obj
        }

        var all = templates
        all[op] = QueryTemplate(
            queryId: queryId,
            method: method,
            features: JSON.string(src["features"] ?? [String: Any]()),
            fieldToggles: JSON.string(src["fieldToggles"] ?? [String: Any]()),
            variables: JSON.string(src["variables"] ?? [String: Any]())
        )
        templates = all
    }
}

enum JSON {
    static func parse(_ s: String) -> Any? {
        guard let d = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    static func object(_ s: String) -> [String: Any] {
        (parse(s) as? [String: Any]) ?? [:]
    }

    static func string(_ obj: Any) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}
