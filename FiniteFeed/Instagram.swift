import CryptoKit
import Foundation
import WebKit

// MARK: - Parser

/// Finds feed posts anywhere in Instagram's JSON. Instead of depending on one exact
/// response shape (which Instagram changes often), it looks for objects that look like
/// a post: a shortcode, a user, and images or video.
enum InstagramParser {
    typealias Obj = [String: Any]

    static func posts(fromBody body: String) -> [Post] {
        var text = body
        if text.hasPrefix("for (;;);") { text.removeFirst("for (;;);".count) }
        if let obj = JSON.parse(text) { return posts(obj) }
        // Some responses are several JSON documents, one per line.
        var out: [Post] = []
        for line in text.split(separator: "\n") {
            if let obj = JSON.parse(String(line)) { out += posts(obj) }
        }
        return out
    }

    static func posts(_ root: Any) -> [Post] {
        var out: [Post] = []
        walk(root, &out)
        return out
    }

    private static func walk(_ v: Any, _ out: inout [Post]) {
        if let d = v as? Obj {
            if isAd(d) { return }
            if let p = media(d) {
                out.append(p)
                return
            }
            for (_, child) in d { walk(child, &out) }
        } else if let a = v as? [Any] {
            for child in a { walk(child, &out) }
        }
    }

    private static func isAd(_ d: Obj) -> Bool {
        d["ad_id"] != nil || d["injected"] != nil || d["ad_action"] != nil
    }

