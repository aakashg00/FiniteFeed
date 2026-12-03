import SwiftUI
import WebKit

/// TikTok's own comment section for one video, shown in the comments sheet. TikTok only gives
/// comments to its real page (its requests carry signatures made by its own code), so this shows
/// that page, cut down to just the comments: everything else is hidden, the video stays paused,
/// and nothing can navigate away (tapping a username opens the in-app profile instead).
struct TikTokCommentsWeb: View {
    let post: Post
    var allowPosting: Bool
    var onProfile: (String) -> Void
    @State private var state: TikTokCommentsPage.State = .loading

    var body: some View {
        ZStack {
            TikTokCommentsPage(post: post, allowPosting: allowPosting, limit: Controls.repliesCount,
                               state: $state, onProfile: onProfile)
                .opacity(state == .loading ? 0 : 1)
            if state == .loading {
                ProgressView("Loading TikTok's comments…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .top) {
            if state == .unisolated {
                Text("Couldn't trim TikTok's page to just the comments, so here's the page as TikTok shows it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(8).frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
    }
}

struct TikTokCommentsPage: UIViewRepresentable {
    enum State: Equatable { case loading, ready, unisolated }

    let post: Post
    let allowPosting: Bool
    let limit: Int              // top comments shown (Controls: 3–25, default 10)
    @Binding var state: State
    let onProfile: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = true
        let ucc = config.userContentController
        ucc.addUserScript(NoTracking.script(for: .tiktok))
        ucc.addUserScript(WKUserScript(source: Self.js(allowPosting: allowPosting, limit: limit),
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(context.coordinator, name: "ttc")
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = TikTok.userAgent
        // Normal size: TikTok's site lays itself out at phone width (nothing shrunk).
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.load(URLRequest(url: TikTok.videoURL(post)))
        context.coordinator.startTimer()
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) { context.coordinator.parent = self }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "ttc")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var parent: TikTokCommentsPage
        private var firstLoad = true
        init(_ p: TikTokCommentsPage) { parent = p }

        /// If the panel can't be found, show the page as it is rather than spinning forever.
        func startTimer() {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 14_000_000_000)
                guard let self, self.parent.state == .loading else { return }
                self.parent.state = .unisolated
            }
        }

        func userContentController(_ u: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let m = message.body as? String else { return }
            if m == "ready" { parent.state = .ready }
            if m.hasPrefix("theme:"), let wv = message.webView {
                // Same colours as the page: the sheet's background in dark mode, white in light.
                let bg = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.11, green: 0.11, blue: 0.118, alpha: 1) : .white }
                wv.isOpaque = false
                wv.backgroundColor = bg
                wv.scrollView.backgroundColor = bg
            }
        }

        /// Only this video's page. A tapped username opens the in-app profile; nothing else navigates.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame ?? true else { decisionHandler(.allow); return }
            if firstLoad { firstLoad = false; decisionHandler(.allow); return }
            if let url = action.request.url, url.path.hasPrefix("/@"), !url.path.contains("/video/") {
                let handle = String(url.path.dropFirst(2)).split(separator: "/").first.map(String.init) ?? ""
                if !handle.isEmpty { parent.onProfile(handle) }
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    }

    private static func js(allowPosting: Bool, limit: Int) -> String {
        #"""
        (() => {
          if (window.__ffTTC) return;
          window.__ffTTC = true;
          const ALLOW_POST = \#(allowPosting ? "true" : "false");
          const LIMIT = \#(limit);
          // Finite: TikTok's "load more comments" requests (any page after the first) get an empty
          // answer, so scrolling can't pull in more.
          const isMore = (u) => /comment\/list/.test(String(u || '')) && /[?&]cursor=(?!0(&|$))\d+/.test(String(u || ''));
          const emptyPage = '{"status_code":0,"comments":[],"has_more":0,"cursor":0,"total":0}';
          const oFetch = window.fetch;
          window.fetch = function (input, init) {
            const u = typeof input === 'string' ? input : (input && input.url);
            if (isMore(u)) return Promise.resolve(new Response(emptyPage, { status: 200, headers: { 'content-type': 'application/json' } }));
            return oFetch.apply(this, arguments);
          };
          const oOpen = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (m, u) {
            if (isMore(u)) arguments[1] = 'data:application/json,' + encodeURIComponent(emptyPage);
            return oOpen.apply(this, arguments);
          };
          const say = (m) => { try { window.webkit.messageHandlers.ttc.postMessage(m); } catch (e) {} };
          let done = false, tries = 0;
          const style = document.createElement('style');
          const tick = () => {
            // Keep videos paused and muted.
            document.querySelectorAll('video').forEach((v) => { v.muted = true; if (!v.paused) v.pause(); });
            if (done || tries++ > 40) return;
            // Open the comments if TikTok hides them behind a button or tab.
            const icon = document.querySelector('[data-e2e="comment-icon"], [data-e2e="browse-comment-icon"]');
            if (icon && !document.querySelector('[data-e2e="comment-level-1"]')) (icon.closest('button') || icon).click();
            document.querySelectorAll('[role="tab"]').forEach((el) => {
              if (/^\s*comments?\b/i.test(el.textContent || '') && el.getAttribute('aria-selected') !== 'true') el.click();
            });
            // Find the comment list once TikTok has drawn a comment (or says there are none).
            const first = document.querySelector('[data-e2e="comment-level-1"]');
            const empty = Array.from(document.querySelectorAll('p, span, div')).find((el) =>
              el.children.length === 0 && /^(no comments yet|be the first to comment)/i.test((el.textContent || '').trim()));
            const anchor = first || empty;
            if (!anchor) return;
            // The scrollable box holding the comments.
            let box = anchor.parentElement;
            while (box && box !== document.body) {
              const cs = getComputedStyle(box);
              if ((cs.overflowY === 'auto' || cs.overflowY === 'scroll') && box.scrollHeight > box.clientHeight + 10) break;
              box = box.parentElement;
            }
            if (!box || box === document.body) box = (first && (first.closest('[class*="CommentListContainer"]') || first.closest('[class*="DivCommentContainer"]'))) || anchor.parentElement;
            box.setAttribute('data-ff-comments', '1');
            const input = document.querySelector('[data-e2e="comment-input"]');
            const inputBox = input && (input.closest('[class*="CommentInputContainer"], [class*="DivBottomCommentContainer"]') || input);
            if (inputBox) inputBox.setAttribute('data-ff-input', '1');
            // Follow the phone's light/dark setting. If TikTok's own text colours don't match it,
            // recolour them: main text → the normal text colour, grey details → a matching grey.
            const mq = window.matchMedia('(prefers-color-scheme: dark)');
            const lumOf = (c) => {
              const v = (c.match(/\d+(\.\d+)?/g) || ['0', '0', '0']).map(Number);
              return (0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]) / 255;
            };
            const theme = () => {
              const dark = mq.matches;
              const bg = dark ? '#1c1c1e' : '#ffffff';
              const fg = dark ? '#f2f2f7' : '#111111';
              const fg2 = dark ? '#98989f' : '#6c6c70';
              const line = dark ? '#38383a' : '#e5e5ea';
              style.textContent = `
                html, body { background: ${bg} !important; color-scheme: ${dark ? 'dark' : 'light'} !important; }
                body > * { visibility: hidden !important; }
                [data-ff-comments], [data-ff-comments] *, [data-ff-input], [data-ff-input] * { visibility: visible !important; }
                [data-ff-comments] {
                  position: fixed !important; top: 0 !important; left: 0 !important; right: 0 !important;
                  bottom: ${ALLOW_POST && inputBox ? '70px' : '0'} !important;
                  width: auto !important; max-height: none !important; height: auto !important;
                  overflow-y: auto !important; z-index: 2147483646 !important;
                  background: ${bg} !important; color: ${fg} !important; padding: 8px 12px !important;
                }
                [data-ff-comments] [data-ff-c="1"] { color: ${fg} !important; }
                [data-ff-comments] [data-ff-c="2"] { color: ${fg2} !important; }
                [data-ff-comments] svg { color: ${fg2} !important; }
                [data-ff-input] {
                  position: fixed !important; left: 0 !important; right: 0 !important; bottom: 0 !important;
                  z-index: 2147483647 !important; background: ${bg} !important; color: ${fg} !important;
                  border-top: 1px solid ${line} !important;
                  ${ALLOW_POST ? '' : 'display: none !important;'}
                }
                [data-ff-input] [contenteditable], [data-ff-input] [data-ff-c] { color: ${fg} !important; }
                html, body { overflow: hidden !important; }`;
              say(dark ? 'theme:dark' : 'theme:light');
            };
            // Tag each piece of text once by how TikTok coloured it: strong (near black/white) or
            // grey (in between). New comments load as you scroll, so this keeps running.
            const tag = () => {
              document.querySelectorAll('[data-ff-comments] *:not([data-ff-c]), [data-ff-input] *:not([data-ff-c])').forEach((el) => {
                const l = lumOf(getComputedStyle(el).color);
                el.setAttribute('data-ff-c', l > 0.25 && l < 0.75 ? '2' : '1');
              });
            };
            tag();
            setInterval(tag, 800);
            // Show only the top LIMIT comments, then an end note.
            const trim = () => {
              const all = Array.from(box.querySelectorAll('[data-e2e="comment-level-1"]'));
              const items = [];
              all.forEach((t) => {
                // Grow from the comment text to the biggest box that holds only this one comment.
                let item = t;
                while (item.parentElement && item.parentElement !== box &&
                       item.parentElement.querySelectorAll('[data-e2e="comment-level-1"]').length === 1) {
                  item = item.parentElement;
                }
                if (!items.includes(item)) items.push(item);
              });
              items.forEach((it, i) => { it.style.display = i < LIMIT ? '' : 'none'; });
              let note = box.querySelector('[data-ff-end]');
              if (items.length && !note) {
                note = document.createElement('div');
                note.setAttribute('data-ff-end', '1');
                note.setAttribute('data-ff-c', '2');
                note.style.cssText = 'text-align:center;font-style:italic;padding:24px 0 32px;font-family:Georgia,serif;font-size:15px;';
                box.appendChild(note);
              }
              if (note) {
                note.textContent = "That's the top " + Math.min(items.length, LIMIT) + " comments.";
                box.appendChild(note);   // keep it last
              }
            };
            trim();
            setInterval(trim, 600);
            theme();
            mq.addEventListener('change', theme);
            document.documentElement.appendChild(style);
            done = true;
            say('ready');
          };
          setInterval(tick, 500);
        })();
        """#
    }
}
