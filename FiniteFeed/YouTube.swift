import SwiftUI
import WebKit

// YouTube without discovery: no feed, no recommendations. You paste a link or type a title;
// a search shows one video, only if its title and what you typed match at least 70% both ways.

struct YouTubeVideo: Identifiable, Hashable {
    let id: String          // 11-character video id
    var title: String
    var channel: String?
    var duration: String?
    var thumbnail: URL { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")! }
}

enum YouTube {
    // MARK: Links

    /// Video id from youtube.com/watch?v=, youtu.be/, /shorts/, /embed/, /live/ links.
    static func videoID(from text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.contains(" ") else { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard let c = URLComponents(string: s), let host = c.host?.lowercased() else { return nil }
        let parts = c.path.split(separator: "/").map(String.init)
        var id: String?
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            id = parts.first
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com") || host.hasSuffix("youtube-nocookie.com") {
            if let v = c.queryItems?.first(where: { $0.name == "v" })?.value {
                id = v
            } else if parts.count >= 2, ["shorts", "embed", "live", "v", "e"].contains(parts[0]) {
                id = parts[1]
            }
        }
        guard let id, id.count == 11,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return id
    }

    /// Title and channel for a linked video (YouTube's public oEmbed endpoint; no account needed).
    static func lookup(_ id: String) async -> YouTubeVideo {
        var video = YouTubeVideo(id: id, title: "YouTube video")
        var c = URLComponents(string: "https://www.youtube.com/oembed")!
        c.queryItems = [URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(id)"),
                        URLQueryItem(name: "format", value: "json")]
        if let (data, _) = try? await session.data(from: c.url!),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let t = obj["title"] as? String { video.title = t }
            video.channel = obj["author_name"] as? String
        }
        return video
    }

    // MARK: Search

    /// No cookies are stored, so searches aren't tied to any account or watch history.
    static let session = URLSession(configuration: .ephemeral)

    /// Looks through YouTube's top 10 video results (in YouTube's order) and returns the close
    /// matches, up to the number allowed in Settings (default 1). Empty if none is close enough.
    static func bestMatches(for query: String) async throws -> [YouTubeVideo] {
        let results = try await search(query)
        print("[FiniteFeed] youtube search: \(results.count) results")
        let close = results.prefix(10).filter { matches(query: query, title: $0.title, channel: $0.channel) }
        return Array(close.prefix(Controls.ytResults))
    }

    private static func search(_ query: String) async throws -> [YouTubeVideo] {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        let q = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        // sp=EgIQAQ== limits results to videos (no channels, playlists or shorts shelves).
        let url = URL(string: "https://www.youtube.com/results?search_query=\(q)&sp=EgIQAQ%253D%253D&hl=en")!
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("SOCS=CAI; CONSENT=YES+", forHTTPHeaderField: "Cookie") // skip the cookie-consent page
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw FeedError.http(http.statusCode, "YouTube search")
        }
        guard let html = String(data: data, encoding: .utf8),
              let json = initialData(html), let root = JSON.parse(json) else {
            throw FeedError.bad("couldn't read YouTube's search page")
        }
        var out: [YouTubeVideo] = []
        walk(root, &out)
        return out
    }

    /// The `ytInitialData = {...};</script>` JSON embedded in the results page.
    private static func initialData(_ html: String) -> String? {
        guard let start = html.range(of: "ytInitialData = ") ?? html.range(of: "ytInitialData\"] = "),
              let end = html.range(of: ";</script>", range: start.upperBound..<html.endIndex) else { return nil }
        return String(html[start.upperBound..<end.lowerBound])
    }

    private static func text(_ v: Any?) -> String? {
        guard let d = v as? [String: Any] else { return nil }
        if let s = d["simpleText"] as? String { return s }
        if let runs = d["runs"] as? [[String: Any]] {
            let s = runs.compactMap { $0["text"] as? String }.joined()
            return s.isEmpty ? nil : s
        }
        return nil
    }

    /// Main search results only: ads and "people also watched" style shelves are skipped.
    private static func walk(_ v: Any, _ out: inout [YouTubeVideo]) {
        if let d = v as? [String: Any] {
            if let r = d["videoRenderer"] as? [String: Any] {
                if let id = r["videoId"] as? String, let title = text(r["title"]),
                   !out.contains(where: { $0.id == id }) {
                    out.append(YouTubeVideo(id: id, title: title,
                                            channel: text(r["ownerText"]) ?? text(r["longBylineText"]),
                                            duration: text(r["lengthText"])))
                }
                return
            }
            for skip in ["adSlotRenderer", "promotedSparklesWebRenderer", "promotedVideoRenderer",
                         "shelfRenderer", "reelShelfRenderer", "horizontalCardListRenderer",
                         "secondarySearchContainerRenderer"] where d[skip] != nil { return }
            for (_, c) in d { walk(c, &out) }
        } else if let a = v as? [Any] {
            for c in a { walk(c, &out) }
        }
    }

    // MARK: Matching

    static func words(_ s: String) -> [String] {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Same word, or the same word with a small ending ("trailer"/"trailers"). Numbers must be exact.
    private static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 4, b.count >= 4, !a.allSatisfy(\.isNumber), !b.allSatisfy(\.isNumber) else { return false }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        return long.hasPrefix(short) && long.count - short.count <= 2
    }

    /// A two-way 70% match:
    /// - at least 70% of the words you typed are in the title (or channel name), and
    /// - at least 70% of the title's words are in what you typed (words from the channel name count,
    ///   and bracketed extras like "(Official Video)" or "[4K]" are ignored).
    static func matches(query: String, title: String, channel: String?) -> Bool {
        let q = words(query)
        guard !q.isEmpty else { return false }
        let ch = words(channel ?? "")
        let theirs = words(title) + ch
        let yoursInTheirs = q.filter { w in theirs.contains { same(w, $0) } }.count

        let core = title.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
        let t = words(core).isEmpty ? words(title) : words(core)
        let theirsInYours = t.filter { w in (q + ch).contains { same(w, $0) } }.count

        let need = Double(Controls.ytMatch) / 100   // Settings: 50–100%, default 70%
        return Double(yoursInTheirs) >= need * Double(q.count)
            && Double(theirsInYours) >= need * Double(max(t.count, 1))
    }
}

