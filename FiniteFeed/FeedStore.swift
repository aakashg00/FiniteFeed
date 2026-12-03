import Combine
import Foundation
import WebKit

@MainActor
final class FeedStore: ObservableObject {
    enum Status: Equatable {
        case idle
        case refreshing
        case needsLogin
        case error(String)
    }

    /// Each tab refreshes at most this often (Settings: 4–48 hours, default 12).
    static var period: TimeInterval { Controls.refreshPeriod }
    /// Posts per feed (Settings: 3–25, default 20).
    static var postsPerFeed: Int { Controls.postsPerFeed }
    /// Fetch a little extra when filters are on, so feeds still fill after filtering.
    private static var fetchCount: Int { Controls.withFilterBuffer(postsPerFeed) }
    static let retryAfter: TimeInterval = 30 * 60 // after a failure, wait 30 min before auto-retrying

    @Published private(set) var snapshots: [Source: Snapshot] = [:]
    @Published private(set) var statuses: [String: Status] = [:]   // per tab
    @Published private(set) var captureView: WKWebView? {          // hidden web view while a capture runs
        didSet { HiddenWebWindow.shared.show([captureView, actionView].compactMap { $0 }) }
    }
    @Published private(set) var lastDirectError: String?           // X direct API
    @Published private(set) var actionView: WKWebView? {           // hidden web view while an action runs
        didSet { HiddenWebWindow.shared.show([captureView, actionView].compactMap { $0 }) }
    }
    @Published private(set) var toast: String?                     // short error message
    @Published private(set) var storiesInfo: String?               // diagnostics for Settings

    private var lastFailedAttempt: [String: Date] = [:]
    private var running = false

    private static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func fileURL(_ s: Source) -> URL { Self.dir.appendingPathComponent(s.snapshotFile) }
    private func key(_ s: Source, _ t: Tab) -> String { "\(s.rawValue).\(t.rawValue)" }

    init() {
        for s in Source.allCases {
            if let d = try? Data(contentsOf: fileURL(s)),
               let snap = try? JSONDecoder().decode(Snapshot.self, from: d) {
                snapshots[s] = snap
            }
        }
    }

    // MARK: - Per-tab state

    func status(_ s: Source, _ t: Tab) -> Status { statuses[key(s, t)] ?? .idle }

    func fetchedAt(_ s: Source, _ t: Tab) -> Date? { snapshots[s]?.fetchedAt(t) }

    func nextRefresh(_ s: Source, _ t: Tab) -> Date? {
        snapshots[s]?.scheduledFrom(t).map { $0.addingTimeInterval(Self.period) }
    }

    /// When this app's feeds next refresh (its tabs share one schedule). nil = something is empty,
    /// so it fetches as soon as you open it.
    func nextRefresh(_ s: Source) -> Date? {
        let jobs = s.jobs.filter { Controls.jobOn(s, $0) }
        if jobs.contains(where: { isEmpty(s, $0) }) { return nil }
        return jobs.compactMap { nextRefresh(s, $0) }.min()
    }

    func isEmpty(_ s: Source, _ t: Tab) -> Bool { snapshots[s]?.isEmpty(t) ?? true }

    private func needsRefresh(_ s: Source, _ t: Tab) -> Bool {
        guard !isEmpty(s, t), let from = snapshots[s]?.scheduledFrom(t) else { return true }   // empty: fetch now
        return Date().timeIntervalSince(from) > Self.period
    }

    private func enabled(_ s: Source, _ t: Tab) -> Bool { Controls.jobOn(s, t) }

    private func recentlyFailed(_ s: Source, _ t: Tab) -> Bool {
        guard let last = lastFailedAttempt[key(s, t)] else { return false }
        return Date().timeIntervalSince(last) < Self.retryAfter
    }

    /// Called when you open the app or a tab. Refreshes every tab of this source that's due
    /// (or empty), the one you're looking at first. Tabs that are due together refresh together,
    /// which keeps them in sync; an empty tab fetches right away without waiting for the others.
    /// There's no pull-to-refresh on purpose.
    func refreshDue(_ s: Source, first current: Tab) async {
        let due = s.jobs.filter { needsRefresh(s, $0) && !recentlyFailed(s, $0) && enabled(s, $0) }
        guard !due.isEmpty else { return }
        let ordered = due.filter { $0 == current } + due.filter { $0 != current }
        // Overdue tabs (not just empty ones) refresh as one batch that shares one schedule time.
        let overdue = due.contains { !isEmpty(s, $0) }
        if overdue && due.count > 1 { batchAnchor[s] = Date() }
        defer { batchAnchor[s] = nil }
        for t in ordered where needsRefresh(s, t) {
            await refresh(s, t)
        }
    }