    private static func str(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func int(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return max(0, n.intValue) }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func image(_ d: Obj) -> String? {
        ((d["image_versions2"] as? Obj)?["candidates"] as? [Obj])?.first?["url"] as? String
    }

    /// Smallest video version that's still decent quality (keeps downloads small).
    private static func video(_ d: Obj) -> String? {
        guard let versions = d["video_versions"] as? [Obj], !versions.isEmpty else { return nil }
        let sorted = versions.sorted { int($0["width"]) < int($1["width"]) }
        let pick = sorted.first { int($0["width"]) >= 480 } ?? sorted.last
        return pick?["url"] as? String
    }

    private static func media(_ d: Obj) -> Post? {
        // Story items look like posts; they're handled separately.
        if d["expiring_at"] != nil || (d["product_type"] as? String) == "story" { return nil }
        guard let code = d["code"] as? String,
              let user = d["user"] as? Obj,
              let username = user["username"] as? String,
              d["image_versions2"] != nil || d["carousel_media"] != nil || d["video_versions"] != nil
        else { return nil }

        let id = str(d["pk"]) ?? str(d["id"]) ?? code
        let caption = (d["caption"] as? Obj)?["text"] as? String ?? ""
        let isVideo = int(d["media_type"]) == 2 || (d["video_versions"] as? [Any])?.isEmpty == false

        var media: [MediaItem] = []
        if let carousel = d["carousel_media"] as? [Obj], !carousel.isEmpty {
            for c in carousel.prefix(10) {
                if let u = image(c) {
                    let v = int(c["media_type"]) == 2
                    media.append(MediaItem(type: v ? "video" : "photo", src: u, video: v ? video(c) : nil))
                }
            }
        } else if let u = image(d) {
            media.append(MediaItem(type: isVideo ? "video" : "photo", src: u, video: isVideo ? video(d) : nil))
        }

        let fullName = (user["full_name"] as? String) ?? ""
        let author = Author(name: fullName.isEmpty ? username : fullName,
                            handle: username,
                            avatar: user["profile_pic_url"] as? String)
        let path = (d["product_type"] as? String) == "clips" ? "reel" : "p"
        guard let url = URL(string: "https://www.instagram.com/\(path)/\(code)/") else { return nil }
        let views = (d["play_count"] as? NSNumber)?.intValue ?? (d["view_count"] as? NSNumber)?.intValue

        return Post(
            id: id,
            url: url,
            author: author,
            text: caption,
            links: [],
            media: media,
            createdAt: (d["taken_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) },
            stats: Stats(replies: int(d["comment_count"]), reposts: 0, likes: int(d["like_count"]), views: views),
            repostedBy: nil,
            quote: [],
            liked: d["has_liked"] as? Bool
        )
    }
}

// MARK: - Stories parser

enum StoryParser {
    typealias Obj = [String: Any]

    private static func bodies(_ body: String) -> [Any] {
        var text = body
        if text.hasPrefix("for (;;);") { text.removeFirst("for (;;);".count) }
        if let obj = JSON.parse(text) { return [obj] }
        return text.split(separator: "\n").compactMap { JSON.parse(String($0)) }
    }

    /// Story reels (one account's current stories) found anywhere in the JSON.
    static func reels(fromBody body: String) -> [StoryReel] {
        var out: [StoryReel] = []
        for root in bodies(body) { walkReels(root, &out) }
        return out
    }

    /// Usernames from the stories tray, in tray order.
    static func trayUsers(fromBody body: String) -> [String] {
        var out: [String] = []
        for root in bodies(body) { walkTray(root, &out) }
        return out
    }

    private static func walkReels(_ v: Any, _ out: inout [StoryReel]) {
        if let d = v as? Obj {
            if let r = reel(d) { out.append(r); return }
            for (_, c) in d { walkReels(c, &out) }
        } else if let a = v as? [Any] {
            for c in a { walkReels(c, &out) }
        }
    }

    private static func walkTray(_ v: Any, _ out: inout [String]) {
        if let d = v as? Obj {
            if let user = d["user"] as? Obj, let name = user["username"] as? String,
               d["latest_reel_media"] != nil || d["reel_type"] != nil || d["ranked_position"] != nil {
                if !out.contains(name) { out.append(name) }
                return
            }
            for (_, c) in d { walkTray(c, &out) }
        } else if let a = v as? [Any] {
            for c in a { walkTray(c, &out) }
        }
    }

    private static func reel(_ d: Obj) -> StoryReel? {
        guard let user = d["user"] as? Obj, let username = user["username"] as? String,
              let rawItems = d["items"] as? [Obj], !rawItems.isEmpty,
              rawItems.contains(where: { $0["image_versions2"] != nil }) else { return nil }
        let items: [StoryItem] = rawItems.prefix(Controls.storyItems).compactMap { it in
            guard let img = ((it["image_versions2"] as? Obj)?["candidates"] as? [Obj])?.first?["url"] as? String else { return nil }
            let id = (it["pk"] as? String) ?? (it["pk"] as? NSNumber)?.stringValue ?? (it["id"] as? String) ?? img
            var video: String?
            if let versions = it["video_versions"] as? [Obj], !versions.isEmpty {
                let w: (Obj) -> Int = { ($0["width"] as? NSNumber)?.intValue ?? 0 }
                let sorted = versions.sorted { w($0) < w($1) }
                video = (sorted.first { w($0) >= 480 } ?? sorted.last)?["url"] as? String
            }
            let taken = (it["taken_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return StoryItem(id: id, image: img, video: video, takenAt: taken)
        }
        guard !items.isEmpty else { return nil }
        let fullName = (user["full_name"] as? String) ?? ""
        return StoryReel(
            id: username,
            user: Author(name: fullName.isEmpty ? username : fullName, handle: username,
                         avatar: user["profile_pic_url"] as? String),
            items: items
        )
    }
}

// MARK: - Capture (hidden web view; Instagram's own page makes every request)

@MainActor
final class InstagramCapture: NSObject, WKScriptMessageHandler {
    let webView: WKWebView
    private let n: Int
    private var phase = 0                       // 0 = Home, 1 = Following, 2 = Reels, 3 = Stories
    private var buckets: [[Post]] = [[], [], []]
    private var ids: [Set<String>] = [[], [], []]
    private var loggedOut = false
    private var trayUsers: [String] = []
    private var storyReels: [String: StoryReel] = [:]
    private var storyOrder: [String] = []
    private static var maxStoryAccounts: Int { Controls.storyAccounts }

    private static let pages = [
        "https://www.instagram.com/",
        "https://www.instagram.com/?variant=following",
        "https://www.instagram.com/reels/",
    ]

    struct CaptureResult {
        var posts: [Post] = []          // the requested tab's posts (raw; Following is ranked later)
        var stories: [StoryReel] = []   // for the stories job
        var trayCount = 0               // accounts found in the stories tray (diagnostics)
        var loggedOut = false
    }

    private let tab: Tab
    private let includeStories: Bool
    private var phaseIndex: Int {
        switch tab {
        case .following: return 1
        case .reels: return 2
        default: return 0   // Home (also where the stories tray is)
        }
    }

    /// Captures one tab: .forYou (Home), .following, .reels, or .stories.
    init(n: Int, tab: Tab, includeStories: Bool = false) {
        self.n = n
        self.tab = tab
        self.includeStories = tab == .stories || (includeStories && tab == .forYou)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = XClient.userAgent
        super.init()
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(NoTracking.script(for: .instagram))
        ucc.addUserScript(WKUserScript(source: Self.captureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "ig")
    }

    func run() async -> CaptureResult {
        let i = phaseIndex
        phase = i
        webView.load(URLRequest(url: URL(string: Self.pages[i])!))
        if tab == .stories {
            // Only need the stories tray from Home.
            let deadline = Date().addingTimeInterval(14)
            while Date() < deadline, trayUsers.isEmpty, !loggedOut {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        } else {
            // Following gathers more (up to 3×) so it can catch up after a gap.
            // Keeps going while posts are still arriving (not on a fixed timer): stops when there
            // are enough, when nothing new has come for 10 seconds, or after 50 seconds.
            let target = i == 1 ? n * 3 : n
            let start = Date()
            var lastCount = 0, lastGrowth = Date(), toppedUp = false
            while count(i) < target, !loggedOut {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let c = count(i)
                if c != lastCount { lastCount = c; lastGrowth = Date() }
                let elapsed = Date().timeIntervalSince(start)
                // Short after a while: also ask Instagram's web API for more, from its own page.
                if !toppedUp, elapsed > 9, c < target, i != 1 {
                    toppedUp = true
                    _ = try? await webView.evaluateJavaScript("window.__ffTopUp && window.__ffTopUp('\(i == 2 ? "reels" : "home")')")
                }
                if elapsed > 50 || (elapsed > 14 && Date().timeIntervalSince(lastGrowth) > 10) { break }
            }
            print("[FiniteFeed] instagram \(tab): \(count(i)) of \(target) wanted after \(Int(Date().timeIntervalSince(start)))s")
        }

        // Stories: open the story viewer for accounts in the tray. Instagram loads each
        // account's current stories; the injected scripts block the "seen" signals.
        if includeStories && !loggedOut {
            phase = 3
            let deadline = Date().addingTimeInterval(35)
            for user in trayUsers {
                if Date() > deadline || storyOrder.count >= Self.maxStoryAccounts { break }
                if storyReels[user] != nil { continue }
                webView.load(URLRequest(url: URL(string: "https://www.instagram.com/stories/\(user)/")!))
                let until = Date().addingTimeInterval(5)
                while Date() < until, storyReels[user] == nil, !loggedOut {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
        }

        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ig")

        var result = CaptureResult(trayCount: trayUsers.count, loggedOut: loggedOut)
        switch tab {
        case .reels:
            result.posts = Array(buckets[2].filter { $0.media.first?.video != nil }.prefix(n))
        case .following:
            result.posts = buckets[1]
        default:
            result.posts = Array(buckets[0].prefix(n))
        }
        if includeStories {
            var orderedUsers = trayUsers.filter { storyReels[$0] != nil }
            for u in storyOrder where !orderedUsers.contains(u) { orderedUsers.append(u) }
            result.stories = orderedUsers.prefix(Self.maxStoryAccounts).compactMap { storyReels[$0] }
        }
        return result
    }

    private func count(_ i: Int) -> Int {
        i == 2 ? buckets[2].filter { $0.media.first?.video != nil }.count : buckets[i].count
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "blob":
            guard let body = m["body"] as? String else { return }
            let i = phase
            if i == 0 || i == 3 {
                for u in StoryParser.trayUsers(fromBody: body) where !trayUsers.contains(u) { trayUsers.append(u) }
                for r in StoryParser.reels(fromBody: body) where storyReels[r.id] == nil {
                    storyReels[r.id] = r
                    storyOrder.append(r.id)
                }
            }
            if i < 3 {
                for p in InstagramParser.posts(fromBody: body) where !ids[i].contains(p.id) {
                    ids[i].insert(p.id)
                    buckets[i].append(p)
                }
            }
        case "tray":
            // Usernames read from the page itself (backup for when the data doesn't include the tray).
            for u in (m["users"] as? [String]) ?? [] where !trayUsers.contains(u) { trayUsers.append(u) }
        case "loggedOut":
            loggedOut = true
        default:
            break
        }
    }

    private static let captureJS = #"""
    (() => {
      if (window.__ffIG) return;
      window.__ffIG = true;
      const send = (m) => { try { window.webkit.messageHandlers.ig.postMessage(m); } catch (e) {} };
      const maybe = (t) => {
        if (typeof t !== 'string') return;
        if (t.indexOf('image_versions2') !== -1 || t.indexOf('latest_reel_media') !== -1) send({ type: 'blob', body: t });
      };

      // Don't tell Instagram we viewed anything (stories "seen" receipts etc.).
      const bodyText = (b) => {
        try {
          if (!b) return '';
          if (typeof b === 'string') return b;
          if (b instanceof URLSearchParams) return b.toString();
          if (b instanceof FormData) { let s = ''; b.forEach((v, k) => { s += k + '=' + v + '&'; }); return s; }
        } catch (e) {}
        return '';
      };
      const isSeen = (url, body) =>
        /\/seen\b|media\/seen|reel_seen|mark_seen|SeenMutation/i.test(String(url || '')) || /SeenMutation|reel_seen|media\/seen|mark_seen/i.test(bodyText(body));

      const origOpen = XMLHttpRequest.prototype.open;
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__ffUrl = String(url);
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function (body) {
        if (isSeen(this.__ffUrl, body)) return;
        this.addEventListener('load', () => {
          try {
            if (this.responseType === '' || this.responseType === 'text') maybe(this.responseText);
            else if (this.responseType === 'json') maybe(JSON.stringify(this.response));
          } catch (e) {}
        });
        return origSend.apply(this, arguments);
      };

      const origFetch = window.fetch;
      window.fetch = async function (input, init) {
        const url = typeof input === 'string' ? input : (input && input.url);
        if (isSeen(url, init && init.body)) {
          return new Response('{"status":"ok"}', { status: 200, headers: { 'content-type': 'application/json' } });
        }
        const res = await origFetch.apply(this, arguments);
        try {
          const type = res.headers.get('content-type') || '';
          if (res.ok && !/image|video|audio|font/.test(type)) res.clone().text().then(maybe).catch(() => {});
        } catch (e) {}
        return res;
      };

      // The first page of the feed is often embedded in the page itself.
      const scanScripts = () => {
        document.querySelectorAll('script[type="application/json"]').forEach((s) => {
          if (s.__ffSeen) return;
          s.__ffSeen = true;
          maybe(s.textContent);
        });
      };
      document.addEventListener('DOMContentLoaded', scanScripts);
      setInterval(scanScripts, 1500);

      setInterval(() => {
        if (/^\/(accounts\/login|challenge)/.test(location.pathname)) send({ type: 'loggedOut' });
      }, 500);

      // Backup: read story-tray usernames straight from the page (links and labels).
      const readTray = () => {
        if (location.pathname !== '/') return;
        const users = [];
        const add = (u) => { if (u && !users.includes(u) && !/^(explore|reels|direct|accounts|stories)$/.test(u)) users.push(u); };
        document.querySelectorAll('a[href*="/stories/"]').forEach((a) => {
          const m = (a.getAttribute('href') || '').match(/\/stories\/([A-Za-z0-9._]+)\//);
          if (m) add(m[1]);
        });
        document.querySelectorAll('[aria-label]').forEach((el) => {
          const l = el.getAttribute('aria-label') || '';
          const m = l.match(/story by ([A-Za-z0-9._]+)/i) || l.match(/^([A-Za-z0-9._]+)'s story/i);
          if (m) add(m[1]);
        });
        if (users.length) send({ type: 'tray', users });
      };
      setTimeout(readTray, 3500);
      setTimeout(readTray, 7000);
      setTimeout(readTray, 11000);

      // Move down the feed so Instagram loads more: scroll the page, bring the last post into view,
      // and scroll any inner scrolling box (Reels scrolls a box, not the page).
      let scrolls = 0;
      const tick = () => {
        if (scrolls++ >= 45) return;
        try {
          document.querySelectorAll('video').forEach((v) => { v.muted = true; if (!v.paused) v.pause(); });
          const posts = document.querySelectorAll('article, main [role="presentation"], main video');
          const last = posts[posts.length - 1];
          if (last) last.scrollIntoView({ block: 'end' });
          window.scrollBy(0, window.innerHeight * 2);
          document.querySelectorAll('main *, body > div *').forEach((el) => {
            if (el.clientHeight < 200 || el.scrollHeight <= el.clientHeight + 50) return;
            const oy = getComputedStyle(el).overflowY;
            if (oy === 'auto' || oy === 'scroll') el.scrollTop += el.clientHeight;
          });
        } catch (e) {}
        setTimeout(tick, 1200);
      };
      setTimeout(tick, 2500);

      // If the page is slow to load more, ask Instagram's web API from this page (same login,
      // same origin). The answers pass through the hook above like any other response.
      window.__ffTopUp = async (kind) => {
        const csrf = (document.cookie.match(/csrftoken=([^;]+)/) || [])[1] || '';
        const headers = { 'x-csrftoken': csrf, 'x-ig-app-id': '936619743392459', 'x-requested-with': 'XMLHttpRequest',
                          'content-type': 'application/x-www-form-urlencoded' };
        const path = kind === 'reels' ? '/api/v1/clips/discover/' : '/api/v1/feed/timeline/';
        let maxId = '';
        for (let page = 0; page < 4; page++) {
          let body = kind === 'reels' ? 'container_module=clips_viewer_clips_tab' : 'reason=' + (maxId ? 'pagination' : 'cold_start_fetch') + '&is_pull_to_refresh=0';
          if (maxId) body += '&max_id=' + encodeURIComponent(maxId);
          try {
            const r = await fetch(path, { method: 'POST', credentials: 'include', headers, body });
            if (!r.ok) break;
            const j = await r.json();
            maxId = j.next_max_id || (j.paging_info && j.paging_info.max_id) || '';
            if (!maxId) break;
          } catch (e) { break; }
        }
      };
    })();
    """#
}

// MARK: - Image cache (Instagram image links expire, so keep copies on the phone)

enum MediaCache {
    private static let prefix = "cache:"

    static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("media", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Turns a stored image reference (remote URL or cached file) into a loadable URL.
    static func url(for src: String?) -> URL? {
        guard let src, !src.isEmpty else { return nil }
        if src.hasPrefix(prefix) { return dir.appendingPathComponent(String(src.dropFirst(prefix.count))) }
        return URL(string: src)
    }

    private static func fileName(for remote: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(remote.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + "." + ext
    }

    /// Saves one image or video; returns its cache file name, or nil if it failed.
    /// `headers` are for sites whose media only loads with your cookies (TikTok).
    private static func download(_ remote: String, video: Bool = false, headers: [String: String] = [:]) async -> String? {
        let name = fileName(for: remote, ext: video || remote.contains(".mp4") ? "mp4" : "jpg")
        let file = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return name }
        guard let u = URL(string: remote) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 60
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code), !data.isEmpty,
              (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        return name
    }

    /// Downloads every avatar and image, and points the posts at the local copies.
    static func localize(_ posts: [Post], videos: Bool = false, headers: [String: String] = [:]) async -> [Post] {
        var remotes = Set<String>()
        var videoURLs = Set<String>()
        for p in posts {
            if let a = p.author.avatar, a.hasPrefix("http") { remotes.insert(a) }
            for m in p.media {
                if m.src.hasPrefix("http") { remotes.insert(m.src) }
                if videos, let v = m.video, v.hasPrefix("http") { remotes.insert(v); videoURLs.insert(v) }
            }
        }

        let saved: [String: String] = await withTaskGroup(of: (String, String?).self) { group in
            for remote in remotes {
                let isVideo = videoURLs.contains(remote)
                group.addTask { (remote, await download(remote, video: isVideo, headers: headers)) }
            }
            var result: [String: String] = [:]
            for await (remote, name) in group { if let name { result[remote] = name } }
            return result
        }

        return posts.map { p in
            var p = p
            if let a = p.author.avatar, let name = saved[a] { p.author.avatar = prefix + name }
            p.media = p.media.map { m in
                var m = m
                if let name = saved[m.src] { m.src = prefix + name }
                if let v = m.video, let name = saved[v] { m.video = prefix + name }
                return m
            }
            return p
        }
    }

    /// Downloads story images, videos and avatars.
    static func localizeStories(_ reels: [StoryReel]) async -> [StoryReel] {
        var remotes = Set<String>()
        for r in reels {
            if let a = r.user.avatar, a.hasPrefix("http") { remotes.insert(a) }
            for it in r.items {
                if it.image.hasPrefix("http") { remotes.insert(it.image) }
                if let v = it.video, v.hasPrefix("http") { remotes.insert(v) }
            }
        }
        let saved: [String: String] = await withTaskGroup(of: (String, String?).self) { group in
            for remote in remotes { group.addTask { (remote, await download(remote)) } }
            var result: [String: String] = [:]
            for await (remote, name) in group { if let name { result[remote] = name } }
            return result
        }
        return reels.map { r in
            var r = r
            if let a = r.user.avatar, let name = saved[a] { r.user.avatar = prefix + name }
            r.items = r.items.map { it in
                var it = it
                if let name = saved[it.image] { it.image = prefix + name }
                if let v = it.video, let name = saved[v] { it.video = prefix + name }
                return it
            }
            return r
        }
    }

    /// Deletes cached files the current snapshots no longer use.
    static func prune(keeping posts: [Post], stories: [StoryReel] = []) {
        var keep = Set<String>()
        func add(_ s: String?) {
            if let s, s.hasPrefix(prefix) { keep.insert(String(s.dropFirst(prefix.count))) }
        }
        for r in stories {
            add(r.user.avatar)
            for it in r.items { add(it.image); add(it.video) }
        }
        for p in posts {
            if let a = p.author.avatar, a.hasPrefix(prefix) { keep.insert(String(a.dropFirst(prefix.count))) }
            for m in p.media {
                if m.src.hasPrefix(prefix) { keep.insert(String(m.src.dropFirst(prefix.count))) }
                if let v = m.video, v.hasPrefix(prefix) { keep.insert(String(v.dropFirst(prefix.count))) }
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in files where !keep.contains(f) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }
}

// MARK: - Actions (like / comment) through Instagram's web API, as the website does

struct InstagramClient {
    let cookies: [HTTPCookie]

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    private var csrf: String? { cookies.first { $0.name == "csrftoken" }?.value }

    func like(mediaID: String, _ on: Bool, postURL: URL) async throws {
        try await send("https://www.instagram.com/api/v1/web/likes/\(mediaID)/\(on ? "like" : "unlike")/",
                       form: [:], referer: postURL)
    }

    func comment(mediaID: String, text: String, postURL: URL) async throws {
        try await send("https://www.instagram.com/api/v1/web/comments/\(mediaID)/add/",
                       form: ["comment_text": text], referer: postURL)
    }

    private func send(_ urlString: String, form: [String: String], referer: URL) async throws {
        guard let csrf else { throw FeedError.loggedOut }
        var req = URLRequest(url: URL(string: urlString)!)
        req.httpMethod = "POST"
        var c = URLComponents()
        c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = (c.percentEncodedQuery ?? "").data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        req.setValue(csrf, forHTTPHeaderField: "x-csrftoken")
        req.setValue("936619743392459", forHTTPHeaderField: "x-ig-app-id")   // Instagram's public web app ID
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "x-requested-with")
        req.setValue("https://www.instagram.com", forHTTPHeaderField: "origin")
        req.setValue(referer.absoluteString, forHTTPHeaderField: "referer")
        req.setValue(XClient.userAgent, forHTTPHeaderField: "user-agent")
        req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "cookie")

        let (data, resp) = try await Self.session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(decoding: data.prefix(300), as: UTF8.self)
        guard code == 200, body.contains("\"ok\"") else { throw FeedError.http(code, body) }
    }
}
