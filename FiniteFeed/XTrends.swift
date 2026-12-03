import Foundation
import WebKit

/// Finds trends anywhere in X's JSON (items X marks as "TimelineTrend").
enum TrendParser {
    typealias Obj = [String: Any]

    static func trends(fromBody body: String) -> [Trend] {
        guard let root = JSON.parse(body) else { return [] }
        var out: [Trend] = []
        walk(root, &out)
        return out
    }

    private static func walk(_ v: Any, _ out: inout [Trend]) {
        if let d = v as? Obj {
            let type = (d["itemType"] as? String) ?? (d["__typename"] as? String)
            if type == "TimelineTrend", let name = d["name"] as? String, !name.isEmpty {
                let meta = d["trend_metadata"] as? Obj
                out.append(Trend(
                    name: name,
                    context: meta?["domain_context"] as? String,
                    meta: meta?["meta_description"] as? String
                ))
                return
            }
            if d["promoted_metadata"] != nil || d["promotedMetadata"] != nil { return } // promoted trends
            for (_, c) in d { walk(c, &out) }
        } else if let a = v as? [Any] {
            for c in a { walk(c, &out) }
        }
    }
}

/// Finds news headlines in X's Explore data. X's format isn't documented, so this accepts:
/// - trend items X marks as news/AI stories (`is_ai_trend`, "News" in their context line), or every
///   trend when `allTrendsAreNews` (the Explore "News" tab lists only stories);
/// - anything else shaped like a story: a title plus a summary/hook.
enum HeadlineParser {
    typealias Obj = [String: Any]

    static func headlines(fromBody body: String, allTrendsAreNews: Bool = false) -> [Headline] {
        guard let root = JSON.parse(body) else { return [] }
        var out: [Headline] = []
        walk(root, allTrendsAreNews, &out)
        return out
    }

    private static func text(_ v: Any?) -> String? {
        if let s = v as? String, !s.isEmpty { return s }
        if let o = v as? Obj, let s = o["text"] as? String, !s.isEmpty { return s }
        return nil
    }

    private static func firstString(_ d: Obj, _ keys: [String]) -> String? {
        for k in keys { if let s = text(d[k]) { return s } }
        return nil
    }

    private static func walk(_ v: Any, _ allNews: Bool, _ out: inout [Headline]) {
        if let d = v as? Obj {
            if d["promoted_metadata"] != nil || d["promotedMetadata"] != nil { return }
            let type = (d["itemType"] as? String) ?? (d["__typename"] as? String) ?? ""
            if type == "TimelineTrend", let name = d["name"] as? String, !name.isEmpty {
                let meta = d["trend_metadata"] as? Obj
                let context = firstString(d, ["social_context"]) ?? text(meta?["domain_context"])
                let isNews = allNews || (d["is_ai_trend"] as? Bool) == true
                    || (context?.range(of: "news", options: .caseInsensitive) != nil)
                    || name.split(separator: " ").count >= 6 // stories read like sentences; hashtags don't
                if isNews {
                    let summary = firstString(d, ["summary", "hook", "description"])
                    let parts = [context, text(meta?["meta_description"])].compactMap { $0 }
                    out.append(Headline(title: name, summary: summary,
                                        meta: parts.isEmpty ? nil : parts.joined(separator: " · ")))
                }
                return
            }
            // Skip people and posts, which also have names and descriptions.
            let isUserOrPost = d["screen_name"] != nil || d["followers_count"] != nil
                || d["full_text"] != nil || d["profile_image_url_https"] != nil
            if !isUserOrPost,
               let title = firstString(d, ["headline", "title", "name"]),
               let summary = firstString(d, ["summary", "hook"]) ?? firstString(d, ["description", "subtitle"]).flatMap({ $0.count >= 40 ? $0 : nil }),
               summary != title, title.count >= 12 {
                let meta = firstString(d, ["social_context", "meta_description", "category", "domain_context"])
                out.append(Headline(title: title, summary: summary, meta: meta))
                return
            }
            for (_, c) in d { walk(c, allNews, &out) }
        } else if let a = v as? [Any] {
            for c in a { walk(c, allNews, &out) }
        }
    }
}