    /// Every tab of an app, now, as one batch (current tab first). They all get the same schedule
    /// time, so they stay in sync.
    func refreshAll(_ s: Source, first current: Tab) async {
        let jobs = s.jobs.filter { enabled(s, $0) }
        let ordered = jobs.filter { $0 == current } + jobs.filter { $0 != current }
        batchAnchor[s] = Date()
        defer { batchAnchor[s] = nil }
        for t in ordered { await refresh(s, t) }
    }

    /// Set while a batch runs: every tab in it counts its schedule from this one time.
    private var batchAnchor: [Source: Date] = [:]

    func isRefreshingAny(_ s: Source) -> Bool { s.jobs.contains { status(s, $0) == .refreshing } }

    func refresh(_ s: Source, _ t: Tab) async {
        let k = key(s, t)
        guard status(s, t) != .refreshing else { return }
        statuses[k] = .refreshing
        // One capture at a time (they share the hidden web view slot).
        while running { try? await Task.sleep(nanoseconds: 300_000_000) }
        running = true
        defer { running = false }

        guard await SiteCookies.isLoggedIn(s) else {
            statuses[k] = .needsLogin
            return
        }
        do {
            switch (s, t) {
            case (.x, .forYou): try await refreshXForYou()
            case (.x, .following): try await refreshXFollowing()
            case (.x, .trending): try await refreshXTrending()
            case (.x, .headlines): try await refreshXHeadlines()
            case (.instagram, .forYou): try await refreshIGHome()
            case (.instagram, .following): try await refreshIGFollowing()
            case (.instagram, .reels): try await refreshIGReels()
            case (.instagram, .stories): try await refreshIGStories()
            case (.tiktok, .forYou): try await refreshTTForYou()
            case (.tiktok, .following): try await refreshTTFollowing()
            default: break
            }
            statuses[k] = .idle
            lastFailedAttempt[k] = nil
        } catch FeedError.loggedOut {
            statuses[k] = .needsLogin
        } catch {
            lastFailedAttempt[k] = Date()
            var msg = "Couldn't refresh (\(error.localizedDescription))."
            if s == .x, (t == .forYou || t == .following), let e = lastDirectError { msg += " Direct API said: \(e)" }
            statuses[k] = .error(msg)
            print("[FiniteFeed] \(k) refresh failed: \(error)")
        }
    }

    // MARK: - X tabs

    private func refreshXForYou() async throws {
        let client = XClient(cookies: await XCookies.all())
        do {
            let posts = Self.keep(try await client.fetchForYou(n: Self.fetchCount))
            lastDirectError = nil
            commit(.x, .forYou, method: "direct API") { $0.forYou = posts }
            return
        } catch FeedError.loggedOut {
            throw FeedError.loggedOut
        } catch {
            lastDirectError = error.localizedDescription
            print("[FiniteFeed] X For You direct failed: \(error)")
        }
        let posts = Self.keep(try await captureX(XClient.forYouOp, want: Self.fetchCount))
        commit(.x, .forYou, method: "web view") { $0.forYou = posts }
    }

    private func refreshXFollowing() async throws {
        let since = Ranking.since(lastFetch: fetchedAt(.x, .following))
        let client = XClient(cookies: await XCookies.all())
        do {
            let r = try await client.fetchFollowing(n: Self.postsPerFeed, since: since)
            lastDirectError = nil
            let n = note(r.posts.count, of: r.poolSize, since: since)
            commit(.x, .following, method: "direct API") { $0.following = r.posts; $0.followingNote = n }
            return
        } catch FeedError.loggedOut {
            throw FeedError.loggedOut
        } catch {
            lastDirectError = error.localizedDescription
            print("[FiniteFeed] X Following direct failed: \(error)")
        }
        let all = try await captureX(XClient.followingOp, want: Self.postsPerFeed * 3)
        let r = Ranking.top(all, since: since, n: Self.postsPerFeed)
        let n = note(r.posts.count, of: r.poolSize, since: since)
        commit(.x, .following, method: "web view") { $0.following = r.posts; $0.followingNote = n }
    }

