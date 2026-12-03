import SwiftUI
import WebKit

// MARK: - X fallback: let X's own page make the requests in a hidden web view

/// Captures one X timeline tab (For You or Following) by loading x.com/home invisibly.
@MainActor
final class WebCapture: NSObject, WKScriptMessageHandler {
    enum Outcome {
        case posts([Post])
        case loggedOut
        case failed(String)
    }

    let webView: WKWebView
    private let target: String
    private let want: Int
    private var posts: [Post] = []
    private var ids = Set<String>()
    private var continuation: CheckedContinuation<Outcome, Never>?

    /// target: XClient.forYouOp or XClient.followingOp. want: how many posts to collect.
    init(target: String, want: Int) {
        self.target = target
        self.want = want
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = XClient.userAgent
        super.init()
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(NoTracking.script(for: .x))
        ucc.addUserScript(WKUserScript(source: "window.__ffTarget = '\(target)';",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.captureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "ff")
    }

    func run(timeout: Double = 60) async -> Outcome {
        webView.load(URLRequest(url: URL(string: "https://x.com/home")!))
        return await withCheckedContinuation { c in
            continuation = c
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.finish("timeout")
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "timeline":
            guard let op = m["op"] as? String, let body = m["body"] as? String, let obj = JSON.parse(body) else { return }
            if let req = m["request"] as? [String: Any] { TemplateStore.learn(op: op, request: req) }
            guard op == target else { return }   // only keep the tab we were asked for
            for p in TimelineParser.posts(obj) where !ids.contains(p.id) {
                ids.insert(p.id)
                posts.append(p)
            }
            if posts.count >= want { finish("ok") }
        case "done":
            finish("done")
        case "loggedOut":
            finish("loggedOut")
        default:
            break
        }
    }

    private func finish(_ reason: String) {
        guard let c = continuation else { return }
        continuation = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ff")
        if !posts.isEmpty {
            c.resume(returning: .posts(Array(posts.prefix(want))))
        } else if reason == "loggedOut" {
            c.resume(returning: .loggedOut)
        } else {
            c.resume(returning: .failed(reason))
        }
    }

    private static let captureJS = #"""
    (() => {
      if (window.__ffHooked) return;
      window.__ffHooked = true;
      const RE = /\/graphql\/[^/]+\/(HomeTimeline|HomeLatestTimeline)\b/;
      const seen = new Set();
      const counts = { HomeTimeline: 0, HomeLatestTimeline: 0 };
      const send = (m) => { try { window.webkit.messageHandlers.ff.postMessage(m); } catch (e) {} };
      const got = (op, body, request) => { seen.add(op); counts[op]++; send({ type: 'timeline', op, body, request }); };

      const origOpen = XMLHttpRequest.prototype.open;
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__ff = { method: String(method).toUpperCase(), url: String(url) };
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function (reqBody) {
        const info = this.__ff;
        const m = info && RE.exec(info.url);
        if (m) {
          this.addEventListener('load', () => {
            if (this.status !== 200) return;
            try {
              const body = typeof this.response === 'string' ? this.response : JSON.stringify(this.response);
              got(m[1], body, { method: info.method, url: info.url, body: typeof reqBody === 'string' ? reqBody : '' });
            } catch (e) {}
          });
        }
        return origSend.apply(this, arguments);
      };

      const origFetch = window.fetch;
      window.fetch = async function (input, init) {
        const res = await origFetch.apply(this, arguments);
        try {
          const url = String(typeof input === 'string' || input instanceof URL ? input : (input && input.url));
          const m = RE.exec(url);
          if (m && res.ok) {
            const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
            const reqBody = init && typeof init.body === 'string' ? init.body : '';
            res.clone().text().then((t) => got(m[1], t, { method, url, body: reqBody }));
          }
        } catch (e) {}
        return res;
      };

      setInterval(() => {
        if (/^\/(i\/flow\/(login|signup)|login)/.test(location.pathname)) send({ type: 'loggedOut' });
      }, 500);

      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const waitFor = async (fn, t) => {
        const end = Date.now() + t;
        while (Date.now() < end) { const v = fn(); if (v) return v; await sleep(250); }
        return null;
      };
      const topUp = async (op, times) => {
        for (let i = 0; i < times; i++) {
          await sleep(800);
          const before = counts[op];
          window.scrollTo(0, document.documentElement.scrollHeight);
          await waitFor(() => counts[op] > before, 4000);
        }
      };

      (async () => {
        const target = window.__ffTarget || 'HomeTimeline';
        const first = await waitFor(() => (seen.size ? [...seen][0] : null), 30000);
        if (!first) return send({ type: 'done' });
        if (first !== target) {
          // Switch to the tab we want ("For you" is first, "Following" second).
          const tabs = await waitFor(() => {
            const t = document.querySelectorAll('[role="tablist"] [role="tab"]');
            return t.length >= 2 ? t : null;
          }, 15000);
          if (tabs) {
            window.scrollTo(0, 0);
            tabs[target === 'HomeTimeline' ? 0 : 1].click();
            await waitFor(() => seen.has(target), 15000);
          }
        }
        if (seen.has(target)) await topUp(target, target === 'HomeLatestTimeline' ? 6 : 2);
        send({ type: 'done' });
      })();
    })();
    """#
}

/// Puts the capture web view into the view hierarchy (nearly invisible) so iOS keeps it running.
/// Hosts the hidden web views (feed captures, actions, comments) in their own window behind the
/// app. They need to be on screen for the page's code to keep running; a window of their own
/// stays there even when a sheet or full-screen view covers the main screen (which could
/// otherwise take them off screen and pause them).
@MainActor
final class HiddenWebWindow {
    static let shared = HiddenWebWindow()
    private var window: UIWindow?

    func show(_ views: [WKWebView]) {
        if window == nil {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            let w = UIWindow(windowScene: scene)
            w.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            w.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)   // behind the app
            w.isUserInteractionEnabled = false
            w.rootViewController = UIViewController()
            w.isHidden = false
            window = w
        }
        guard let root = window?.rootViewController?.view else { return }
        for v in root.subviews where !views.contains(where: { $0 === v }) { v.removeFromSuperview() }
        for v in views where v.superview !== root {
            v.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            root.addSubview(v)
        }
    }
}

// MARK: - Blocking: X pages that show an endless feed

private let blockJS = #"""
(() => {
  const h = location.hostname;
  const isX = /(^|\.)x\.com$/.test(h);
  const isIG = /(^|\.)instagram\.com$/.test(h);
  const isTT = /(^|\.)tiktok\.com$/.test(h);
  if (!isX && !isIG && !isTT) return;
  setInterval(() => {
    const p = location.pathname.replace(/\/+$/, '') || '/';
    const blocked = p === '/' ||
      (isX && (p === '/home' || p === '/explore' || p.startsWith('/explore/'))) ||
      (isIG && (p === '/explore' || p.startsWith('/explore/') || p === '/reels' || p.startsWith('/reels/'))) ||
      (isTT && /^\/(foryou|following|explore|friends|live)(\/|$)/.test(p));
    if (blocked) {
      document.documentElement.style.visibility = 'hidden';
      try { window.webkit.messageHandlers.nav.postMessage('blocked'); } catch (e) {}
    }
  }, 250);
})();
"""#

/// Pages that show an endless feed: X home/explore, Instagram home/explore/reels.
func isBlockedFeed(_ url: URL?) -> Bool {
    guard let url, let host = url.host else { return false }
    let isX = host == "x.com" || host.hasSuffix(".x.com") || host.hasSuffix("twitter.com")
    let isIG = host == "instagram.com" || host.hasSuffix(".instagram.com")
    let isTT = host == "tiktok.com" || host.hasSuffix(".tiktok.com")
    guard isX || isIG || isTT else { return false }
    var path = url.path
    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
    if path.isEmpty { path = "/" }
    if path == "/" { return true }
    if isX { return path == "/home" || path == "/explore" || path.hasPrefix("/explore/") }
    if isTT { return ["/foryou", "/following", "/explore", "/friends", "/live"].contains { path == $0 || path.hasPrefix($0 + "/") } }
    return path == "/explore" || path.hasPrefix("/explore/") || path == "/reels" || path.hasPrefix("/reels/")
}

// MARK: - In-app browser for opening posts (feeds blocked)

struct PostBrowser: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            BlockingWebView(url: url, onBlocked: { dismiss() })
                .ignoresSafeArea(edges: .bottom)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) {
                        Link(destination: url) { Image(systemName: "safari") }
                    }
                }
        }
    }
}

struct BlockingWebView: UIViewRepresentable {
    let url: URL
    var onBlocked: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onBlocked: onBlocked) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.addUserScript(
            WKUserScript(source: blockJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(context.coordinator, name: "nav")
        let wv = WKWebView(frame: .zero, configuration: config)
        let isTikTok = url.host?.hasSuffix("tiktok.com") == true
        // TikTok's phone site sends you to the app for messages, so its desktop site is used, laid out
        // at phone width (not shrunk).
        wv.customUserAgent = isTikTok ? TikTok.userAgent : XClient.userAgent
        wv.navigationDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "nav")
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onBlocked: () -> Void
        private var fired = false
        init(onBlocked: @escaping () -> Void) { self.onBlocked = onBlocked }

        private func block() {
            guard !fired else { return }
            fired = true
            onBlocked()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            block()
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame?.isMainFrame != false, isBlockedFeed(navigationAction.request.url) {
                decisionHandler(.cancel)
                block()
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

// MARK: - Login

struct LoginSheet: View {
    let source: Source
    var onLoggedIn: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LoginWebView(source: source, onLoggedIn: onLoggedIn)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Log in to \(source.name)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                }
        }
    }
}

struct LoginWebView: UIViewRepresentable {
    let source: Source
    var onLoggedIn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(source: source, onLoggedIn: onLoggedIn) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: config)
        // Login uses each site's phone version (TikTok's phone login works fine), at normal size.
        wv.customUserAgent = XClient.userAgent
        wv.navigationDelegate = context.coordinator
        wv.load(URLRequest(url: source.loginURL))
        context.coordinator.startPolling()
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let source: Source
        let onLoggedIn: () -> Void
        private var timer: Timer?
        private var done = false
        init(source: Source, onLoggedIn: @escaping () -> Void) {
            self.source = source
            self.onLoggedIn = onLoggedIn
        }

        func startPolling() {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.check() }
            }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        private func check() async {
            guard !done else { return }
            if await SiteCookies.isLoggedIn(source) {
                done = true
                stop()
                onLoggedIn()
            }
        }

        // After login the site heads to its home feed; don't show it.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if isBlockedFeed(navigationAction.request.url) {
                webView.isHidden = true
                Task { @MainActor in await self.check() }
            }
            decisionHandler(.allow)
        }
    }
}
