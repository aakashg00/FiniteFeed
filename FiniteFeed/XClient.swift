import Foundation
import WebKit

enum FeedError: LocalizedError {
    case loggedOut
    case http(Int, String)
    case bad(String)

    var errorDescription: String? {
        switch self {
        case .loggedOut: return "Not logged in to X"
        case .http(let code, let body): return "HTTP \(code): \(body)"
        case .bad(let s): return s
        }
    }
}

enum SiteCookies {
    /// Cookies from the app's web views (where you logged in), for one site.
    @MainActor
    static func all(for domain: String) async -> [HTTPCookie] {
        let cookies: [HTTPCookie] = await withCheckedContinuation { c in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { c.resume(returning: $0) }
        }
        return cookies.filter { $0.domain == domain || $0.domain.hasSuffix("." + domain) }
    }

    @MainActor
    static func isLoggedIn(_ source: Source) async -> Bool {
        let cookies = await all(for: source.cookieDomain)
        switch source {
        case .x:
            return XClient(cookies: cookies).loggedIn
        case .instagram, .tiktok:
            return cookies.contains { $0.name == "sessionid" && !$0.value.isEmpty }
        }
    }
}

enum XCookies {
    @MainActor
    static func all() async -> [HTTPCookie] { await SiteCookies.all(for: "x.com") }
}

/// Chooses what goes in the Following tabs after a gap.
enum Ranking {
    /// Engagement relative to audience size: a post that does well *for its author* ranks high,
    /// so big accounts don't win just by being big. Viral posts still rise.
    static func score(_ p: Post) -> Double {
        let engagement = Double(p.stats.likes + 2 * p.stats.reposts + p.stats.replies)
        guard let f = p.author.followers else { return engagement }
        return engagement / Double(max(f, 100)).squareRoot()
    }

    /// The window to catch up on: since the last snapshot, at most 48 hours back (24h if there's none).
    static func since(lastFetch: Date?) -> Date {
        let floor = Date().addingTimeInterval(-48 * 3600)
        guard let last = lastFetch else { return Date().addingTimeInterval(-24 * 3600) }
        return max(last, floor)
    }

    private static func inWindow(_ posts: [Post], since: Date, n: Int) -> [Post] {
        let window = posts.filter { ($0.createdAt ?? .distantPast) >= since }
        return window.count >= n ? window : posts
    }

    private static func newestFirst(_ posts: [Post]) -> [Post] {
        posts.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// X: top n by relative engagement, at most 2 per account, shown newest first.
    static func top(_ posts: [Post], since: Date, n: Int) -> (posts: [Post], poolSize: Int) {
        let pool = inWindow(Controls.filter(posts), since: since, n: n)
        var perAuthor: [String: Int] = [:]
        var picked: [Post] = []
        for p in pool.sorted(by: { score($0) > score($1) }) {
            let k = p.author.handle.lowercased()
            if perAuthor[k, default: 0] >= 2 { continue }
            perAuthor[k, default: 0] += 1
            picked.append(p)
            if picked.count == n { break }
        }
        return (newestFirst(picked), pool.count)
    }

    /// Instagram: like Instagram's own Following feed (chronological), but fair after a gap:
    /// one post per account (its most-liked), newest first. poolSize = accounts that posted.
    static func onePerAccount(_ posts: [Post], since: Date, n: Int) -> (posts: [Post], poolSize: Int) {
        let pool = inWindow(Controls.filter(posts), since: since, n: n)
        var best: [String: Post] = [:]
        for p in pool {
            let k = p.author.handle.lowercased()
            if let cur = best[k], cur.stats.likes >= p.stats.likes { continue }
            best[k] = p
        }
        let picked = newestFirst(Array(best.values)).prefix(n)
        return (Array(picked), best.count)
    }
}

/// Direct mode: call X's internal GraphQL API with your login cookies,
/// the way Beeper's bridges talk to networks. No page is loaded.
struct XClient {
    static let bearerFallback =
        "AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static let forYouOp = "HomeTimeline"
    static let followingOp = "HomeLatestTimeline"
    static let feedOps = [forYouOp, followingOp]
    static let actionOps = ["FavoriteTweet", "UnfavoriteTweet", "CreateRetweet", "DeleteRetweet", "CreateTweet"]
    static let searchOp = "SearchTimeline"
    static let detailOp = "TweetDetail"

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    let cookies: [HTTPCookie]