    private func refreshXTrending() async throws {
        let cap = TrendsCapture(n: Controls.trendsCount)
        captureView = cap.webView
        let r = await cap.run()
        captureView = nil
        guard !r.trends.isEmpty else { throw FeedError.bad("no trends found on X's Trending page") }
        commit(.x, .trending, method: "web view") { $0.trends = r.trends }
    }

    private func refreshXHeadlines() async throws {
        let cap = TrendsCapture(n: Controls.headlinesCount, headlinesOnly: true)
        captureView = cap.webView
        let r = await cap.run()
        captureView = nil
        guard !r.headlines.isEmpty else { throw FeedError.bad("no headlines found on X (\(cap.diagnostics))") }
        commit(.x, .headlines, method: "web view") { $0.headlines = r.headlines }
    }

    private func captureX(_ op: String, want: Int) async throws -> [Post] {
        let cap = WebCapture(target: op, want: want)
        captureView = cap.webView
        let outcome = await cap.run()
        captureView = nil
        switch outcome {
        case .posts(let p): return p
        case .loggedOut: throw FeedError.loggedOut
        case .failed(let reason): throw FeedError.bad(reason)
        }
    }

    // MARK: - Instagram tabs

    private func captureIG(_ t: Tab, stories: Bool = false) async throws -> InstagramCapture.CaptureResult {
        let cap = InstagramCapture(n: Self.fetchCount, tab: t, includeStories: stories)
        captureView = cap.webView
        let r = await cap.run()
        captureView = nil
        if r.posts.isEmpty && r.loggedOut { throw FeedError.loggedOut }
        return r
    }

    private func refreshIGHome() async throws {
        let r = try await captureIG(.forYou)
        guard !r.posts.isEmpty else { throw FeedError.bad("no posts found on Instagram's Home page") }
        let posts = await MediaCache.localize(Self.keep(r.posts), videos: true)
        commit(.instagram, .forYou, method: "web view") { $0.forYou = posts }
    }

    /// Stories are their own job (shown on Home): fetched right away if there are none yet.
    private func refreshIGStories() async throws {
        let r = try await captureIG(.stories)
        let when = Date().formatted(.dateTime.hour().minute())
        storiesInfo = "\(when): found \(r.trayCount) accounts in your stories tray, saved stories from \(r.stories.count)."
        print("[FiniteFeed] stories: tray \(r.trayCount), saved \(r.stories.count)")
        if r.trayCount == 0 && r.stories.isEmpty {
            throw FeedError.bad("couldn't find your stories tray on Instagram's page")
        }
        let stories = await MediaCache.localizeStories(r.stories)
        commit(.instagram, .stories, method: "web view") { $0.stories = stories }   // old stories aren't kept
    }

    private func refreshIGFollowing() async throws {
        let since = Ranking.since(lastFetch: fetchedAt(.instagram, .following))
        let r = try await captureIG(.following)
        var raw = r.posts
        // If the Following page just served the normal Home feed, don't pretend it's Following.
        if let home = snapshots[.instagram]?.forYou, !home.isEmpty, !raw.isEmpty {
            let homeIDs = Set(home.map(\.id))
            let overlap = raw.filter { homeIDs.contains($0.id) }.count
            if Double(overlap) / Double(raw.count) > 0.7 { raw = [] }
        }
        guard !raw.isEmpty else {
            throw FeedError.bad("Instagram's Following feed didn't load on the web (it may have served Home instead)")
        }
        let ranked = Ranking.onePerAccount(raw, since: since, n: Self.postsPerFeed)
        let posts = await MediaCache.localize(ranked.posts, videos: true)
        let n = igNote(posts.count, accounts: ranked.poolSize, since: since)
        commit(.instagram, .following, method: "web view") { $0.following = posts; $0.followingNote = n }
    }

    private func refreshIGReels() async throws {
        let r = try await captureIG(.reels)
        guard !r.posts.isEmpty else { throw FeedError.bad("no reels found on Instagram's Reels page") }
        let reels = await MediaCache.localize(Self.keep(r.posts), videos: true)
        commit(.instagram, .reels, method: "web view") { $0.reels = reels }
    }

    // MARK: - TikTok tabs (each fetches on its own schedule)

    private func captureTT(_ page: TikTokCapture.Page, want: Int) async throws -> TikTokCapture.Result {
        let cap = TikTokCapture(page, want: want)
        captureView = cap.webView
        let r = await cap.run()
        captureView = nil
        if r.posts.isEmpty {
            if r.loggedOut { throw FeedError.loggedOut }
            if r.captcha { throw FeedError.bad("TikTok asked for a puzzle to be solved. Log in to TikTok again from Controls (it shows the puzzle there), then try again") }
        }
        return r
    }

