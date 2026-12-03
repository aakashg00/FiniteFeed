import Foundation
import WebKit

// TikTok, web-view only. TikTok signs every API request with codes made by obfuscated code on
// its site, so the app never calls the API itself: it loads TikTok's own pages in a hidden view
// and copies what those pages fetch. Likes and comments are made from inside a TikTok page too.

enum TikTok {
    /// Desktop Safari: TikTok's mobile site keeps pushing the app and shows less.
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    /// Hidden views are phone-sized; zooming out gives TikTok a desktop-width page.
    static let pageZoom: CGFloat = 0.38

    /// Follows a short share link (vm.tiktok.com/…, tiktok.com/t/…) to the real video address.
    static func resolve(_ url: URL) async -> URL {
        if TikTokCapture.videoID(url) != nil { return url }
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        guard let (_, resp) = try? await URLSession(configuration: .ephemeral).data(for: req),
              let final = resp.url else { return url }
        print("[FiniteFeed] tiktok link resolved to \(final.path)")
        return final
    }

    /// One video, fast: downloads just that video's page and reads the video from the data TikTok
    /// embeds in it (no hidden page, no related videos). Also saves the cookies TikTok sets on that
    /// page (e.g. tt_chain_token), which its video files need.
    @MainActor
    static func fetchSingle(_ url: URL) async throws -> Post {
        // A few variations, fastest first: TikTok sometimes leaves the video out of the page for one
        // kind of visitor but not another (logged in or not, desktop or phone).
        let phoneUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        var reasons: [String] = []
        for (withCookies, ua) in [(true, userAgent), (false, userAgent), (false, phoneUA)] {
            do {
                let p = try await fetchSingleOnce(url, withCookies: withCookies, ua: ua)
                if p.media.first?.video != nil || p.media.first?.type == "photo" { return p }
                reasons.append("no video file")
            } catch {
                if case FeedError.bad(let m) = error, m.contains("private") || m.contains("deleted") { throw error }
                reasons.append(error.localizedDescription)
            }
        }
        throw FeedError.bad(reasons.joined(separator: " / "))
    }

    @MainActor
    private static func fetchSingleOnce(_ url: URL, withCookies: Bool, ua: String) async throws -> Post {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cookies = withCookies ? await SiteCookies.all(for: "tiktok.com") : []
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        if !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let (data, resp) = try await URLSession(configuration: config).data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw FeedError.bad("no answer from TikTok") }
        print("[FiniteFeed] tiktok single page (cookies \(withCookies)): \(http.statusCode) \(http.url?.path ?? "") \(data.count) bytes")

