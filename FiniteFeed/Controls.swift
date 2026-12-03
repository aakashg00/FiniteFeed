import Combine
import SwiftUI

/// Every user-adjustable limit and permission in the app, in one place. Values live in
/// UserDefaults (the Settings screen edits them with @AppStorage using the same keys).
/// Defaults are the values the app used before these became settings.
enum Controls {
    enum Key {
        // Feeds
        static let refreshHours = "c.refreshHours"
        static let postsPerFeed = "c.postsPerFeed"
        static let tabsOff = "c.tabsOff"                  // "x.forYou,instagram.reels"
        // Interactions
        static let viewReplies = "c.viewReplies"
        static let canReply = "c.canReply"
        static let canLike = "c.canLike"
        static let canRepost = "c.canRepost"
        static let canPost = "c.canPost"
        static let showCounts = "c.showCounts"
        static let showMessages = "c.showMessages"
        static let repliesCount = "c.repliesCount"
        // Stories
        static let fetchStories = "fetchStories"         // older key, kept
        static let storyAccounts = "c.storyAccounts"
        static let storyItems = "c.storyItems"
        // Trending
        static let trendsCount = "c.trendsCount"
        static let showHeadlines = "c.showHeadlines"
        static let headlinesCount = "c.headlinesCount"
        static let trendPostsCount = "c.trendPostsCount"
        // Profiles
        static let viewProfiles = "c.viewProfiles"
        static let profilePostsCount = "c.profilePostsCount"
        // Filters
        static let mutedWords = "c.mutedWords"
        static let mutedAccounts = "c.mutedAccounts"
        static let hideReposts = "c.hideReposts"
        static let hideQuotes = "c.hideQuotes"
        static let mediaOnly = "c.mediaOnly"
        // YouTube
        static let youtubeOn = "c.youtubeOn"
        static let ytMatch = "c.ytMatch"
        static let ytResults = "c.ytResults"
        static let ytSuggestions = "c.ytSuggestions"
    }

    private static var d: UserDefaults { .standard }
    private static func int(_ k: String, _ def: Int, _ range: ClosedRange<Int>) -> Int {
        min(max((d.object(forKey: k) as? Int) ?? def, range.lowerBound), range.upperBound)
    }
    private static func bool(_ k: String, _ def: Bool) -> Bool { (d.object(forKey: k) as? Bool) ?? def }

    // MARK: Feeds
    static var refreshHours: Int { int(Key.refreshHours, 12, 4...48) }
    static var refreshPeriod: TimeInterval { TimeInterval(refreshHours) * 3600 }
    static var postsPerFeed: Int { int(Key.postsPerFeed, 20, 3...25) }

    static func tabOn(_ s: Source, _ t: Tab) -> Bool {
        !(d.string(forKey: Key.tabsOff) ?? "").split(separator: ",").contains(Substring("\(s.rawValue).\(t.rawValue)"))
    }
    static func setTab(_ s: Source, _ t: Tab, on: Bool) {
        var off = Set((d.string(forKey: Key.tabsOff) ?? "").split(separator: ",").map(String.init))
        let k = "\(s.rawValue).\(t.rawValue)"
        if on { off.remove(k) } else { off.insert(k) }
        d.set(off.sorted().joined(separator: ","), forKey: Key.tabsOff)
    }
    /// Picker tabs you've left on (always at least one).
    static func tabs(_ s: Source) -> [Tab] {
        let on = s.tabs.filter { tabOn(s, $0) }
        return on.isEmpty ? [s.tabs[0]] : on
    }
    /// Whether a scheduled job should run at all.
    static func jobOn(_ s: Source, _ t: Tab) -> Bool {
        switch t {
        case .headlines: return showHeadlines && tabs(s).contains(.trending)
        case .stories: return fetchStories && tabs(s).contains(.forYou)
        default: return tabs(s).contains(t)
        }
    }

    // MARK: Interactions
    static var viewReplies: Bool { bool(Key.viewReplies, true) }
    static var canReply: Bool { bool(Key.canReply, true) }
    static var canLike: Bool { bool(Key.canLike, true) }
    static var canRepost: Bool { bool(Key.canRepost, true) }
    static var canPost: Bool { bool(Key.canPost, true) }
    static var showCounts: Bool { bool(Key.showCounts, true) }
    static var showMessages: Bool { bool(Key.showMessages, true) }
    static var repliesCount: Int { int(Key.repliesCount, 10, 3...25) }

    // MARK: Stories
    static var fetchStories: Bool { bool(Key.fetchStories, true) }
    static var storyAccounts: Int { int(Key.storyAccounts, 15, 1...30) }
    static var storyItems: Int { int(Key.storyItems, 10, 1...20) }

    // MARK: Trending
    static var trendsCount: Int { int(Key.trendsCount, 20, 3...25) }
    static var showHeadlines: Bool { bool(Key.showHeadlines, true) }
    static var headlinesCount: Int { int(Key.headlinesCount, 10, 1...20) }
    static var trendPostsCount: Int { int(Key.trendPostsCount, 10, 3...25) }

    // MARK: Profiles
    static var viewProfiles: Bool { bool(Key.viewProfiles, true) }
    static var profilePostsCount: Int { int(Key.profilePostsCount, 10, 3...25) }