    /// Downloads covers and videos (TikTok's links expire and need your cookies).
    private func localizeTT(_ posts: [Post]) async -> [Post] {
        let out = await MediaCache.localize(posts, videos: true, headers: await TikTok.mediaHeaders())
        let saved = out.filter { $0.media.first?.video?.hasPrefix("cache:") == true || $0.media.first?.video == nil }.count
        print("[FiniteFeed] tiktok media: saved \(saved) of \(out.count) videos")
        return out
    }

    private func refreshTTForYou() async throws {
        let r = try await captureTT(.forYou, want: Self.fetchCount)
        guard !r.posts.isEmpty else {
            throw FeedError.bad("no videos found on TikTok's For You page (\(r.responses) responses)")
        }
        let posts = await localizeTT(Self.keep(r.posts))
        commit(.tiktok, .forYou, method: "web view") { $0.forYou = posts }
    }

    /// Like Instagram's Following: one video per account (its most-liked) since the last fetch, newest first.
    private func refreshTTFollowing() async throws {
        let since = Ranking.since(lastFetch: fetchedAt(.tiktok, .following))
        let r = try await captureTT(.following, want: Self.fetchCount * 2)
        guard !r.posts.isEmpty else {
            throw FeedError.bad("no videos found on TikTok's Following page (\(r.responses) responses)")
        }
        let ranked = Ranking.onePerAccount(r.posts, since: since, n: Self.postsPerFeed)
        let posts = await localizeTT(ranked.posts)
        let n = igNote(posts.count, accounts: ranked.poolSize, since: since)
        commit(.tiktok, .following, method: "web view") { $0.following = posts; $0.followingNote = n }
    }

    /// Filters, then trims to the feed size.
    private static func keep(_ posts: [Post]) -> [Post] { Array(Controls.filter(posts).prefix(postsPerFeed)) }

    // MARK: - Saving

    /// Updates one tab of a source's snapshot and stamps that tab's clock.
    private func commit(_ s: Source, _ t: Tab, method: String, _ change: (inout Snapshot) -> Void) {
        var snap = snapshots[s] ?? Snapshot(forYou: [], following: [], fetchedAt: Date(), method: method)
        change(&snap)
        var times = snap.tabFetchedAt ?? [:]
        var methods = snap.tabMethod ?? [:]
        // Carry over the old single timestamp for tabs that don't have their own yet.
        for other in s.jobs where times[other.rawValue] == nil && !snap.isEmpty(other) && other != t {
            times[other.rawValue] = snap.fetchedAt
        }
        times[t.rawValue] = Date()
        methods[t.rawValue] = method
        snap.tabFetchedAt = times
        snap.tabMethod = methods

        // Keep tabs in sync: if every other tab with content is still fresh, this tab joins their
        // schedule (so they'll all be due together). Otherwise it starts a new shared cycle now.
        var schedule = snap.tabScheduledFrom ?? [:]
        if let anchor = batchAnchor[s] {
            schedule[t.rawValue] = anchor
            snap.tabScheduledFrom = schedule
            finishCommit(s, &snap, method: method)
            return
        }
        let others = s.jobs.filter { $0 != t && enabled(s, $0) }.compactMap { o -> Date? in
            snap.isEmpty(o) ? nil : (schedule[o.rawValue] ?? times[o.rawValue])
        }
        let fresh = others.filter { Date().timeIntervalSince($0) < Self.period }
        if !others.isEmpty, fresh.count == others.count, let anchor = fresh.min() {
            schedule[t.rawValue] = anchor
        } else {
            schedule[t.rawValue] = Date()
        }
        snap.tabScheduledFrom = schedule
        finishCommit(s, &snap, method: method)
    }

    /// Saves the snapshot and tidies the media cache.
    private func finishCommit(_ s: Source, _ snap: inout Snapshot, method: String) {
        snap.fetchedAt = Date()
        snap.method = method
        snapshots[s] = snap
        if let d = try? JSONEncoder().encode(snap) { try? d.write(to: fileURL(s), options: .atomic) }
        if s != .x {   // cached media for every app is kept; only what no snapshot uses is removed
            let all = Source.allCases.compactMap { snapshots[$0] }
            MediaCache.prune(keeping: all.flatMap { $0.forYou + $0.following + ($0.reels ?? []) },
                             stories: all.flatMap { $0.stories ?? [] })
        }
    }