/// Captures either Trending or Explore headlines in a hidden web view.
@MainActor
final class TrendsCapture: NSObject, WKScriptMessageHandler {
    let webView: WKWebView
    private let n: Int
    private let headlinesOnly: Bool
    private var trends: [Trend] = []
    private var seen = Set<String>()
    private var headlines: [Headline] = []
    private var seenHeadlines = Set<String>()
    private var onNewsTab = false
    private var responses = 0
    private var domHeadlines: [Headline] = []
    /// What was seen, for the error message when nothing is found.
    private(set) var diagnostics = ""

    init(n: Int, headlinesOnly: Bool = false) {
        self.n = n
        self.headlinesOnly = headlinesOnly
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = XClient.userAgent
        super.init()
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(NoTracking.script(for: .x))
        ucc.addUserScript(WKUserScript(source: Self.js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "trends")
        ucc.add(self, name: "domNews")
    }

    /// Each job visits only its own page and waits for its own content.
    /// Headlines: the Explore "News" tab first, then the main Explore page if that finds nothing.
    func run() async -> (trends: [Trend], headlines: [Headline]) {
        if headlinesOnly {
            onNewsTab = true
            await visit("https://x.com/explore/tabs/news", seconds: 12) { self.headlines.count >= self.n }
            let newsResponses = responses, newsTrends = trends.count
            if headlines.isEmpty {
                onNewsTab = false
                await visit("https://x.com/explore", seconds: 10) { self.headlines.count >= self.n }
            }
            if headlines.isEmpty { headlines = domHeadlines } // last resort: what the page shows
            diagnostics = "news tab: \(newsResponses) responses, \(newsTrends) trend items; "
                + "explore: \(responses - newsResponses) responses, \(trends.count - newsTrends) trend items; "
                + "page text: \(domHeadlines.count) items"
        } else {
            await visit("https://x.com/explore/tabs/trending", seconds: 15) { self.trends.count >= self.n }
        }
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "trends")
        ucc.removeScriptMessageHandler(forName: "domNews")
        print("[FiniteFeed] trends: \(trends.count), headlines: \(headlines.count) \(diagnostics)")
        return (Array(trends.prefix(n)), Array(headlines.prefix(n)))
    }