        // Keep the cookies this page set: TikTok's video files often need them.
        if let final = http.url {
            let fields = http.allHeaderFields.reduce(into: [String: String]()) { r, kv in
                if let k = kv.key as? String, let v = kv.value as? String { r[k] = v }
            }
            for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: final) { await store.setCookie(c) }
        }

        let html = String(decoding: data, as: UTF8.self)
        guard let json = embeddedJSON(html) else {
            throw FeedError.bad("TikTok's page had no video data (HTTP \(http.statusCode))")
        }
        let root = JSON.parse(json)
        let scope = (root as? [String: Any])?["__DEFAULT_SCOPE__"] as? [String: Any]
        let detail = scope?["webapp.video-detail"] as? [String: Any]
        if let code = (detail?["statusCode"] as? NSNumber)?.intValue, code != 0 {
            let why: String
            switch code {
            case 10204: why = "the video doesn't exist or was deleted"
            case 10216, 10222: why = "the video is private"
            default: why = "TikTok said \(code) \(detail?["statusMsg"] as? String ?? "")"
            }
            throw FeedError.bad(why)
        }
        let item = ((detail?["itemInfo"] as? [String: Any])?["itemStruct"]) ?? root as Any
        let id = TikTokCapture.videoID(http.url)
        let posts = TikTokParser.posts(item, lenient: true)
        guard let post = posts.first(where: { id == nil || $0.id == id }) ?? posts.first else {
            throw FeedError.bad("couldn't read the video from TikTok's page")
        }
        return post
    }

    /// A video's top comments in one direct request (TikTok's comment list doesn't need the
    /// signed parameters most of its API does). Returns the comments and a short diagnostic.
    @MainActor
    static func fetchComments(_ post: Post, count: Int) async -> (comments: [Comment], info: String) {
        let cookies = await SiteCookies.all(for: "tiktok.com")
        var c = URLComponents(string: "https://www.tiktok.com/api/comment/list/")!
        c.queryItems = [
            "aid": "1988", "app_name": "tiktok_web", "app_language": "en", "device_platform": "web_pc",
            "aweme_id": post.id, "count": "\(min(max(count, 20), 50))", "cursor": "0",
            "browser_language": "en-US", "browser_name": "Mozilla", "browser_platform": "MacIntel",
            "os": "mac", "region": "US", "screen_width": "1440", "screen_height": "900",
        ].map { URLQueryItem(name: $0.key, value: $0.value) }
        if let token = cookies.first(where: { $0.name == "msToken" })?.value {
            c.queryItems?.append(URLQueryItem(name: "msToken", value: token))
        }
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 15
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(videoURL(post).absoluteString, forHTTPHeaderField: "Referer")
        req.setValue("https://www.tiktok.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        do {
            let (data, resp) = try await URLSession(configuration: config).data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data, as: UTF8.self)
            let list = TikTokParser.comments(fromBody: body)
            let status = ((JSON.parse(body) as? [String: Any])?["status_code"] as? NSNumber)?.intValue
            let info = "direct: HTTP \(code), \(data.count) bytes, status \(status.map(String.init) ?? "?"), \(list.count) comments"
            print("[FiniteFeed] tiktok comments \(info)")
            return (list, info)
        } catch {
            return ([], "direct: \(error.localizedDescription)")
        }
    }

    /// The JSON TikTok embeds in its pages (newer and older names).
    static func embeddedJSON(_ html: String) -> String? {
        for id in ["__UNIVERSAL_DATA_FOR_REHYDRATION__", "SIGI_STATE"] {
            guard let tag = html.range(of: "id=\"\(id)\""),
                  let open = html.range(of: ">", range: tag.upperBound..<html.endIndex),
                  let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex) else { continue }
            return String(html[open.upperBound..<close.lowerBound])
        }
        return nil
    }

    static func videoURL(_ post: Post) -> URL {
        URL(string: "https://www.tiktok.com/@\(post.author.handle)/video/\(post.id)")!
    }

    /// Video files only download with your TikTok cookies and a tiktok.com referer.
    @MainActor
    static func mediaHeaders() async -> [String: String] {
        let cookies = await SiteCookies.all(for: "tiktok.com")
        return [
            "Referer": "https://www.tiktok.com/",
            "User-Agent": userAgent,
            "Cookie": cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
        ]
    }
}

// MARK: - Parser

/// Finds TikTok videos anywhere in TikTok's JSON (API responses or the page's embedded data).
enum TikTokParser {
    typealias Obj = [String: Any]

    /// `lenient`: also keep videos whose data has no video file yet (only a cover); the file can
    /// come from the page's player instead (used for a single video opened from a link).
    static func posts(fromBody body: String, lenient: Bool = false) -> [Post] {
        guard let root = JSON.parse(body) else { return [] }
        return posts(root, lenient: lenient)
    }

    static func posts(_ root: Any, lenient: Bool = false) -> [Post] {
        var out: [Post] = []
        var seen = Set<String>()
        walk(root, lenient, &out, &seen)
        return out
    }

    private static func walk(_ v: Any, _ lenient: Bool, _ out: inout [Post], _ seen: inout Set<String>) {
        if let d = v as? Obj {
            if let p = item(d, lenient: lenient) {
                if seen.insert(p.id).inserted { out.append(p) }
                return
            }
            for (_, c) in d { walk(c, lenient, &out, &seen) }
        } else if let a = v as? [Any] {
            for c in a { walk(c, lenient, &out, &seen) }
        }
    }

