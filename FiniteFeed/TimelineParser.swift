import Foundation

/// Turns X's internal timeline JSON into Post values.
/// X changes these shapes now and then; this is the file to fix when posts look wrong.
enum TimelineParser {
    typealias Obj = [String: Any]

    static func posts(_ root: Any) -> [Post] {
        var out: [Post] = []
        for ins in instructions(root) where ins["type"] as? String != "TimelineReplaceEntry" {
            for e in entries(ins) {
                if let eid = e["entryId"] as? String, eid.lowercased().hasPrefix("promoted") { continue }
                guard let c = e["content"] as? Obj else { continue }
                if let ic = c["itemContent"] as? Obj {
                    if let p = item(ic) { out.append(p) }
                } else if let items = c["items"] as? [Obj] {
                    for it in items {
                        if let ic = (it["item"] as? Obj)?["itemContent"] as? Obj, let p = item(ic) { out.append(p) }
                    }
                }
            }
        }
        return out
    }

    static func bottomCursor(_ root: Any) -> String? {
        for ins in instructions(root) {
            for e in entries(ins) {
                if let c = e["content"] as? Obj,
                   c["cursorType"] as? String == "Bottom",
                   let v = c["value"] as? String { return v }
            }
        }
        return nil
    }

    // MARK: - internals

    /// Timeline instructions, wherever they are (home timelines, search results...).
    private static func instructions(_ root: Any) -> [Obj] {
        if let d = root as? Obj {
            if let ins = d["instructions"] as? [Obj] { return ins }
            for (_, v) in d {
                let found = instructions(v)
                if !found.isEmpty { return found }
            }
        } else if let a = root as? [Any] {
            for v in a {
                let found = instructions(v)
                if !found.isEmpty { return found }
            }
        }
        return []
    }

    private static func entries(_ ins: Obj) -> [Obj] {
        switch ins["type"] as? String {
        case "TimelineAddEntries":
            return ins["entries"] as? [Obj] ?? []
        case "TimelinePinEntry", "TimelineReplaceEntry":
            if let e = ins["entry"] as? Obj { return [e] }
            return []
        default:
            return []
        }
    }

    private static func item(_ ic: Obj) -> Post? {
        guard ic["itemType"] as? String == "TimelineTweet", ic["promotedMetadata"] == nil else { return nil }
        return normalize((ic["tweet_results"] as? Obj)?["result"] as? Obj, allowRepost: true, allowQuote: true)
    }

    private static func unwrap(_ r: Obj?) -> Obj? {
        guard let r else { return nil }
        let type = r["__typename"] as? String
        if type == "TweetWithVisibilityResults" { return r["tweet"] as? Obj }
        if let type, type != "Tweet" { return nil } // tombstones etc.
        return r
    }

    private static func author(_ r: Obj) -> Author {
        guard let u = ((r["core"] as? Obj)?["user_results"] as? Obj)?["result"] as? Obj else {
            return Author(name: "Unknown", handle: "i", avatar: nil)
        }
        let core = u["core"] as? Obj
        let legacy = u["legacy"] as? Obj
        return Author(
            name: core?["name"] as? String ?? legacy?["name"] as? String ?? "",
            handle: core?["screen_name"] as? String ?? legacy?["screen_name"] as? String ?? "i",
            avatar: (u["avatar"] as? Obj)?["image_url"] as? String ?? legacy?["profile_image_url_https"] as? String,
            followers: (legacy?["followers_count"] as? NSNumber)?.intValue
        )
    }

    private static func int(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    /// An MP4 for videos and GIFs: the best quality up to ~2 Mbps, to keep streaming light.
    private static func videoURL(_ m: Obj) -> String? {
        let variants = ((m["video_info"] as? Obj)?["variants"] as? [Obj] ?? [])
            .filter { ($0["content_type"] as? String) == "video/mp4" }
        guard !variants.isEmpty else { return nil }
        let sorted = variants.sorted { int($0["bitrate"]) < int($1["bitrate"]) }
        let pick = sorted.last { int($0["bitrate"]) <= 2_200_000 } ?? sorted.first
        return pick?["url"] as? String
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        return f
    }()

    private static func normalize(_ raw: Obj?, allowRepost: Bool, allowQuote: Bool) -> Post? {
        guard let r = unwrap(raw), let L = r["legacy"] as? Obj else { return nil }

        // Reposts: show the original, note who reposted it.
        if allowRepost, let rt = (L["retweeted_status_result"] as? Obj)?["result"] as? Obj {
            guard var inner = normalize(rt, allowRepost: false, allowQuote: true) else { return nil }
            inner.repostedBy = author(r)
            return inner
        }

        let note = ((r["note_tweet"] as? Obj)?["note_tweet_results"] as? Obj)?["result"] as? Obj
        var text: String
        if let noteText = note?["text"] as? String {
            text = noteText
        } else {
            text = L["full_text"] as? String ?? ""
            if let range = L["display_text_range"] as? [Any], range.count == 2 {
                let scalars = Array(text.unicodeScalars)
                let a = max(0, min(int(range[0]), scalars.count))
                let b = max(a, min(int(range[1]), scalars.count))
                var view = String.UnicodeScalarView()
                view.append(contentsOf: scalars[a..<b])
                text = String(view)
            }
        }

        let entities = L["entities"] as? Obj
        let extended = L["extended_entities"] as? Obj
        let mediaRaw = (extended?["media"] as? [Obj]) ?? (entities?["media"] as? [Obj]) ?? []
        var media: [MediaItem] = []
        for m in mediaRaw {
            if let short = m["url"] as? String { text = text.replacingOccurrences(of: short, with: "") }
            if let src = m["media_url_https"] as? String {
                media.append(MediaItem(type: m["type"] as? String ?? "photo", src: src, video: videoURL(m)))
            }
        }

        let urlsRaw = (entities?["urls"] as? [Obj] ?? []) + ((note?["entity_set"] as? Obj)?["urls"] as? [Obj] ?? [])
        let links: [LinkItem] = urlsRaw.compactMap { u in
            guard let short = u["url"] as? String, let expanded = u["expanded_url"] as? String else { return nil }
            return LinkItem(short: short, expanded: expanded, display: u["display_url"] as? String ?? expanded)
        }

        let a = author(r)
        guard let id = (r["rest_id"] as? String) ?? (L["id_str"] as? String),
              let url = URL(string: "https://x.com/\(a.handle)/status/\(id)") else { return nil }

        var quote: [Post] = []
        if allowQuote,
           let q = normalize((r["quoted_status_result"] as? Obj)?["result"] as? Obj, allowRepost: false, allowQuote: false) {
            quote = [q]
        }

        let views = (r["views"] as? Obj)?["count"]
        return Post(
            id: id,
            url: url,
            author: a,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            links: links,
            media: media,
            createdAt: (L["created_at"] as? String).flatMap { dateFormatter.date(from: $0) },
            stats: Stats(
                replies: int(L["reply_count"]),
                reposts: int(L["retweet_count"]) + int(L["quote_count"]),
                likes: int(L["favorite_count"]),
                views: views == nil ? nil : int(views)
            ),
            repostedBy: nil,
            quote: quote,
            liked: L["favorited"] as? Bool,
            reposted: L["retweeted"] as? Bool
        )
    }
}