// MARK: - Screen

struct YouTubeView: View {
    private enum Phase: Equatable {
        case idle, searching
        case found([YouTubeVideo])
        case noMatch(String)
        case failed(String)
    }

    @State private var input = ""
    @State private var phase: Phase = .idle
    @State private var playing: YouTubeVideo?
    @FocusState private var focused: Bool
    @ObservedObject private var links = LinkRouter.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    TextField("Paste a link or type the exact title", text: $input)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($focused)
                        .onSubmit(go)
                    Button("Find", action: go)
                        .buttonStyle(.borderedProminent)
                        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || phase == .searching)
                }
                Text("Enter link or type in exact video name (must have \(Controls.ytMatch)% match to actual video title)")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.top, -8)

                if let v = playing {
                    VStack(alignment: .leading, spacing: 8) {
                        YouTubePlayerView(videoID: v.id) { id in
                            // A suggestion tapped in the player (only if allowed in Settings).
                            Task { playing = await YouTube.lookup(id) }
                        }
                        Text(v.title).font(.headline)
                        if let ch = v.channel { Text(ch).font(.subheadline).foregroundStyle(.secondary) }
                        Button("Close video") { playing = nil }
                            .font(.subheadline)
                    }
                } else {
                    switch phase {
                    case .idle:
                        EmptyView()
                    case .searching:
                        ProgressView("Looking…").frame(maxWidth: .infinity).padding(.top, 20)
                    case .found(let list):
                        ForEach(list) { resultCard($0) }
                    case .noMatch(let q):
                        Text("No close match for “\(q)”. Try the exact title, or add the channel name.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    case .failed(let msg):
                        Text("Couldn't search YouTube: \(msg)").font(.subheadline).foregroundStyle(.red)
                    }
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if playing == nil, phase == .idle {
                Text("No feed, no recommendations.")
                    .font(.system(.title2, design: .serif)).italic()
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { playPendingLink() }
        .onChange(of: links.youtubeID) { _, _ in playPendingLink() }
    }

    /// A YouTube link shared or pasted from another app.
    private func playPendingLink() {
        guard let id = links.youtubeID else { return }
        links.youtubeID = nil
        input = "https://youtu.be/\(id)"
        go()
    }

    private func resultCard(_ v: YouTubeVideo) -> some View {
        Button { playing = v } label: {
            VStack(alignment: .leading, spacing: 8) {
                AsyncImage(url: v.thumbnail) { img in
                    img.resizable().aspectRatio(16 / 9, contentMode: .fill)
                } placeholder: {
                    Color.secondary.opacity(0.15)
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    Image(systemName: "play.fill").font(.largeTitle).foregroundStyle(.white).shadow(radius: 6)
                }
                Text(v.title).font(.headline).multilineTextAlignment(.leading)
                Text([v.channel, v.duration].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func go() {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        focused = false
        playing = nil
        phase = .searching
        Task {
            if let id = YouTube.videoID(from: q) {
                let v = await YouTube.lookup(id)
                phase = .found([v])
                playing = v   // a link plays straight away
                return
            }
            do {
                let list = try await YouTube.bestMatches(for: q)
                phase = list.isEmpty ? .noMatch(q) : .found(list)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Player

/// Plays one video in-app. Nothing in it can lead anywhere else: links, the YouTube logo, the
/// title, end screens and pause-screen suggestions are hidden, and all navigation is blocked.
/// Uses the embedded player; if a video doesn't allow embedding, falls back to YouTube's mobile
/// watch page clipped to just the video.
struct YouTubePlayerView: View {
    let videoID: String
    var onOpenVideo: (String) -> Void = { _ in }
    @ObservedObject private var controls = ControlsWatcher.shared
    @State private var ended = false
    @State private var watchPage = false
    @State private var plays = 0
    @ObservedObject private var playback = Playback.shared
    @Environment(\.playbackOwner) private var owner

    var body: some View {
        ZStack {
            PlayerWebView(videoID: videoID, watchPage: watchPage,
                          suggestions: Controls.ytSuggestions,
                          covered: playback.top != owner,
                          onOpenVideo: onOpenVideo,
                          onEnded: { if !Controls.ytSuggestions { ended = true } },
                          onEmbedError: { if !watchPage { watchPage = true } })
                .id("\(videoID)-\(watchPage)-\(plays)-\(Controls.ytSuggestions)")
            if ended {
                // Covers anything YouTube might show after the video.
                Color.black.overlay {
                    VStack(spacing: 10) {
                        Text("That's the end.").foregroundStyle(.white)
                        Button("Play again") { ended = false; plays += 1 }
                            .buttonStyle(.bordered).tint(.white)
                    }
                }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PlayerWebView: UIViewRepresentable {
    let videoID: String
    let watchPage: Bool
    let suggestions: Bool
    let covered: Bool                 // something is shown on top: pause
    let onOpenVideo: (String) -> Void
    let onEnded: () -> Void
    let onEmbedError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()     // not tied to any account or history
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        let ucc = config.userContentController
        ucc.addUserScript(WKUserScript(source: Self.lockdownJS(videoID: videoID, suggestions: suggestions),
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.add(context.coordinator, name: "yt")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.isOpaque = false
        wv.backgroundColor = .black
        if watchPage {
            wv.customUserAgent = XClient.userAgent
            wv.load(URLRequest(url: URL(string: "https://m.youtube.com/watch?v=\(videoID)")!))
        } else {
            // YouTube requires embeds to identify the app; it uses the page's origin for that.
            let origin = "https://" + (Bundle.main.bundleIdentifier ?? "finitefeed.app").lowercased()
            wv.loadHTMLString(Self.embedHTML(videoID: videoID), baseURL: URL(string: origin))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if covered && !context.coordinator.paused {
            uiView.evaluateJavaScript("try { window.ytp && window.ytp.pauseVideo(); } catch (e) {} document.querySelectorAll('video').forEach(v => v.pause());")
        }
        context.coordinator.paused = covered
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "yt")
        uiView.loadHTMLString("", baseURL: nil) // stop playback
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: PlayerWebView
        var paused = false
        private var loadedMain = false
        init(_ p: PlayerWebView) { parent = p }

        func userContentController(_ u: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let m = message.body as? String else { return }
            print("[FiniteFeed] youtube player: \(m)")
            if m == "ended" { parent.onEnded() }
            // 101/150: owner disallows embedding; 152/153: embed refused (e.g. missing referrer).
            if m.hasPrefix("error:"), ["101", "150", "152", "153"].contains(String(m.dropFirst(6))) {
                parent.onEmbedError()
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let isMain = action.targetFrame?.isMainFrame ?? true
            if isMain {
                // Only the first page load, or a reload of this same video; nothing else
                // (no other videos, channels, youtube.com).
                let url = action.request.url?.absoluteString ?? ""
                let sameVideo = url.hasPrefix("https://m.youtube.com/watch?v=\(parent.videoID)")
                if !loadedMain || (parent.watchPage && sameVideo) {
                    loadedMain = true
                    decisionHandler(.allow)
                } else {
                    decisionHandler(.cancel)
                }
                return
            }
            // The player's own frame (and the sign-in/ads frames it needs) may load; clicked links may not.
            if action.navigationType == .linkActivated {
                openSuggestion(action.request.url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        /// Links that try to open a new window never open YouTube. A suggested video (if allowed
        /// in Settings) plays here instead.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            openSuggestion(navigationAction.request.url)
            return nil
        }

        private func openSuggestion(_ url: URL?) {
            guard parent.suggestions, let url, let id = YouTube.videoID(from: url.absoluteString),
                  id != parent.videoID else { return }
            parent.onOpenVideo(id)
        }
    }

    private static func embedHTML(videoID: String) -> String {
        """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}#p{position:absolute;inset:0;width:100%;height:100%}</style>
        </head><body><div id="p"></div>
        <script>
        function post(m){try{window.webkit.messageHandlers.yt.postMessage(m)}catch(e){}}
        function onYouTubeIframeAPIReady(){
          window.ytp = new YT.Player('p',{videoId:'\(videoID)',host:'https://www.youtube-nocookie.com',width:'100%',height:'100%',
            playerVars:{playsinline:1,rel:0,iv_load_policy:3,autoplay:1,fs:1,disablekb:1},
            events:{onStateChange:function(e){if(e.data===0)post('ended')},onError:function(e){post('error:'+e.data)}}});
        }
        </script>
        <script src="https://www.youtube.com/iframe_api" referrerpolicy="strict-origin-when-cross-origin"></script>
        </body></html>
        """
    }

    /// Runs in every frame: hides everything in the player that leads elsewhere, blocks link clicks,
    /// and on the mobile watch page shows only the video and keeps it on this one video.
    private static func lockdownJS(videoID: String, suggestions: Bool) -> String {
        #"""
        (() => {
          const ID = '\#(videoID)';
          const SUGGESTIONS = \#(suggestions ? "true" : "false");
          const suggestionCSS = `
            .ytp-pause-overlay, .ytp-endscreen-content, .html5-endscreen, .ytp-ce-element,
            .ytp-videowall-still, .ytp-suggestion-set, .ytp-more-videos-view,
            .ytp-autonav-endscreen, .ytp-upnext, .ytp-player-content.videowall-endscreen
            { display: none !important; }`;
          // Always hidden: things that lead to YouTube itself (logo, title, channel, share, cards).
          const css = `
            .ytp-chrome-top, .ytp-youtube-button, .ytp-watermark, .ytp-impression-link,
            .ytp-cards-teaser, .ytp-cards-button, .ytp-title, .ytp-share-button,
            .ytp-watch-later-button, .ytp-autonav-toggle-button-container, .ytm-autonav-bar
            { display: none !important; }` + (SUGGESTIONS ? '' : suggestionCSS);
          const watchCSS = `
            header, ytm-mobile-topbar-renderer, ytm-pivot-bar-renderer, .watch-below-the-player,
            ytm-single-column-watch-next-results-renderer, ytm-item-section-renderer,
            ytm-engagement-panel, ytm-companion-slot, .mobile-topbar-header, ytm-app-promo-renderer
            { display: none !important; }
            html, body { overflow: hidden !important; background: #000 !important; }
            #player-container-id, .player-container, ytm-player {
              position: fixed !important; top: 0 !important; left: 0 !important;
              width: 100vw !important; height: 56.25vw !important; z-index: 9999 !important; }`;
          const onWatch = location.hostname === 'm.youtube.com';
          const add = () => {
            if (!document.documentElement || document.getElementById('__ffyt')) return;
            const s = document.createElement('style');
            s.id = '__ffyt';
            s.textContent = css + (onWatch ? watchCSS : '');
            document.documentElement.appendChild(s);
          };
          add();
          document.addEventListener('DOMContentLoaded', add);
          // Link clicks never navigate (with suggestions on, the app catches them and plays the video itself).
          if (!SUGGESTIONS) document.addEventListener('click', (e) => {
            const a = e.target && e.target.closest && e.target.closest('a');
            if (a) { e.preventDefault(); e.stopImmediatePropagation(); }
          }, true);
          if (onWatch) {
            // Stay on this video: no autoplaying the next one, no moving to another page.
            setInterval(() => {
              add();
              if (location.href.indexOf(ID) === -1) location.replace('https://m.youtube.com/watch?v=' + ID);
              const v = document.querySelector('video');
              if (v && !v.__ff) {
                v.__ff = true;
                v.addEventListener('ended', () => {
                  v.pause();
                  try { window.webkit.messageHandlers.yt.postMessage('ended'); } catch (e) {}
                });
              }
            }, 500);
          }
        })();
        """#
    }
}