    static func str(_ v: Any?) -> String? {
        if let s = v as? String, !s.isEmpty { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func int(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return max(0, n.intValue) }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func first(_ v: Any?) -> String? {
        if let s = v as? String, s.hasPrefix("http") { return s }
        if let a = v as? [Any] { return a.compactMap { $0 as? String }.first { $0.hasPrefix("http") } }
        if let d = v as? Obj { return first(d["UrlList"] ?? d["urlList"] ?? d["url_list"]) }
        return nil
    }

    /// The version TikTok's own web player uses (playAddr), which has sound. Smaller "bitrate"
    /// versions are only a fallback: some of them can be video-only, which plays silently.
    private static func videoFile(_ video: Obj) -> String? {
        if let u = first(video["playAddr"]) { return u }
        if let infos = video["bitrateInfo"] as? [Obj] {
            let urls = infos.sorted { int($0["Bitrate"]) > int($1["Bitrate"]) }
                .compactMap { ($0["PlayAddr"] as? Obj).flatMap { first($0) } }
            if let u = urls.first { return u }
        }
        return first(video["downloadAddr"])
    }

    private static func item(_ d: Obj, lenient: Bool = false) -> Post? {
        guard let id = str(d["id"]), id.count >= 10, d["video"] != nil || d["imagePost"] != nil else { return nil }
        // Usually "author" is an object; some embedded page data has just the username plus flat fields.
        var author = d["author"] as? Obj ?? [:]
        if let name = d["author"] as? String {
            author = ["uniqueId": name, "nickname": d["nickname"] ?? name, "avatarThumb": d["avatarThumb"] ?? ""]
        }
        guard let handle = str(author["uniqueId"]) else { return nil }
        if d["isAd"] as? Bool == true || d["adAuthorization"] as? Bool == true || d["ad_info"] != nil { return nil }

        var media: [MediaItem] = []
        if let video = d["video"] as? Obj, let file = videoFile(video) {
            let cover = first(video["cover"]) ?? first(video["originCover"]) ?? first(video["dynamicCover"]) ?? ""
            media.append(MediaItem(type: "video", src: cover, video: file))
        } else if let images = (d["imagePost"] as? Obj)?["images"] as? [Obj] {
            for img in images.prefix(10) {
                if let u = first((img["imageURL"] as? Obj) ?? img["displayImage"]) {
                    media.append(MediaItem(type: "photo", src: u))
                }
            }
        }
        if media.isEmpty, lenient, let video = d["video"] as? Obj {
            let cover = first(video["cover"]) ?? first(video["originCover"]) ?? first(video["dynamicCover"]) ?? ""
            media.append(MediaItem(type: "video", src: cover, video: nil))
        }
        guard !media.isEmpty else { return nil }

        let stats = (d["statsV2"] as? Obj) ?? (d["stats"] as? Obj) ?? [:]
        let authorStats = (d["authorStats"] as? Obj) ?? (d["authorStatsV2"] as? Obj)
        let name = str(author["nickname"]) ?? handle
        return Post(
            id: id,
            url: URL(string: "https://www.tiktok.com/@\(handle)/video/\(id)")!,
            author: Author(name: name, handle: handle,
                           avatar: str(author["avatarThumb"]) ?? str(author["avatarMedium"]),
                           followers: authorStats.map { int($0["followerCount"]) }),
            text: str(d["desc"]) ?? "",
            links: [],
            media: media,
            createdAt: (Double(str(d["createTime"]) ?? "")).map { Date(timeIntervalSince1970: $0) },
            stats: Stats(replies: int(stats["commentCount"]), reposts: int(stats["shareCount"]),
                         likes: int(stats["diggCount"]), views: int(stats["playCount"])),
            repostedBy: nil,
            quote: [],
            liked: d["digged"] as? Bool
        )
    }

    /// Comments from /api/comment/list/ responses.
    static func comments(fromBody body: String) -> [Comment] {
        guard let obj = JSON.parse(body) as? Obj, let list = obj["comments"] as? [Obj] else { return [] }
        return list.compactMap { c in
            guard let text = str(c["text"]), let user = c["user"] as? Obj, let handle = str(user["unique_id"]) else { return nil }
            let avatar = first((user["avatar_thumb"] as? Obj) ?? [:])
            return Comment(
                id: str(c["cid"]) ?? UUID().uuidString,
                author: Author(name: str(user["nickname"]) ?? handle, handle: handle, avatar: avatar),
                text: text,
                likes: int(c["digg_count"]),
                createdAt: (c["create_time"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
        }
    }

    /// A profile from the page's embedded data or /api/user/detail/ (both have userInfo).
    static func profile(fromBody body: String, handle: String) -> Profile? {
        guard let root = JSON.parse(body) else { return nil }
        var found: Profile?
        findUserInfo(root, handle.lowercased(), &found)
        return found
    }

    private static func findUserInfo(_ v: Any, _ h: String, _ found: inout Profile?) {
        guard found == nil else { return }
        if let d = v as? Obj {
            if let info = d["userInfo"] as? Obj, let user = info["user"] as? Obj,
               let handle = str(user["uniqueId"]), handle.lowercased() == h {
                let stats = (info["statsV2"] as? Obj) ?? (info["stats"] as? Obj) ?? [:]
                found = Profile(
                    source: .tiktok, handle: handle,
                    name: str(user["nickname"]) ?? handle,
                    avatar: str(user["avatarMedium"]) ?? str(user["avatarThumb"]),
                    bio: str(user["signature"]),
                    followers: int(stats["followerCount"]),
                    following: int(stats["followingCount"]),
                    postCount: int(stats["videoCount"]),
                    isPrivate: user["privateAccount"] as? Bool ?? false,
                    userID: str(user["secUid"]))
                return
            }
            for (_, c) in d { findUserInfo(c, h, &found) }
        } else if let a = v as? [Any] {
            for c in a { findUserInfo(c, h, &found) }
        }
    }
}

// MARK: - Hidden-page capture

/// Loads one TikTok page invisibly and keeps what it fetches: videos (For You, Following, a
/// profile), comments (a video page), and account info (a profile). Videos on the page are kept
/// muted and paused, and NoTracking drops TikTok's view/analytics logging.
@MainActor
final class TikTokCapture: NSObject, WKScriptMessageHandler {
    enum Page {
        case forYou, following
        case profile(String)
        case comments(Post)
        case single(URL)   // one video from a link (short vm.tiktok.com links redirect to it)

        var url: URL {
            switch self {
            case .forYou: return URL(string: "https://www.tiktok.com/foryou")!
            case .following: return URL(string: "https://www.tiktok.com/following")!
            case .profile(let h): return URL(string: "https://www.tiktok.com/@\(h)")!
            case .comments(let p): return TikTok.videoURL(p)
            case .single(let u): return u
            }
        }
    }

    struct Result {
        var posts: [Post] = []
        var comments: [Comment] = []
        var profile: Profile?
        var loggedOut = false
        var captcha = false
        var responses = 0
        var fromPanel = false
        var itemsSeen = 0
        var commentAnswers: [String] = []   // "status/bytes" of each comment-list answer the page got
        var targetMentioned = false
        var finalPath = ""
        /// Short description of what happened, shown when nothing was found.
        var summary: String {
            "\(responses) responses\(commentAnswers.isEmpty ? "" : ", comment answers \(commentAnswers.joined(separator: " "))"), \(itemsSeen) videos seen\(targetMentioned ? ", linked video mentioned" : "")\(finalPath.isEmpty ? "" : ", page \(finalPath)")"
                + "\(captcha ? ", puzzle shown" : "")\(loggedOut ? ", logged out" : "")"
        }
    }

    let webView: WKWebView
    private let page: Page
    private let want: Int
    private var result = Result()
    private var seenPosts = Set<String>()
    private var seenComments = Set<String>()
    private var commentPages = 0
    private var domComments: [Comment] = []
    private var domChangedAt = Date.distantFuture

    /// "1.2K" → 1200.
    static func count(_ s: String) -> Int {
        let t = s.trimmingCharacters(in: .whitespaces).uppercased()
        let mult: Double = t.hasSuffix("K") ? 1_000 : t.hasSuffix("M") ? 1_000_000 : 1
        return Int((Double(t.trimmingCharacters(in: CharacterSet(charactersIn: "KM"))) ?? 0) * mult)
    }
    private var firstCommentsAt = Date.distantFuture
    private var singleID: String?
    private var domVideo: String?   // the linked video's file, read from the page's player

    init(_ page: Page, want: Int) {
        self.page = page
        self.want = want
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = TikTok.userAgent
        webView.pageZoom = TikTok.pageZoom
        super.init()
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(NoTracking.script(for: .tiktok))
        if case .single(let u) = page, let id = Self.videoID(u) {
            singleID = id
            ucc.addUserScript(WKUserScript(source: "window.__ffItem = '\(id)';",
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if case .comments(let p) = page {
            webView.pageZoom = 0.28   // wide desktop layout, where the comments column is shown
            ucc.addUserScript(WKUserScript(source: "window.__ffAweme = '\(p.id.filter(\.isNumber))';",
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: Self.js(scroll: {
            switch page { case .comments, .single: return false; default: return true }
        }()), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "tt")
    }

    func run(timeout: TimeInterval = 25) async -> Result {
        webView.load(URLRequest(url: page.url))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !enough {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if result.captcha || result.loggedOut { break }
        }
        // Give the page one more look at its embedded data and login state.
        _ = try? await webView.evaluateJavaScript("window.__ffTTReport && window.__ffTTReport()")
        try? await Task.sleep(nanoseconds: 300_000_000)
        if case .comments = page, result.comments.isEmpty { result.comments = domComments; result.fromPanel = !domComments.isEmpty }
        result.finalPath = webView.url?.path ?? ""
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "tt")
        print("[FiniteFeed] tiktok \(page.url.path): \(result.responses) responses, \(result.posts.count) videos, "
              + "\(result.comments.count) comments, profile \(result.profile != nil), captcha \(result.captcha), loggedOut \(result.loggedOut)")
        return result
    }

    private var enough: Bool {
        switch page {
        case .forYou, .following: return result.posts.count >= want
        case .profile: return result.profile != nil && (result.profile?.isPrivate == true || result.posts.count >= want)
        // A video's first page of comments is all that's shown, even if it has fewer than wanted.
        case .single: return result.posts.first?.media.first?.video != nil
        case .comments:
            if result.comments.count >= want || (commentPages > 0 && Date() > firstCommentsAt + 1) { return true }
            // Comments read from the panel: done once there are enough, or a little after they stop growing.
            return domComments.count >= want || (!domComments.isEmpty && Date() > domChangedAt + 3)
        }
    }

    func userContentController(_ u: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let msg = message.body as? [String: Any], let kind = msg["kind"] as? String else { return }
        switch kind {
        case "captcha": result.captcha = true
        case "commentResp":
            result.commentAnswers.append("\((msg["status"] as? NSNumber)?.intValue ?? 0)/\((msg["len"] as? NSNumber)?.intValue ?? 0)b")
        case "domVideo":
            guard let src = msg["src"] as? String, src.hasPrefix("http") else { return }
            domVideo = src
            if var p = result.posts.first, p.media.first?.video == nil {
                p.media[0].video = src
                if p.media[0].src.isEmpty, let poster = msg["poster"] as? String { p.media[0].src = poster }
                result.posts = [p]
            }
        case "domComments":
            guard let items = msg["items"] as? [[String: Any]] else { return }
            if items.count != domComments.count { domChangedAt = Date() }
            domComments = items.compactMap { i in
                guard let text = i["text"] as? String, !text.isEmpty else { return nil }
                let handle = (i["handle"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (i["name"] as? String ?? "")
                return Comment(id: "dom-\(i["idx"] as? Int ?? 0)-\(text.hashValue)",
                               author: Author(name: i["name"] as? String ?? handle, handle: handle,
                                              avatar: (i["avatar"] as? String).flatMap { $0.isEmpty ? nil : $0 }),
                               text: text, likes: Self.count(i["likes"] as? String ?? ""), createdAt: nil)
            }
        case "loggedOut": result.loggedOut = true
        case "body":
            guard let body = msg["body"] as? String else { return }
            result.responses += 1
            let url = msg["url"] as? String ?? ""
            if url.contains("comment/list") || body.contains("\"comments\"") {
                commentPages += 1
                if commentPages == 1 { firstCommentsAt = Date() }
                for c in TikTokParser.comments(fromBody: body) where seenComments.insert(c.id).inserted {
                    result.comments.append(c)
                }
                return
            }
            if case .profile(let h) = page, result.profile == nil {
                result.profile = TikTokParser.profile(fromBody: body, handle: h)
            }
            if case .comments = page { return }   // the video page's own data isn't needed
            var isSingle = false
            if case .single = page { isSingle = true }
            var posts = TikTokParser.posts(fromBody: body, lenient: isSingle)
            result.itemsSeen += posts.count
            if isSingle, let id = singleID, body.contains(id) { result.targetMentioned = true }
            if case .single = page {
                // Only the linked video, not the related videos the page also loads.
                if let id = singleID ?? Self.videoID(webView.url) {
                    posts = posts.filter { $0.id == id }
                } else if !url.hasPrefix("embedded:") && !url.contains("item/detail") {
                    posts = []
                }
                posts = Array(posts.prefix(1))
            }
            if case .profile(let h) = page { posts = posts.filter { $0.author.handle.lowercased() == h.lowercased() } }
            if isSingle {
                // Keep the best copy of the linked video: one with a video file beats one without.
                if let p = posts.first, result.posts.first?.media.first?.video == nil {
                    var p = p
                    if p.media.first?.video == nil, let src = domVideo { p.media[0].video = src }
                    result.posts = [p]
                }
                return
            }
            for p in posts where seenPosts.insert(p.id).inserted { result.posts.append(p) }
        default: break
        }
    }

    /// The numeric video id in a tiktok.com/@user/video/<id> address.
    static func videoID(_ url: URL?) -> String? {
        guard let parts = url?.pathComponents, let i = parts.firstIndex(of: "video"), i + 1 < parts.count else { return nil }
        let id = parts[i + 1]
        return id.allSatisfy(\.isNumber) ? id : nil
    }

    private static func js(scroll: Bool) -> String {
        #"""
        (() => {
          if (window.__ffTT) return;
          window.__ffTT = true;
          const post = (m) => {
            try { if (window.__ffMark) window.__ffMark(m); } catch (e) {}
            try { window.webkit.messageHandlers.tt.postMessage(m); } catch (e) {}
          };
          const WANT = /item_list|recommend|following|comment\/list|user\/detail|item\/detail|preload/;
          const maybe = (url, t, status) => {
            if (/comment\/list/.test(String(url || ''))) post({ kind: 'commentResp', status: status || 0, len: (t || '').length });
            if (typeof t !== 'string' || t.length < 20) return;
            if (WANT.test(String(url || '')) || t.indexOf('"itemList"') !== -1 || t.indexOf('"comments"') !== -1) {
              post({ kind: 'body', url: String(url || ''), body: t });
            }
          };
          const oOpen = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (m, u) { this.__ffUrl = u; return oOpen.apply(this, arguments); };
          const oSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.send = function () {
            this.addEventListener('load', () => {
              try {
                if (this.responseType === '' || this.responseType === 'text') maybe(this.__ffUrl, this.responseText, this.status);
                else if (this.responseType === 'json') maybe(this.__ffUrl, JSON.stringify(this.response), this.status);
              } catch (e) {}
            });
            return oSend.apply(this, arguments);
          };
          const oFetch = window.fetch;
          window.fetch = async function (input) {
            const res = await oFetch.apply(this, arguments);
            try {
              const url = typeof input === 'string' ? input : (input && input.url);
              if (WANT.test(String(url || ''))) res.clone().text().then((t) => maybe(url, t, res.status)).catch(() => {});
            } catch (e) {}
            return res;
          };
          // The page's embedded data (profiles, a video's details, sometimes the first videos).
          window.__ffTTReport = () => {
            for (const id of ['__UNIVERSAL_DATA_FOR_REHYDRATION__', 'SIGI_STATE', '__NEXT_DATA__']) {
              const el = document.getElementById(id);
              if (el && el.textContent) post({ kind: 'body', url: 'embedded:' + id, body: el.textContent });
            }
            if (document.querySelector('#captcha-verify-container, .captcha_verify_container, #captcha_container, [class*="captcha-verify"]')) {
              post({ kind: 'captcha' });
            }
            if (/\/login/.test(location.pathname)) post({ kind: 'loggedOut' });
          };
          document.addEventListener('DOMContentLoaded', () => setTimeout(window.__ffTTReport, 500));
          // Keep every video muted and paused: loading the feed shouldn't count as watching.
          setInterval(() => {
            document.querySelectorAll('video').forEach((v) => { v.muted = true; if (!v.paused) v.pause(); });
            if (document.querySelector('#captcha-verify-container, .captcha_verify_container, #captcha_container')) post({ kind: 'captcha' });
          }, 300);
          if (window.__ffItem) {
            // The page's own player has the linked video's file; report it.
            let sent = '';
            setInterval(() => {
              const v = document.querySelector('video');
              if (!v) return;
              const src = v.currentSrc || v.src || ((v.querySelector('source') || {}).src) || '';
              if (src && src.startsWith('http') && src !== sent) {
                sent = src;
                post({ kind: 'domVideo', src, poster: v.poster || '' });
              }
            }, 700);
            // One video from a link: also ask for its details directly (TikTok's code signs it).
            setTimeout(() => {
              const x = new XMLHttpRequest();
              x.open('GET', '/api/item/detail/?itemId=' + window.__ffItem + '&aid=1988&app_name=tiktok_web&device_platform=web_pc', true);
              x.withCredentials = true;
              x.send();
            }, 4000);
          }
          if (window.__ffAweme) {
            // Video page: open the comments panel (TikTok loads comments only then). If none have
            // arrived after a while, ask for them from inside the page (TikTok's code signs it).
            let gotComments = false;
            const mark = (m) => { if (m.kind === 'body' && /comment\/list/.test(m.url)) gotComments = true; };
            window.__ffMark = mark;
            let tries = 0;
            const openPanel = () => {
              if (gotComments || tries++ > 8) return;
              const icon = document.querySelector('[data-e2e="comment-icon"], [data-e2e="browse-comment-icon"], [data-e2e="comment-count"]');
              const btn = icon && (icon.closest('button') || icon);
              if (btn) btn.click();
              document.querySelectorAll('[role="tab"], button').forEach((el) => {
                if (/^\s*comments?\b/i.test(el.textContent || '') && el.getAttribute('aria-selected') !== 'true') el.click();
              });
              setTimeout(openPanel, 1500);
            };
            setTimeout(openPanel, 2500);
            // Fallback: read the comments TikTok has drawn in its comment panel.
            const readPanel = () => {
              const out = [];
              document.querySelectorAll('[data-e2e="comment-level-1"]').forEach((textEl, i) => {
                const item = textEl.closest('[class*="CommentItem"], [class*="DivCommentContentContainer"], [class*="CommentObject"], li') || textEl.parentElement;
                const nameEl = item && item.querySelector('[data-e2e="comment-username-1"], a[href^="/@"]');
                const href = nameEl && (nameEl.getAttribute('href') || (nameEl.querySelector('a') || {}).getAttribute && nameEl.querySelector('a') && nameEl.querySelector('a').getAttribute('href'));
                const handle = (href || '').replace(/^.*\/@/, '').replace(/[/?].*$/, '');
                const img = item && item.querySelector('img');
                const likeEl = item && item.querySelector('[data-e2e="comment-like-count"]');
                const text = (textEl.innerText || '').trim();
                if (text) out.push({ text, handle, name: (nameEl && nameEl.innerText || handle).trim(),
                                     avatar: img ? img.src : '', likes: likeEl ? likeEl.innerText : '0', idx: i });
              });
              if (out.length) post({ kind: 'domComments', items: out });
            };
            setInterval(readPanel, 1500);
            // Ask from inside the page: TikTok's own code wraps fetch/XHR and adds its signatures.
            const q = 'aweme_id=' + window.__ffAweme + '&count=20&cursor=0&aid=1988&app_name=tiktok_web&device_platform=web_pc&app_language=en&browser_language=en-US';
            const ask = () => {
              if (gotComments) return;
              try { window.fetch(location.origin + '/api/comment/list/?' + q, { credentials: 'include' }); } catch (e) {}
              try {
                const x = new XMLHttpRequest();
                x.open('GET', location.origin + '/api/comment/list/?' + q, true);
                x.withCredentials = true;
                x.send();
              } catch (e) {}
            };
            setTimeout(ask, 4000);
            setTimeout(ask, 9000);
          }
          if (\#(scroll ? "true" : "false")) {
            // Move down the feed so TikTok loads more videos.
            let n = 0;
            const tick = () => {
              if (n++ > 30) return;
              const items = document.querySelectorAll('[data-e2e="recommend-list-item-container"], [data-e2e="user-post-item"], article');
              const last = items[items.length - 1];
              if (last) last.scrollIntoView();
              window.scrollTo(0, document.documentElement.scrollHeight);
              document.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', code: 'ArrowDown', keyCode: 40, bubbles: true }));
              setTimeout(tick, 1200);
            };
            setTimeout(tick, 3000);
          }
        })();
        """#
    }
}

// MARK: - Actions (from inside a TikTok page, so TikTok's own code signs the requests)

extension PageRunner {
    /// Opens a video's page, out of sight, ready for actions.
    func prepareTikTok(_ post: Post) async {
        webView.customUserAgent = TikTok.userAgent
        webView.pageZoom = TikTok.pageZoom
        await load(TikTok.videoURL(post), settle: 3)
        _ = await run("document.querySelectorAll('video').forEach(v => { v.muted = true; v.pause(); }); return 1;")
    }

    /// Calls a TikTok web API from the page with XMLHttpRequest (which TikTok's own code signs).
    /// Returns TikTok's status_code (0 = ok), or nil if there was no usable answer.
    func tiktokAPI(_ path: String, params: [String: String]) async -> Int? {
        var all = params
        for (k, v) in ["aid": "1988", "app_name": "tiktok_web", "device_platform": "web_pc", "channel": "tiktok_web"] where all[k] == nil {
            all[k] = v
        }
        var c = URLComponents()
        c.queryItems = all.map { URLQueryItem(name: $0.key, value: $0.value) }
        let url = path + "?" + (c.percentEncodedQuery ?? "")
        let r = await run("""
            return await new Promise((resolve) => {
              const x = new XMLHttpRequest();
              x.open('POST', url, true);
              x.withCredentials = true;
              x.setRequestHeader('content-type', 'application/x-www-form-urlencoded');
              x.onload = () => resolve([x.status, x.responseText || '']);
              x.onerror = () => resolve([0, '']);
              x.send('');
              setTimeout(() => resolve([0, 'timeout']), 12000);
            });
            """, ["url": url])
        guard let arr = r as? [Any], arr.count == 2, let body = arr[1] as? String,
              let obj = JSON.parse(body) as? [String: Any] else {
            print("[FiniteFeed] tiktok api \(path): no JSON answer")
            return nil
        }
        let code = (obj["status_code"] as? NSNumber)?.intValue ?? (obj["statusCode"] as? NSNumber)?.intValue
        print("[FiniteFeed] tiktok api \(path): status_code \(code.map(String.init) ?? "?") \(obj["status_msg"] as? String ?? "")")
        return code
    }

    /// Fallback: press TikTok's own like button so the heart ends up `on`.
    func tiktokPressLike(on: Bool) async -> Bool {
        let r = await run("""
            const icon = document.querySelector('[data-e2e="browse-like-icon"], [data-e2e="like-icon"]');
            const btn = icon && (icon.closest('button') || icon);
            if (!btn) return 'no like button';
            const pressed = btn.getAttribute('aria-pressed');
            if (pressed === null) return 'unknown state';
            if ((pressed === 'true') !== on) btn.click();
            return 'ok';
            """, ["on": on])
        print("[FiniteFeed] tiktok like button: \(r ?? "nil")")
        return (r as? String) == "ok"
    }

    /// Fallback: type into TikTok's comment box and press Post.
    func tiktokTypeComment(_ text: String) async -> Bool {
        let r = await run("""
            const box = document.querySelector('[data-e2e="comment-input"] [contenteditable="true"], [data-e2e="comment-text"] [contenteditable="true"], div[contenteditable="true"]');
            if (!box) return 'no comment box';
            box.focus();
            document.execCommand('insertText', false, text);
            await new Promise(r => setTimeout(r, 600));
            const btn = document.querySelector('[data-e2e="comment-post"]');
            if (!btn) return 'no post button';
            btn.click();
            await new Promise(r => setTimeout(r, 1500));
            return 'ok';
            """, ["text": text])
        print("[FiniteFeed] tiktok comment box: \(r ?? "nil")")
        return (r as? String) == "ok"
    }
}