    // MARK: YouTube
    static var youtubeOn: Bool { bool(Key.youtubeOn, true) }
    static var ytMatch: Int { int(Key.ytMatch, 70, 50...100) }
    static var ytResults: Int { int(Key.ytResults, 1, 1...5) }
    static var ytSuggestions: Bool { bool(Key.ytSuggestions, false) }

    // MARK: Filters

    /// One entry per line (commas also split). Accounts are stored without "@".
    static func list(_ k: String) -> [String] {
        (d.string(forKey: k) ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "\n,"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
    static var mutedWords: [String] { list(Key.mutedWords).map { $0.lowercased() } }
    static var mutedAccounts: Set<String> {
        Set(list(Key.mutedAccounts).map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "@")) })
    }
    static var hideReposts: Bool { bool(Key.hideReposts, false) }
    static var hideQuotes: Bool { bool(Key.hideQuotes, false) }
    static var mediaOnly: Bool { bool(Key.mediaOnly, false) }

    /// A muted word matches as a whole word or phrase, ignoring case ("ai" doesn't hide "said").
    static func mentionsMuted(_ text: String, _ words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        let t = " " + text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ") + " "
        return words.contains { w in
            let norm = w.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
            return !norm.isEmpty && t.contains(" \(norm) ")
        }
    }

    static func allowed(_ p: Post) -> Bool {
        let words = mutedWords, accounts = mutedAccounts
        if accounts.contains(p.author.handle.lowercased()) { return false }
        if let r = p.repostedBy {
            if hideReposts || accounts.contains(r.handle.lowercased()) { return false }
        }
        if let q = p.quote.first {
            if hideQuotes || accounts.contains(q.author.handle.lowercased()) || mentionsMuted(q.text, words) { return false }
        }
        if mediaOnly && p.media.isEmpty && (p.quote.first?.media.isEmpty ?? true) { return false }
        return !mentionsMuted(p.text + " " + p.author.name, words)
    }

    static func filter(_ posts: [Post]) -> [Post] { posts.filter { allowed($0) } }

    static func allowed(_ c: Comment) -> Bool {
        !mutedAccounts.contains(c.author.handle.lowercased()) && !mentionsMuted(c.text, mutedWords)
    }

    /// Fetch a bit extra when filters are on, so a feed still fills up after filtering.
    static func withFilterBuffer(_ n: Int) -> Int {
        let filtering = !mutedWords.isEmpty || !mutedAccounts.isEmpty || hideReposts || hideQuotes || mediaOnly
        return filtering ? min(n * 2, 50) : n
    }
}

/// Lets views redraw when any setting changes (Settings writes straight to UserDefaults).
final class ControlsWatcher: ObservableObject {
    static let shared = ControlsWatcher()
    private var sub: AnyCancellable?
    private init() {
        sub = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

// MARK: - Profiles

struct ProfileRef: Identifiable, Hashable {
    let source: Source
    let handle: String
    var id: String { "\(source.rawValue):\(handle.lowercased())" }

    /// Mentions in post text link here; the app opens the profile itself, never the website.
    static let scheme = "finitefeed-profile"
    var link: URL { URL(string: "\(Self.scheme)://\(source.rawValue)/\(handle)")! }
    init(source: Source, handle: String) { self.source = source; self.handle = handle }
    init?(url: URL) {
        guard url.scheme == Self.scheme, let host = url.host, let s = Source(rawValue: host) else { return nil }
        let h = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !h.isEmpty else { return nil }
        self.init(source: s, handle: h)
    }
}

struct Profile: Hashable {
    var source: Source
    var handle: String
    var name: String
    var avatar: String?
    var bio: String?
    var followers: Int?
    var following: Int?
    var postCount: Int?
    var isPrivate = false
    var userID: String?
}

extension View {
    /// Profile links (from mentions) open the in-app profile; other links behave as before
    /// (X/Instagram links in the feed-blocking browser are handled by ContentView).
    func profileLinks(_ router: ActionRouter, other: ((URL) -> OpenURLAction.Result)? = nil) -> some View {
        environment(\.openURL, OpenURLAction { url in
            if let ref = ProfileRef(url: url) {
                if Controls.viewProfiles { router.profile = ref }
                return .handled
            }
            return other?(url) ?? .systemAction
        })
    }
}

// MARK: - Playback: only the top screen plays

/// Screens that cover the feed (a link, the in-app browser, a profile's video player) push a layer;
/// videos and players play only when their own layer is the top one, so nothing underneath keeps
/// playing. The main screen is layer nil.
@MainActor
final class Playback: ObservableObject {
    static let shared = Playback()
    @Published private(set) var stack: [UUID] = []
    var top: UUID? { stack.last }
    func push(_ id: UUID) { if !stack.contains(id) { stack.append(id) } }
    func pop(_ id: UUID) { stack.removeAll { $0 == id } }
}

private struct PlaybackOwnerKey: EnvironmentKey { static let defaultValue: UUID? = nil }
extension EnvironmentValues {
    var playbackOwner: UUID? {
        get { self[PlaybackOwnerKey.self] }
        set { self[PlaybackOwnerKey.self] = newValue }
    }
}

/// Makes this screen the top playback layer while it's shown.
struct PlaybackLayer: ViewModifier {
    @State private var id = UUID()
    func body(content: Content) -> some View {
        content
            .environment(\.playbackOwner, id)
            .onAppear { Playback.shared.push(id) }
            .onDisappear { Playback.shared.pop(id) }
    }
}

extension View {
    func playbackLayer() -> some View { modifier(PlaybackLayer()) }
}