    // MARK: - Actions (all in-app: direct request first, then the site's own page in a hidden view)

    enum ActionResult {
        case done
        case failed(String)
    }

    func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if toast == message { toast = nil }
        }
    }

    /// Runs something in a hidden page (kept in the view hierarchy while it works).
    private func withPage<T>(_ source: Source, _ body: (PageRunner) async -> T) async -> T {
        let runner = PageRunner(source: source)
        actionView = runner.webView
        let r = await body(runner)
        actionView = nil
        return r
    }

    private func withPage<T>(_ source: Source, _ body: (PageRunner) async throws -> T) async throws -> T {
        let runner = PageRunner(source: source)
        actionView = runner.webView
        defer { actionView = nil }
        return try await body(runner)
    }

    private func igRequest(_ path: String, method: String = "GET", form: [String: String] = [:]) async -> (Int, String) {
        await withPage(.instagram) { page in
            await page.prepareInstagram()
            return await page.instagramRequest(path, method: method, form: form)
        }
    }

    private func ok(_ r: (Int, String)) -> Bool { r.0 == 200 && r.1.contains("\"ok\"") }

    @discardableResult
    func toggleLike(_ post: Post) async -> ActionResult {
        let on = !(post.liked ?? false)
        updatePost(post.id) { $0.liked = on; $0.stats.likes += on ? 1 : -1 }
        var success = false
        var why = ""
        if post.isInstagram {
            let r = await igRequest("/api/v1/web/likes/\(post.id)/\(on ? "like" : "unlike")/", method: "POST")
            success = ok(r)
            why = "Instagram said \(r.0)"
        } else if post.isTikTok {
            success = await withPage(.tiktok) { page in
                await page.prepareTikTok(post)
                if await page.tiktokAPI("/api/commit/item/digg/", params: ["aweme_id": post.id, "type": on ? "1" : "0"]) == 0 { return true }
                return await page.tiktokPressLike(on: on)
            }
            why = "TikTok didn't accept it"
        } else {
            do {
                try await XClient(cookies: await XCookies.all()).like(post.id, on)
                success = true
            } catch {
                print("[FiniteFeed] like direct failed: \(error)")
                let r = await withPage(.x) { await $0.xPostAction(tweetID: post.id, action: on ? "like" : "unlike") }
                success = r == "ok"
                why = r
            }
        }
        if success { return .done }
        updatePost(post.id) { $0.liked = !on; $0.stats.likes -= on ? 1 : -1 }
        showToast("Couldn't \(on ? "like" : "unlike") that (\(why)).")
        return .failed(why)
    }

    @discardableResult
    func toggleRepost(_ post: Post) async -> ActionResult {
        guard !post.isInstagram else { return .done }
        let on = !(post.reposted ?? false)
        updatePost(post.id) { $0.reposted = on; $0.stats.reposts += on ? 1 : -1 }
        do {
            try await XClient(cookies: await XCookies.all()).repost(post.id, on)
            return .done
        } catch {
            print("[FiniteFeed] repost direct failed: \(error)")
        }
        let r = await withPage(.x) { await $0.xPostAction(tweetID: post.id, action: on ? "retweet" : "unretweet") }
        if r == "ok" { return .done }
        updatePost(post.id) { $0.reposted = !on; $0.stats.reposts -= on ? 1 : -1 }
        showToast("Couldn't \(on ? "repost" : "undo the repost") (\(r)).")
        return .failed(r)
    }

    /// Send a new X post, reply, quote, or Instagram comment.
    func send(_ draft: ComposeDraft, text: String) async -> ActionResult {
        var result = "ok"
        switch draft.kind {
        case .comment:
            guard let p = draft.post else { return .done }
            if p.isTikTok {
                let sent = await withPage(.tiktok) { page in
                    await page.prepareTikTok(p)
                    if await page.tiktokAPI("/api/comment/publish/", params: ["aweme_id": p.id, "text": text]) == 0 { return true }
                    return await page.tiktokTypeComment(text)
                }
                if !sent { result = "TikTok didn't accept it" }
            } else {
                let r = await igRequest("/api/v1/web/comments/\(p.id)/add/", method: "POST", form: ["comment_text": text])
                if !ok(r) { result = "Instagram said \(r.0)" }
            }
        case .newPost, .reply, .quote:
            let client = XClient(cookies: await XCookies.all())
            do {
                switch draft.kind {
                case .reply: try await client.post(text: text, replyTo: draft.post?.id)
                case .quote: try await client.post(text: text, quoteURL: draft.post?.url.absoluteString)
                default: try await client.post(text: text)
                }
            } catch {
                print("[FiniteFeed] post direct failed: \(error)")
                result = await withPage(.x) { page in
                    switch draft.kind {
                    case .reply: return await page.xPostAction(tweetID: draft.post?.id ?? "", action: "reply", text: text)
                    case .quote: return await page.xPostAction(tweetID: draft.post?.id ?? "", action: "quote", text: text)
                    default: return await page.xNewPost(text: text)
                    }
                }
            }
        }
        if result == "ok" {
            if let p = draft.post, draft.kind == .reply || draft.kind == .comment {
                updatePost(p.id) { $0.stats.replies += 1 }
            }
            return .done
        }
        showToast("Couldn't send that (\(result)).")
        return .failed(result)
    }

    // MARK: - Replies / comments (top 10, in the app)

    func xReplies(_ post: Post) async -> [Post] {
        do {
            let n = Controls.repliesCount
            let r = try await XClient(cookies: await XCookies.all()).replies(to: post.id, n: Controls.withFilterBuffer(n))
            return Array(Controls.filter(r).prefix(n))
        } catch {
            print("[FiniteFeed] replies direct failed: \(error)")
        }
        let n = Controls.repliesCount
        let cap = XPageCapture.thread(post.id, n: Controls.withFilterBuffer(n))
        actionView = cap.webView
        let all = await cap.run(extra: 4)
        actionView = nil
        return Array(Controls.filter(XClient.repliesOnly(all, focal: post.id, n: 50)).prefix(n))
    }

    func igComments(_ post: Post) async -> [Comment] {
        let r = await igRequest("/api/v1/media/\(post.id)/comments/?can_support_threading=true&permalink_enabled=false")
        guard r.0 == 200, let obj = JSON.parse(r.1) as? [String: Any],
              let raw = obj["comments"] as? [[String: Any]] else {
            print("[FiniteFeed] comments failed: \(r.0) \(r.1.prefix(200))")
            return []
        }
        let all: [Comment] = raw.compactMap { c in
            guard let text = c["text"] as? String, let user = c["user"] as? [String: Any],
                  let username = user["username"] as? String else { return nil }
            let id = (c["pk"] as? String) ?? (c["pk"] as? NSNumber)?.stringValue ?? UUID().uuidString
            return Comment(
                id: id,
                author: Author(name: username, handle: username, avatar: user["profile_pic_url"] as? String),
                text: text,
                likes: (c["comment_like_count"] as? NSNumber)?.intValue ?? 0,
                createdAt: (c["created_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            )
        }
        return Array(all.filter(Controls.allowed).prefix(Controls.repliesCount))
    }

    /// TikTok comments: one direct request first; the video's page in a hidden view as a fallback.
    func ttComments(_ post: Post) async -> [Comment] {
        let n = Controls.repliesCount
        let direct = await TikTok.fetchComments(post, count: Controls.withFilterBuffer(n))
        if !direct.comments.isEmpty {
            commentsInfo[post.id] = nil
            return Array(direct.comments.filter(Controls.allowed).prefix(n))
        }
        let cap = TikTokCapture(.comments(post), want: Controls.withFilterBuffer(n))
        actionView = cap.webView
        let r = await cap.run(timeout: 20)
        actionView = nil
        commentsInfo[post.id] = r.comments.isEmpty
            ? "TikTok didn't return comments (\(direct.info); page: \(r.summary))."
            : nil
        return Array(r.comments.filter(Controls.allowed).prefix(n))
    }

    /// Why comments didn't load, shown under "No comments to show".
    @Published private(set) var commentsInfo: [String: String] = [:]

    /// One TikTok video from a link.
    func ttSingle(_ url: URL) async throws -> Post {
        guard await SiteCookies.isLoggedIn(.tiktok) else { throw FeedError.loggedOut }
        var post: Post?
        var firstError = ""
        // Fast way: just that video's page, read directly.
        do {
            let p = try await TikTok.fetchSingle(url)
            if p.media.first?.video != nil || p.media.first?.type == "photo" { post = p }
            else { firstError = "no video file in TikTok's page data" }
        } catch {
            firstError = error.localizedDescription
            print("[FiniteFeed] tiktok single direct failed: \(error)")
            if case FeedError.bad(let m) = error, m.contains("private") || m.contains("deleted") { throw error }
        }
        // Fallback: the hidden page (slower), at most 12 seconds.
        if post == nil {
            let cap = TikTokCapture(.single(await TikTok.resolve(url)), want: 1)
            actionView = cap.webView
            let r = await cap.run(timeout: 8)
            actionView = nil
            if let p = r.posts.first, p.media.first?.video != nil || p.media.first?.type == "photo" {
                post = p
            } else {
                throw FeedError.bad(r.captcha ? "TikTok asked for a puzzle to be solved"
                                    : "no video found (direct: \(firstError); page: \(r.summary))")
            }
        }
        let saved = await localizeTT([post!])
        profilePosts["link:\(saved[0].id)"] = saved   // so likes on it stay in sync
        return saved[0]
    }

    private func ttProfile(_ handle: String, n: Int) async throws -> (Profile, [Post]) {
        let cap = TikTokCapture(.profile(handle), want: Controls.withFilterBuffer(n))
        actionView = cap.webView
        let r = await cap.run()
        actionView = nil
        if r.profile == nil && r.loggedOut { throw FeedError.loggedOut }
        if r.profile == nil && r.captcha { throw FeedError.bad("TikTok asked for a puzzle to be solved") }
        guard let profile = r.profile ?? r.posts.first.map({
            Profile(source: .tiktok, handle: $0.author.handle, name: $0.author.name, avatar: $0.author.avatar)
        }) else { throw FeedError.bad("couldn't load @\(handle)") }
        let newest = r.posts.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        let posts = Array(Controls.filter(newest).prefix(n))
        return (profile, await localizeTT(posts))
    }

    /// The latest copy of a post (like state etc.) from any snapshot or open profile.
    func livePost(_ id: String) -> Post? {
        for s in Source.allCases {
            if let snap = snapshots[s],
               let p = (snap.forYou + snap.following + (snap.reels ?? [])).first(where: { $0.id == id }) { return p }
        }
        for list in profilePosts.values { if let p = list.first(where: { $0.id == id }) { return p } }
        return nil
    }

    /// Changes one post wherever it appears in the saved snapshots.
    private func updatePost(_ id: String, _ change: (inout Post) -> Void) {
        for s in Source.allCases {
            guard var snap = snapshots[s] else { continue }
            var touched = false
            for i in snap.forYou.indices where snap.forYou[i].id == id { change(&snap.forYou[i]); touched = true }
            for i in snap.following.indices where snap.following[i].id == id { change(&snap.following[i]); touched = true }
            if var reels = snap.reels {
                for i in reels.indices where reels[i].id == id { change(&reels[i]); touched = true }
                snap.reels = reels
            }
            if touched {
                snapshots[s] = snap
                if let d = try? JSONEncoder().encode(snap) { try? d.write(to: fileURL(s), options: .atomic) }
            }
        }
        for (k, var list) in profilePosts {
            var touched = false
            for i in list.indices where list[i].id == id { change(&list[i]); touched = true }
            if touched { profilePosts[k] = list }
        }
        // Posts shown from a trend's top posts aren't in a snapshot; keep them in sync too.
        for (k, var list) in trendCache {
            var touched = false
            for i in list.indices where list[i].id == id { change(&list[i]); touched = true }
            if touched { trendCache[k] = list }
        }
    }

    // MARK: - Trend top posts

    @Published private(set) var trendCache: [String: [Post]] = [:]

    static func trendKey(_ trend: Trend) -> String { "\(trend.name)#\(Controls.trendPostsCount)" }

    /// Top posts for a trend or headline (Settings: 3–25, default 10): direct search first,
    /// X's own search page as a fallback.
    func topPosts(for trend: Trend) async -> [Post] {
        let key = Self.trendKey(trend)
        if let cached = trendCache[key] { return cached }
        let n = Controls.trendPostsCount
        let want = Controls.withFilterBuffer(n)
        var posts: [Post] = []
        do {
            posts = try await XClient(cookies: await XCookies.all()).topPosts(query: trend.name, n: want)
        } catch {
            print("[FiniteFeed] trend search direct failed: \(error)")
            while running { try? await Task.sleep(nanoseconds: 300_000_000) }
            running = true
            let cap = XPageCapture.search(trend.name, n: want)
            captureView = cap.webView
            posts = await cap.run()
            captureView = nil
            running = false
        }
        posts = Array(Controls.filter(posts).prefix(n))
        if !posts.isEmpty { trendCache[key] = posts }
        return posts
    }

    // MARK: - Profiles (in the app; never the website)

    @Published private(set) var profilePosts: [String: [Post]] = [:]   // live like state for open profiles

    /// A profile and its latest posts (Settings: 3–25, default 10).
    func profile(_ ref: ProfileRef) async throws -> (Profile, [Post]) {
        let n = Controls.profilePostsCount
        let result: (Profile, [Post])
        switch ref.source {
        case .x: result = try await xProfile(ref.handle, n: n)
        case .instagram: result = try await igProfile(ref.handle, n: n)
        case .tiktok: result = try await ttProfile(ref.handle, n: n)
        }
        profilePosts[ref.id] = result.1
        return result
    }

    private func xProfile(_ handle: String, n: Int) async throws -> (Profile, [Post]) {
        do {
            let r = try await XClient(cookies: await XCookies.all()).profile(handle, n: n)
            return (r.0, r.1)
        } catch FeedError.loggedOut {
            throw FeedError.loggedOut
        } catch {
            print("[FiniteFeed] profile direct failed: \(error)")
        }
        // Fallback: X's own profile page in a hidden view.
        let cap = XPageCapture.profile(handle, n: n * 2)
        var found: Profile?
        cap.onBody = { obj in if found == nil { found = ProfileParser.xUser(in: obj, handle: handle) } }
        actionView = cap.webView
        let all = await cap.run()
        actionView = nil
        let posts = ProfileParser.ownPosts(all, handle: handle, n: n)
        guard let profile = found ?? posts.first.map({ p in
            let a = p.author.handle.lowercased() == handle.lowercased() ? p.author : (p.repostedBy ?? p.author)
            return Profile(source: .x, handle: a.handle, name: a.name, avatar: a.avatar, followers: a.followers)
        }) else { throw FeedError.bad("couldn't load @\(handle)") }
        return (profile, posts)
    }

    private func igProfile(_ username: String, n: Int) async throws -> (Profile, [Post]) {
        let safe = username.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "._"))) ?? username
        return try await withPage(.instagram) { page -> (Profile, [Post]) in
            await page.prepareInstagram()
            let info = await page.instagramRequest("/api/v1/users/web_profile_info/?username=\(safe)")
            guard info.0 == 200, let profile = ProfileParser.igUser(fromBody: info.1, handle: username) else {
                print("[FiniteFeed] ig profile failed: \(info.0) \(info.1.prefix(200))")
                throw info.0 == 401 || info.0 == 403 ? FeedError.loggedOut : FeedError.http(info.0, "Instagram profile")
            }
            if profile.isPrivate { return (profile, []) }
            var posts: [Post] = []
            if let id = profile.userID {
                let feed = await page.instagramRequest("/api/v1/feed/user/\(id)/?count=\(min(Controls.withFilterBuffer(n), 33))")
                if feed.0 == 200 { posts = InstagramParser.posts(fromBody: feed.1) }
                else { print("[FiniteFeed] ig profile feed failed: \(feed.0)") }
            }
            let h = profile.handle.lowercased()
            posts = Array(Controls.filter(posts.filter { $0.author.handle.lowercased() == h }).prefix(n))
            return (profile, await MediaCache.localize(posts))
        }
    }

    private func igNote(_ shown: Int, accounts: Int, since: Date) -> String {
        let when = since.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return accounts > shown ? "One post each from \(shown) of \(accounts) accounts that posted since \(when)"
                                : "One post each from the \(shown) accounts that posted since \(when)"
    }

    private func note(_ shown: Int, of pool: Int, since: Date) -> String {
        let when = since.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return pool > shown ? "Top \(shown) of \(pool) posts since \(when), ranked by how well each did for its author"
                            : "All \(shown) posts since \(when)"
    }

    func logOut(_ s: Source) async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let domains: [String]
        switch s {
        case .x: domains = ["x.com", "twitter.com", "twimg.com"]
        case .instagram: domains = ["instagram.com", "cdninstagram.com"]
        case .tiktok: domains = ["tiktok.com", "tiktokv.com", "tiktokcdn.com", "ttwstatic.com", "byteoversea.com", "ibytedtos.com"]
        }
        let matching = records.filter { r in domains.contains { r.displayName.contains($0) } }
        await store.removeData(ofTypes: types, for: matching)
        for t in s.jobs { statuses[key(s, t)] = .needsLogin }
    }

}