    private func visit(_ page: String, seconds: TimeInterval, done: () -> Bool) async {
        webView.load(URLRequest(url: URL(string: page)!))
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        if !done() { // ask the page for what it shows, in case the data format wasn't recognized
            _ = try? await webView.evaluateJavaScript("window.__ffReadNews && window.__ffReadNews()")
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        webView.stopLoading()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "domNews" {
            guard let items = message.body as? [[String: Any]] else { return }
            for i in items {
                guard let title = i["title"] as? String, !title.isEmpty,
                      !domHeadlines.contains(where: { $0.title == title }) else { continue }
                domHeadlines.append(Headline(title: title, summary: nil, meta: i["meta"] as? String))
            }
            return
        }
        guard let body = message.body as? String else { return }
        responses += 1
        for t in TrendParser.trends(fromBody: body) where !seen.contains(t.name.lowercased()) {
            seen.insert(t.name.lowercased())
            trends.append(t)
        }
        guard headlinesOnly else { return }
        for h in HeadlineParser.headlines(fromBody: body, allTrendsAreNews: onNewsTab)
        where !seenHeadlines.contains(h.title.lowercased()) {
            seenHeadlines.insert(h.title.lowercased())
            headlines.append(h)
        }
    }

    private static let js = #"""
    (() => {
      if (window.__ffTrends) return;
      window.__ffTrends = true;
      const maybe = (t) => {
        if (typeof t !== 'string' || t.indexOf('"data"') === -1) return;
        if (t.indexOf('TimelineTrend') !== -1 || /"(summary|hook|headline|is_ai_trend)"/.test(t)) {
          try { window.webkit.messageHandlers.trends.postMessage(t); } catch (e) {}
        }
      };
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function () {
        this.addEventListener('load', () => {
          try {
            if (this.responseType === '' || this.responseType === 'text') maybe(this.responseText);
            else if (this.responseType === 'json') maybe(JSON.stringify(this.response));
          } catch (e) {}
        });
        return origSend.apply(this, arguments);
      };
      const origFetch = window.fetch;
      window.fetch = async function () {
        const res = await origFetch.apply(this, arguments);
        try { if (res.ok) res.clone().text().then(maybe).catch(() => {}); } catch (e) {}
        return res;
      };
      // Fallback: read the trend/news cells the page shows. A cell's lines are its context
      // ("News · 3 hours ago"), its title, and a post count; the longest line is the title.
      window.__ffReadNews = () => {
        const items = [];
        document.querySelectorAll('[data-testid="trend"]').forEach((cell) => {
          const lines = (cell.innerText || '').split('\n').map((s) => s.trim())
            .filter((s) => s && s !== '·' && !/^promoted/i.test(s));
          if (!lines.length) return;
          const title = lines.reduce((a, b) => (b.length > a.length ? b : a));
          const meta = lines.filter((s) => s !== title).join(' · ');
          const newsy = /news|ago/i.test(meta) || title.split(' ').length >= 6;
          if (newsy) items.push({ title, meta });
        });
        try { window.webkit.messageHandlers.domNews.postMessage(items); } catch (e) {}
      };
      // Scroll once or twice so the full list loads.
      let n = 0;
      const tick = () => { if (n++ < 3) { window.scrollTo(0, document.documentElement.scrollHeight); setTimeout(tick, 2000); } };
      setTimeout(tick, 2500);
    })();
    """#
}

/// Loads an X page invisibly (search results, a post's replies...) and keeps the posts from
/// responses containing `marker`.
@MainActor
final class XPageCapture: NSObject, WKScriptMessageHandler {
    let webView: WKWebView
    private let n: Int
    private let url: URL
    private var posts: [Post] = []
    private var seen = Set<String>()
    /// Also sees every captured response (used to find a profile's header info).
    var onBody: ((Any) -> Void)?

    static func search(_ query: String, n: Int) -> XPageCapture {
        var c = URLComponents(string: "https://x.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: query),
                        URLQueryItem(name: "src", value: "trend_click"),
                        URLQueryItem(name: "f", value: "top")]
        return XPageCapture(url: c.url!, marker: "search_by_raw_query", n: n)
    }

    static func thread(_ id: String, n: Int) -> XPageCapture {
        XPageCapture(url: URL(string: "https://x.com/i/status/\(id)")!, marker: "threaded_conversation", n: n)
    }

    /// A profile page: its timeline, plus the response describing the account.
    static func profile(_ handle: String, n: Int) -> XPageCapture {
        let safe = handle.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "_"))) ?? handle
        return XPageCapture(url: URL(string: "https://x.com/\(safe)")!, marker: "TimelineAddEntries|followers_count", n: n)
    }

    init(url: URL, marker: String, n: Int) {
        self.url = url
        self.n = n
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = XClient.userAgent
        super.init()
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(NoTracking.script(for: .x))
        ucc.addUserScript(WKUserScript(source: "window.__ffMarker = \(Self.jsQuote(marker));",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "search")
    }

    private static func jsQuote(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s]), let a = String(data: d, encoding: .utf8) else { return "''" }
        return String(a.dropFirst().dropLast())
    }

    /// For threads: wait for more than n so the post itself and its parents can be dropped.
    func run(extra: Int = 0) async -> [Post] {
        webView.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, posts.count < n + extra {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "search")
        return posts
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, let obj = JSON.parse(body) else { return }
        onBody?(obj)
        for p in TimelineParser.posts(obj) where !seen.contains(p.id) {
            seen.insert(p.id)
            posts.append(p)
        }
    }

    private static let js = #"""
    (() => {
      if (window.__ffSearch) return;
      window.__ffSearch = true;
      const markers = (window.__ffMarker || 'search_by_raw_query').split('|');
      const maybe = (t) => {
        if (typeof t === 'string' && markers.some((m) => t.indexOf(m) !== -1)) {
          try { window.webkit.messageHandlers.search.postMessage(t); } catch (e) {}
        }
      };
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function () {
        this.addEventListener('load', () => {
          try {
            if (this.responseType === '' || this.responseType === 'text') maybe(this.responseText);
            else if (this.responseType === 'json') maybe(JSON.stringify(this.response));
          } catch (e) {}
        });
        return origSend.apply(this, arguments);
      };
      const origFetch = window.fetch;
      window.fetch = async function () {
        const res = await origFetch.apply(this, arguments);
        try { if (res.ok) res.clone().text().then(maybe).catch(() => {}); } catch (e) {}
        return res;
      };
    })();
    """#
}

/// Reads account info from X's user JSON (old "legacy" fields or the newer "core"/"avatar" ones).
enum ProfileParser {
    typealias Obj = [String: Any]

    static func xUser(in root: Any, handle: String) -> Profile? {
        var found: Profile?
        walk(root, handle.lowercased(), &found)
        return found
    }

    private static func walk(_ v: Any, _ h: String, _ found: inout Profile?) {
        guard found == nil else { return }
        if let d = v as? Obj {
            let legacy = d["legacy"] as? Obj ?? [:]
            let core = d["core"] as? Obj ?? [:]
            let screen = (core["screen_name"] as? String) ?? (legacy["screen_name"] as? String)
            if let screen, screen.lowercased() == h, let id = d["rest_id"] as? String,
               legacy["followers_count"] != nil || d["relationship_counts"] != nil || core["name"] != nil {
                let avatar = ((d["avatar"] as? Obj)?["image_url"] as? String) ?? (legacy["profile_image_url_https"] as? String)
                let isPrivate = ((d["privacy"] as? Obj)?["protected"] as? Bool) ?? (legacy["protected"] as? Bool) ?? false
                found = Profile(
                    source: .x, handle: screen,
                    name: (core["name"] as? String) ?? (legacy["name"] as? String) ?? screen,
                    avatar: avatar?.replacingOccurrences(of: "_normal.", with: "_200x200."),
                    bio: ((d["profile_bio"] as? Obj)?["description"] as? String) ?? (legacy["description"] as? String),
                    followers: (legacy["followers_count"] as? NSNumber)?.intValue,
                    following: (legacy["friends_count"] as? NSNumber)?.intValue,
                    postCount: (legacy["statuses_count"] as? NSNumber)?.intValue,
                    isPrivate: isPrivate, userID: id)
                return
            }
            for (_, c) in d { walk(c, h, &found) }
        } else if let a = v as? [Any] {
            for c in a { walk(c, h, &found) }
        }
    }

    /// The account's own posts and reposts, newest first (pinned posts don't jump the queue).
    static func ownPosts(_ posts: [Post], handle: String, n: Int) -> [Post] {
        let h = handle.lowercased()
        var seen = Set<String>()
        let mine = posts.filter { p in
            (p.author.handle.lowercased() == h || p.repostedBy?.handle.lowercased() == h) && seen.insert(p.id).inserted
        }
        let sorted = mine.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        return Array(Controls.filter(sorted).prefix(n))
    }

    /// Instagram's web_profile_info response.
    static func igUser(fromBody body: String, handle: String) -> Profile? {
        guard let obj = JSON.parse(body) as? Obj,
              let user = (obj["data"] as? Obj)?["user"] as? Obj else { return nil }
        func count(_ k: String) -> Int? { ((user[k] as? Obj)?["count"] as? NSNumber)?.intValue }
        return Profile(
            source: .instagram,
            handle: (user["username"] as? String) ?? handle,
            name: (user["full_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? handle,
            avatar: (user["profile_pic_url_hd"] as? String) ?? (user["profile_pic_url"] as? String),
            bio: user["biography"] as? String,
            followers: count("edge_followed_by"),
            following: count("edge_follow"),
            postCount: count("edge_owner_to_timeline_media"),
            isPrivate: (user["is_private"] as? Bool ?? false) && !(user["followed_by_viewer"] as? Bool ?? false),
            userID: (user["id"] as? String) ?? (user["id"] as? NSNumber)?.stringValue)
    }
}