    var csrf: String? { cookies.first { $0.name == "ct0" }?.value }
    var loggedIn: Bool { cookies.contains { $0.name == "auth_token" } && csrf != nil }
    private var cookieHeader: String { cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
    private var bearer: String { TemplateStore.bearer ?? Self.bearerFallback }

    // MARK: Feeds

    /// For You: X's own top n.
    func fetchForYou(n: Int) async throws -> [Post] {
        try await withTemplates {
            guard let t = TemplateStore.templates[Self.forYouOp] else { throw FeedError.bad("no template") }
            return Array(try await feed(Self.forYouOp, t, maxPages: 4, stopWhen: { $0.count >= n }).prefix(n))
        }
    }

    /// Following: everything since `since` (up to ~200 posts), ranked down to the top n.
    func fetchFollowing(n: Int, since: Date) async throws -> (posts: [Post], poolSize: Int) {
        try await withTemplates {
            guard let t = TemplateStore.templates[Self.followingOp] else { throw FeedError.bad("no template") }
            let all = try await feed(Self.followingOp, t, maxPages: 10, stopWhen: { posts in
                posts.count >= 200 || (posts.last?.createdAt ?? .distantFuture) < since
            })
            return Ranking.top(all, since: since, n: n)
        }
    }

    /// Use what we know; if that fails, re-read X's JS for fresh IDs and try once more.
    private func withTemplates<T>(_ body: () async throws -> T) async throws -> T {
        guard loggedIn else { throw FeedError.loggedOut }
        if Self.feedOps.allSatisfy({ TemplateStore.templates[$0] != nil }), let r = try? await body() { return r }
        try await discover(Self.feedOps)
        return try await body()
    }

    private func feed(_ op: String, _ t: QueryTemplate, maxPages: Int, stopWhen: ([Post]) -> Bool) async throws -> [Post] {
        var seen = Set<String>()
        var posts: [Post] = []
        var cursor: String?

        for _ in 0..<maxPages {
            var vars: [String: Any] = ["includePromotedContent": true, "latestControlAvailable": true, "withCommunity": true]
            vars.merge(JSON.object(t.variables)) { _, new in new }
            vars["count"] = 20
            vars["seenTweetIds"] = nil
            if let cursor {
                vars["cursor"] = cursor
                vars["requestContext"] = nil
            } else {
                vars["cursor"] = nil
                vars["requestContext"] = "launch"
            }

            let json = try await gql(op, t, vars)
            guard ((json as? [String: Any])?["data"] as? [String: Any])?["home"] != nil else {
                throw FeedError.bad("unexpected timeline response")
            }
            for p in TimelineParser.posts(json) where !seen.contains(p.id) {
                seen.insert(p.id)
                posts.append(p)
            }
            cursor = TimelineParser.bottomCursor(json)
            if stopWhen(posts) || cursor == nil { break }
        }
        return posts
    }

    // MARK: Actions

    func like(_ id: String, _ on: Bool) async throws {
        _ = try await mutate(on ? "FavoriteTweet" : "UnfavoriteTweet", ["tweet_id": id])
    }

    func repost(_ id: String, _ on: Bool) async throws {
        if on {
            _ = try await mutate("CreateRetweet", ["tweet_id": id, "dark_request": false])
        } else {
            _ = try await mutate("DeleteRetweet", ["source_tweet_id": id, "dark_request": false])
        }
    }

    /// New post, reply (replyTo) or quote (quoteURL).
    func post(text: String, replyTo: String? = nil, quoteURL: String? = nil) async throws {
        var vars: [String: Any] = [
            "tweet_text": text,
            "dark_request": false,
            "media": ["media_entities": [Any](), "possibly_sensitive": false],
            "semantic_annotation_ids": [Any](),
        ]
        if let replyTo { vars["reply"] = ["in_reply_to_tweet_id": replyTo, "exclude_reply_user_ids": [Any]()] }
        if let quoteURL { vars["attachment_url"] = quoteURL }
        _ = try await mutate("CreateTweet", vars)
    }

    private func mutate(_ op: String, _ vars: [String: Any]) async throws -> Any {
        guard loggedIn else { throw FeedError.loggedOut }
        if TemplateStore.templates[op] == nil { try await discover([op]) }
        guard var t = TemplateStore.templates[op] else { throw FeedError.bad("\(op) not available") }
        t.method = "POST"
        let json = try await gql(op, t, vars)
        if let errors = (json as? [String: Any])?["errors"] as? [[String: Any]], !errors.isEmpty {
            throw FeedError.bad((errors.first?["message"] as? String) ?? "\(op) failed")
        }
        return json
    }

    // MARK: Search (top posts for a trend)

    func topPosts(query: String, n: Int) async throws -> [Post] {
        guard loggedIn else { throw FeedError.loggedOut }
        if TemplateStore.templates[Self.searchOp] == nil { try await discover([Self.searchOp], method: "GET") }
        guard let t = TemplateStore.templates[Self.searchOp] else { throw FeedError.bad("search not available") }
        let vars: [String: Any] = ["rawQuery": query, "count": 20, "querySource": "trend_click", "product": "Top"]
        let json = try await gql(Self.searchOp, t, vars)
        let posts = TimelineParser.posts(json)
        if posts.isEmpty { throw FeedError.bad("no search results") }
        return Array(posts.prefix(n))
    }

    // MARK: Profiles

    static let userOp = "UserByScreenName"
    static let userTweetsOp = "UserTweets"

    /// A profile and its latest posts (and reposts), newest first.
    func profile(_ handle: String, n: Int) async throws -> (Profile, [Post]) {
        guard loggedIn else { throw FeedError.loggedOut }
        let ops = [Self.userOp, Self.userTweetsOp]
        if ops.contains(where: { TemplateStore.templates[$0] == nil }) { try await discover(ops, method: "GET") }
        guard let ut = TemplateStore.templates[Self.userOp], let tt = TemplateStore.templates[Self.userTweetsOp] else {
            throw FeedError.bad("profiles not available")
        }
        let userJSON = try await gql(Self.userOp, ut, ["screen_name": handle, "withSafetyModeUserFields": true])
        guard let profile = ProfileParser.xUser(in: userJSON, handle: handle), let id = profile.userID else {
            throw FeedError.bad("profile not found")
        }
        if profile.isPrivate { return (profile, []) }
        let vars: [String: Any] = [
            "userId": id, "count": 40, "includePromotedContent": false,
            "withQuickPromoteEligibilityTweetFields": false, "withVoice": true, "withV2Timeline": true,
        ]
        let json = try await gql(Self.userTweetsOp, tt, vars)
        return (profile, ProfileParser.ownPosts(TimelineParser.posts(json), handle: handle, n: n))
    }

    // MARK: Replies (top replies under a post, as X ranks them)

    func replies(to id: String, n: Int) async throws -> [Post] {
        guard loggedIn else { throw FeedError.loggedOut }
        if TemplateStore.templates[Self.detailOp] == nil { try await discover([Self.detailOp], method: "GET") }
        guard let t = TemplateStore.templates[Self.detailOp] else { throw FeedError.bad("replies not available") }
        let vars: [String: Any] = [
            "focalTweetId": id, "with_rux_injections": false, "rankingMode": "Relevance",
            "includePromotedContent": false, "withCommunity": true,
            "withQuickPromoteEligibilityTweetFields": false, "withBirdwatchNotes": true, "withVoice": true,
        ]
        let json = try await gql(Self.detailOp, t, vars)
        return Self.repliesOnly(TimelineParser.posts(json), focal: id, n: n)
    }

    /// Thread pages list parents, then the post, then replies: keep what comes after the post.
    static func repliesOnly(_ posts: [Post], focal: String, n: Int) -> [Post] {
        var out = posts
        if let i = posts.firstIndex(where: { $0.id == focal }) { out = Array(posts[(i + 1)...]) }
        return Array(out.filter { $0.id != focal }.prefix(n))
    }

    // MARK: Plumbing

    private func applyHeaders(_ req: inout URLRequest) {
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "authorization")
        req.setValue(csrf, forHTTPHeaderField: "x-csrf-token")
        req.setValue("OAuth2Session", forHTTPHeaderField: "x-twitter-auth-type")
        req.setValue("yes", forHTTPHeaderField: "x-twitter-active-user")
        req.setValue("en", forHTTPHeaderField: "x-twitter-client-language")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("https://x.com", forHTTPHeaderField: "origin")
        req.setValue("https://x.com/home", forHTTPHeaderField: "referer")
        req.setValue(Self.userAgent, forHTTPHeaderField: "user-agent")
        req.setValue(cookieHeader, forHTTPHeaderField: "cookie")
    }

