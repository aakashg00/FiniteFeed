import WebKit

/// Injected first into every hidden web view: drops the impression / analytics / "seen" logging
/// that X's, Instagram's and TikTok's pages send, so posts the hidden view loads aren't counted as viewed.
/// Best effort: it matches the logging endpoints by name, and the sites can change those.
enum NoTracking {
    static func script(for source: Source) -> WKUserScript {
        let urlPattern: String
        let bodyPattern: String
        switch source {
        case .x:
            // jot/client_event = X's event + impression logging; scribe = older logging.
            urlPattern = #"/jot/|client_event|scribe|promoted_content/log|/1\.1/live_pipeline|ImpressionTracking|AdImpression"#
            bodyPattern = #"(?!)"#   // never matches: X feed requests themselves are fine
        case .instagram:
            urlPattern = #"logging_client_events|/ajax/bz|/logging/|falco|/api/v1/feed/viewed|/media/seen|/seen\b|mark_seen|reel_seen|SeenMutation|impression"#
            bodyPattern = #"SeenMutation|reel_seen|media/seen|mark_seen|ImpressionMutation"#
        case .tiktok:
            // mon/mcs/log hosts = TikTok's monitoring + analytics ("tea") collectors; the rest are
            // view, play and impression reports. Feed (item_list) and comment requests aren't matched.
            // Not blocked on purpose: mssdk's /web/report (TikTok's anti-bot check). Without it TikTok
            // treats the session as a bot and returns empty answers (comments first).
            urlPattern = #"//mon[0-9a-z-]*\.|//mcs[0-9a-z-]*\.|//log[0-9a-z-]*\.|slardar|/service/2/app_log|/api/report|/monitor_browser|/webcast/.*report|/api/item/view|/aweme/v1/aweme/stats|/api/v1/item/play|/tea/|/v1/list\b|/collect/|impression"#
            bodyPattern = #"(?!)"#
        }

        let js = """
        (() => {
          if (window.__ffNoTrack) return;
          window.__ffNoTrack = true;
          const URL_RE = new RegExp(\(jsString(urlPattern)), 'i');
          const BODY_RE = new RegExp(\(jsString(bodyPattern)), 'i');
          const bodyText = (b) => {
            try {
              if (!b) return '';
              if (typeof b === 'string') return b;
              if (b instanceof URLSearchParams) return b.toString();
              if (b instanceof FormData) { let s = ''; b.forEach((v, k) => { s += k + '=' + v + '&'; }); return s; }
            } catch (e) {}
            return '';
          };
          const blocked = (url, body) => URL_RE.test(String(url || '')) || BODY_RE.test(bodyText(body));

          const oOpen = XMLHttpRequest.prototype.open;
          const oSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function (m, u) { this.__ntUrl = String(u); return oOpen.apply(this, arguments); };
          XMLHttpRequest.prototype.send = function (b) { if (blocked(this.__ntUrl, b)) return; return oSend.apply(this, arguments); };

          const oFetch = window.fetch;
          window.fetch = function (input, init) {
            const url = typeof input === 'string' ? input : (input && input.url);
            if (blocked(url, init && init.body)) {
              return Promise.resolve(new Response('{}', { status: 200, headers: { 'content-type': 'application/json' } }));
            }
            return oFetch.apply(this, arguments);
          };

          if (navigator.sendBeacon) {
            const oBeacon = navigator.sendBeacon.bind(navigator);
            navigator.sendBeacon = (u, d) => (blocked(u, d) ? true : oBeacon(u, d));
          }
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    /// A JavaScript string literal for the given text.
    private static func jsString(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s]),
              let arr = String(data: d, encoding: .utf8) else { return "''" }
        return String(arr.dropFirst().dropLast())   // strip the [ ]
    }
}
