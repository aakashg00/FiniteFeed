import SwiftUI
import WebKit

/// DMs for X, Instagram and TikTok: the site's real messages page (so everything works, including
/// X's encrypted chats), locked to messages. You can't get from it to a feed, Explore or anyone's
/// posts: the site's menus that lead there are hidden, any move off the messages pages is undone,
/// and tapping a person opens their profile in the app instead.
struct MessagesView: View {
    let source: Source
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var router = ActionRouter()
    @State private var reloads = 0

    var body: some View {
        NavigationStack {
            MessagesWebView(source: source) { handle in
                if Controls.viewProfiles { router.profile = ProfileRef(source: source, handle: handle) }
            }
            .id(reloads)
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("\(source.name) messages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { reloads += 1 } label: { Image(systemName: "arrow.clockwise") }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .environmentObject(router)
        .sheet(item: $router.profile) { r in ProfileView(ref: r).environmentObject(store) }
    }
}

struct MessagesWebView: UIViewRepresentable {
    let source: Source
    let onProfile: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        let ucc = config.userContentController
        ucc.addUserScript(WKUserScript(source: Self.js(source), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(context.coordinator, name: "dm")
        let wv = WKWebView(frame: .zero, configuration: config)
        // X and Instagram have good phone versions of their messages; TikTok's phone site sends you
        // to the app, so its desktop site is used, laid out at phone width.
        wv.customUserAgent = source == .tiktok ? TikTok.userAgent : XClient.userAgent
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = .systemBackground
        wv.load(URLRequest(url: source.dmURL))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) { context.coordinator.parent = self }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "dm")
    }

    // MARK: Where you may go

    /// Pages that are part of messaging (plus logging in and security checks).
    static func allowed(_ source: Source, path p: String) -> Bool {
        switch source {
        case .x:
            return p.hasPrefix("/messages") || p.hasPrefix("/i/chat") || p.hasPrefix("/i/flow")
                || p.hasPrefix("/account/access") || p.hasPrefix("/i/verify") || p.hasPrefix("/login")
        case .instagram:
            return p.hasPrefix("/direct") || p.hasPrefix("/accounts/login") || p.hasPrefix("/challenge")
                || p.hasPrefix("/accounts/onetap") || p.hasPrefix("/auth_platform")
        case .tiktok:
            return p.hasPrefix("/messages") || p.hasPrefix("/login") || p.hasPrefix("/auth")
        }
    }

    /// A person's handle, if this address is their profile.
    static func profileHandle(_ source: Source, path p: String) -> String? {
        let parts = p.split(separator: "/").map(String.init)
        guard let first = parts.first else { return nil }
        switch source {
        case .tiktok:
            return first.hasPrefix("@") && parts.count == 1 ? String(first.dropFirst()) : nil
        case .x, .instagram:
            let reserved: Set<String> = ["home", "explore", "notifications", "messages", "i", "search", "settings",
                                         "direct", "reels", "accounts", "p", "reel", "stories", "compose", "hashtag"]
            guard parts.count == 1, !reserved.contains(first.lowercased()),
                  first.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) else { return nil }
            return first
        }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var parent: MessagesWebView
        init(_ p: MessagesWebView) { parent = p }

        /// The page moved somewhere outside messaging without loading a new page (sites do that).
        func userContentController(_ u: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let path = message.body as? String else { return }
            if let h = MessagesWebView.profileHandle(parent.source, path: path) { parent.onProfile(h) }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame ?? true, let url = action.request.url else {
                decisionHandler(.allow); return
            }
            let host = url.host?.lowercased() ?? ""
            let sameSite = host.hasSuffix(parent.source.cookieDomain) || (parent.source == .x && host.hasSuffix("twitter.com"))
            if !sameSite {
                // Login helpers (Apple/Google sign-in, Meta accounts) may load; other sites don't.
                let helpers = ["appleid.apple.com", "accounts.google.com", "facebook.com", "fbcdn.net", "accountscenter.instagram.com"]
                decisionHandler(helpers.contains { host.hasSuffix($0) } ? .allow : .cancel)
                return
            }
            if MessagesWebView.allowed(parent.source, path: url.path) { decisionHandler(.allow); return }
            if let h = MessagesWebView.profileHandle(parent.source, path: url.path) { parent.onProfile(h) }
            decisionHandler(.cancel)
        }

        /// Links that open a new window stay in this view, if they're messaging pages.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, MessagesWebView.allowed(parent.source, path: url.path) {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }

    // MARK: Page script

    private static func js(_ source: Source) -> String {
        let feeds: String
        let allowedRE: String
        switch source {
        case .x:
            feeds = #"["/home", "/explore", "/notifications", "/i/grok", "/i/bookmarks", "/i/communities", "/compose/post", "/i/premium_sign_up", "/search"]"#
            allowedRE = #"^/(messages|i/chat|i/flow|account/access|i/verify|login)"#
        case .instagram:
            feeds = #"["/", "/explore/", "/reels/", "/accounts/activity/", "/create/select/"]"#
            allowedRE = #"^/(direct|accounts/login|challenge|accounts/onetap|auth_platform)"#
        case .tiktok:
            feeds = #"["/foryou", "/explore", "/following", "/friends", "/live", "/upload"]"#
            allowedRE = #"^/(messages|login|auth)"#
        }
        return #"""
        (() => {
          if (window.__ffDM) return;
          window.__ffDM = true;
          const FEEDS = \#(feeds);
          const ALLOWED = new RegExp(\#(jsQuote(allowedRE)));
          const style = document.createElement('style');
          style.textContent = `
            [data-testid="BottomBar"], [data-testid="FloatingActionButtonBase"], [data-testid="DashButton_ProfileIcon_Link"],
            [data-ff-hide] { display: none !important; }`;
          const addStyle = () => { if (document.documentElement && !style.isConnected) document.documentElement.appendChild(style); };
          // Hide the site's menus: the smallest box that holds links to 3+ feed pages.
          const hideMenus = () => {
            addStyle();
            const links = Array.from(document.querySelectorAll('a[href]')).filter((a) => {
              const h = a.getAttribute('href') || '';
              return FEEDS.some((f) => h === f || h === f.replace(/\/$/, ''));
            });
            links.forEach((a) => {
              let box = a.parentElement;
              while (box && box !== document.body) {
                const n = FEEDS.filter((f) => box.querySelector('a[href="' + f + '"], a[href="' + f.replace(/\/$/, '') + '"]')).length;
                if (n >= 3) break;
                box = box.parentElement;
              }
              if (box && box !== document.body && !box.querySelector('[data-testid="DmActivityContainer"], [role="main"] [contenteditable]')) {
                box.setAttribute('data-ff-hide', '1');
              } else {
                a.setAttribute('data-ff-hide', '1');   // can't find its menu: hide just the link
              }
            });
          };
          // Stay in messaging: undo any move elsewhere (sites change pages without reloading).
          let last = location.pathname;
          const guard = () => {
            const p = location.pathname;
            if (p === last) return;
            if (ALLOWED.test(p)) { last = p; return; }
            try { window.webkit.messageHandlers.dm.postMessage(p); } catch (e) {}
            history.back();
            setTimeout(() => { if (!ALLOWED.test(location.pathname)) location.replace(last); }, 400);
          };
          document.addEventListener('DOMContentLoaded', hideMenus);
          setInterval(() => { hideMenus(); guard(); }, 400);
        })();
        """#
    }

    private static func jsQuote(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s]), let a = String(data: d, encoding: .utf8) else { return "''" }
        return String(a.dropFirst().dropLast())
    }
}