    private func gql(_ op: String, _ t: QueryTemplate, _ vars: [String: Any]) async throws -> Any {
        let base = "https://x.com/i/api/graphql/\(t.queryId)/\(op)"
        let features = JSON.object(t.features)
        let toggles = JSON.object(t.fieldToggles)

        var req: URLRequest
        if t.method == "GET" {
            var comps = URLComponents(string: base)!
            var items = [
                URLQueryItem(name: "variables", value: JSON.string(vars)),
                URLQueryItem(name: "features", value: JSON.string(features)),
            ]
            if !toggles.isEmpty { items.append(URLQueryItem(name: "fieldToggles", value: JSON.string(toggles))) }
            comps.queryItems = items
            req = URLRequest(url: comps.url!)
        } else {
            req = URLRequest(url: URL(string: base)!)
            req.httpMethod = "POST"
            var body: [String: Any] = ["variables": vars, "features": features, "queryId": t.queryId]
            if !toggles.isEmpty { body["fieldToggles"] = toggles }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        applyHeaders(&req)

        let (data, resp) = try await Self.session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw FeedError.http(code, String(decoding: data.prefix(200), as: UTF8.self)) }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Reads X's current web bundle to find query IDs, feature flags and the token.
    private func discover(_ ops: [String], method: String = "POST") async throws {
        var htmlReq = URLRequest(url: URL(string: "https://x.com/home")!)
        htmlReq.setValue(Self.userAgent, forHTTPHeaderField: "user-agent")
        htmlReq.setValue(cookieHeader, forHTTPHeaderField: "cookie")
        let html = String(decoding: try await Self.session.data(for: htmlReq).0, as: UTF8.self)

        guard let mainURL = Regex1.first(#"https://abs\.twimg\.com/responsive-web/client-web[^"']*/main\.[0-9a-zA-Z]+\.js"#, in: html)?.first,
              let url = URL(string: mainURL) else { throw FeedError.bad("discover: main.js not found") }
        let js = String(decoding: try await Self.session.data(from: url).0, as: UTF8.self)

        if let token = Regex1.first(#""(AAAAAAAAAAAAAAAAAAAAA[A-Za-z0-9%]{30,})""#, in: js)?[1] {
            TemplateStore.bearer = token
        }

        var templates = TemplateStore.templates
        var missing: [String] = []
        for op in ops {
            let pattern = #"queryId:"([^"]+)",operationName:""# + op +
                #"",operationType:"\w+",metadata:\{featureSwitches:\[([^\]]*)\],fieldToggles:\[([^\]]*)\]"#
            guard let m = Regex1.first(pattern, in: js) else { missing.append(op); continue }
            var features: [String: Any] = [:]
            for name in Regex1.all(#""([^"]+)""#, in: m[2]) { features[name] = flag(html, name) }
            var toggles: [String: Any] = [:]
            for name in Regex1.all(#""([^"]+)""#, in: m[3]) { toggles[name] = flag(html, name) }
            templates[op] = QueryTemplate(queryId: m[1], method: method,
                                          features: JSON.string(features), fieldToggles: JSON.string(toggles),
                                          variables: "{}")
        }
        TemplateStore.templates = templates
        if !missing.isEmpty { throw FeedError.bad("discover: \(missing.joined(separator: ", ")) not found") }
    }

    private func flag(_ html: String, _ name: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        return Regex1.first("\"\(escaped)\":\\{\"value\":(true|false)", in: html)?[1] == "true"
    }
}

/// Official X share links: used when a direct action fails, so you can finish it on X's own page.
enum XIntent {
    static func like(_ id: String) -> URL { URL(string: "https://x.com/intent/like?tweet_id=\(id)")! }
    static func repost(_ id: String) -> URL { URL(string: "https://x.com/intent/retweet?tweet_id=\(id)")! }
    static func post(text: String, replyTo: String? = nil, quoteURL: String? = nil) -> URL {
        var c = URLComponents(string: "https://x.com/intent/tweet")!
        var items = [URLQueryItem(name: "text", value: text)]
        if let replyTo { items.append(URLQueryItem(name: "in_reply_to", value: replyTo)) }
        if let quoteURL { items.append(URLQueryItem(name: "url", value: quoteURL)) }
        c.queryItems = items
        return c.url!
    }
}

/// Small NSRegularExpression helpers.
enum Regex1 {
    /// First match: [whole match, group1, group2, ...] ("" for groups that didn't match).
    static func first(_ pattern: String, in s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    /// Group 1 of every match.
    static func all(_ pattern: String, in s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : nil
        }
    }
}
