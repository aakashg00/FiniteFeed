import Foundation
import WebKit

/// A hidden in-app browser for doing things "as the website": Instagram requests made from
/// Instagram's own page, and X actions done by pressing X's own buttons on a post's page.
/// Used when a direct request fails, so nothing ever opens a link.
@MainActor
final class PageRunner: NSObject {
    let webView: WKWebView

    init(source: Source) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = .all
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.customUserAgent = XClient.userAgent
        super.init()
        webView.configuration.userContentController.addUserScript(NoTracking.script(for: source))
    }

    /// Loads a page and waits until it has finished loading (plus a moment for scripts).
    func load(_ url: URL, settle: Double = 1.5, timeout: Double = 15) async {
        webView.load(URLRequest(url: url))
        try? await Task.sleep(nanoseconds: 300_000_000)
        let end = Date().addingTimeInterval(timeout)
        while webView.isLoading && Date() < end {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
    }

    /// Runs an async JavaScript function body in the page and returns its result.
    func run(_ body: String, _ args: [String: Any] = [:]) async -> Any? {
        do {
            return try await webView.callAsyncJavaScript(body, arguments: args, contentWorld: .page)
        } catch {
            print("[FiniteFeed] page script failed: \(error)")
            return nil
        }
    }

    // MARK: - Instagram: requests from Instagram's own page

    /// Opens a tiny page on instagram.com so requests come from Instagram's own origin.
    func prepareInstagram() async {
        await load(URL(string: "https://www.instagram.com/robots.txt")!, settle: 0.3)
    }

    /// Calls Instagram's web API from the page, like the website does. Returns (status, body).
    func instagramRequest(_ path: String, method: String = "GET", form: [String: String] = [:]) async -> (Int, String) {
        var c = URLComponents()
        c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = c.percentEncodedQuery ?? ""
        let result = await run("""
            const csrf = (document.cookie.match(/csrftoken=([^;]+)/) || [])[1] || '';
            const headers = {
              'x-csrftoken': csrf,
              'x-ig-app-id': '936619743392459',
              'x-requested-with': 'XMLHttpRequest',
            };
            const opts = { method, credentials: 'include', headers };
            if (method !== 'GET') {
              headers['content-type'] = 'application/x-www-form-urlencoded';
              opts.body = body;
            }
            const r = await fetch(path, opts);
            const text = await r.text();
            return [r.status, text];
            """, ["path": path, "method": method, "body": body])
        guard let arr = result as? [Any], arr.count == 2 else { return (0, "") }
        let status = (arr[0] as? NSNumber)?.intValue ?? 0
        return (status, arr[1] as? String ?? "")
    }

    // MARK: - X: press X's own buttons

    /// Does an action on a post's page: like, unlike, retweet, unretweet, reply, quote.
    /// Returns "ok" or a short reason it couldn't.
    func xPostAction(tweetID: String, action: String, text: String = "") async -> String {
        await load(URL(string: "https://x.com/i/status/\(tweetID)")!, settle: 2)
        let r = await run(Self.xHelpers + """
            const article = await waitFor(() =>
              [...document.querySelectorAll('article[data-testid="tweet"]')]
                .find(a => a.querySelector('a[href*="/status/' + id + '"]')) ||
              document.querySelector('article[data-testid="tweet"]'), 12000);
            if (!article) return 'post not found on page';
            const btn = (t) => article.querySelector('[data-testid="' + t + '"]');
            switch (action) {
              case 'like': {
                if (btn('unlike')) return 'ok';
                const b = btn('like'); if (!b) return 'no like button';
                b.click();
                return (await waitFor(() => btn('unlike'), 5000)) ? 'ok' : 'like not confirmed';
              }
              case 'unlike': {
                if (btn('like')) return 'ok';
                const b = btn('unlike'); if (!b) return 'no unlike button';
                b.click();
                return (await waitFor(() => btn('like'), 5000)) ? 'ok' : 'unlike not confirmed';
              }
              case 'retweet': {
                if (btn('unretweet')) return 'ok';
                const b = btn('retweet'); if (!b) return 'no repost button';
                b.click();
                const c = await waitFor(() => document.querySelector('[data-testid="retweetConfirm"]'));
                if (!c) return 'no repost confirm';
                c.click();
                return 'ok';
              }
              case 'unretweet': {
                if (btn('retweet')) return 'ok';
                const b = btn('unretweet'); if (!b) return 'no undo-repost button';
                b.click();
                const c = await waitFor(() => document.querySelector('[data-testid="unretweetConfirm"]'));
                if (!c) return 'no undo confirm';
                c.click();
                return 'ok';
              }
              case 'reply': {
                const b = btn('reply'); if (!b) return 'no reply button';
                b.click();
                if (!(await typeInto(text))) return 'no text box';
                return (await clickPost()) ? 'ok' : 'post button disabled';
              }
              case 'quote': {
                const b = btn('retweet') || btn('unretweet'); if (!b) return 'no repost button';
                b.click();
                const q = await waitFor(() => [...document.querySelectorAll('[role="menuitem"]')]
                  .find(m => (m.getAttribute('href') || '').includes('compose') || /quote/i.test(m.textContent)));
                if (!q) return 'no quote option';
                q.click();
                if (!(await typeInto(text))) return 'no text box';
                return (await clickPost()) ? 'ok' : 'post button disabled';
              }
            }
            return 'unknown action';
            """, ["id": tweetID, "action": action, "text": text])
        return r as? String ?? "script failed"
    }

    /// Writes and sends a new post through X's own composer.
    func xNewPost(text: String) async -> String {
        await load(URL(string: "https://x.com/compose/post")!, settle: 2)
        let r = await run(Self.xHelpers + """
            if (!(await typeInto(text))) return 'no text box';
            return (await clickPost()) ? 'ok' : 'post button disabled';
            """, ["text": text])
        return r as? String ?? "script failed"
    }

    private static let xHelpers = """
        const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
        const waitFor = async (fn, t = 10000) => {
          const end = Date.now() + t;
          while (Date.now() < end) { const v = fn(); if (v) return v; await sleep(200); }
          return null;
        };
        const typeInto = async (text) => {
          const box = await waitFor(() => document.querySelector('[data-testid="tweetTextarea_0"]'));
          if (!box) return false;
          box.focus();
          document.execCommand('insertText', false, text);
          await sleep(500);
          return true;
        };
        const clickPost = async () => {
          const b = await waitFor(() => {
            const x = document.querySelector('[data-testid="tweetButton"]') ||
                      document.querySelector('[data-testid="tweetButtonInline"]');
            return x && x.getAttribute('aria-disabled') !== 'true' ? x : null;
          }, 6000);
          if (!b) return false;
          b.click();
          await sleep(2000);
          return true;
        };

        """
}
