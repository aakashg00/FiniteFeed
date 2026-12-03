import SwiftUI

struct PostRow: View {
    let post: Post
    var compact = false
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var store: FeedStore
    @EnvironmentObject private var router: ActionRouter
    @ObservedObject private var controls = ControlsWatcher.shared

    private var source: Source { post.isInstagram ? .instagram : .x }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let r = post.repostedBy {
                Label("\(r.name) reposted", systemImage: "arrow.2.squarepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 50)
                    .opensProfile(source, r.handle, router)
            }
            HStack(alignment: .top, spacing: 10) {
                if !compact {
                    Avatar(url: post.author.avatar, size: 40).opensProfile(source, post.author.handle, router)
                }
                VStack(alignment: .leading, spacing: 6) {
                    header
                    if !post.text.isEmpty {
                        Text(RichText.make(post.text, links: post.links, profileBase: post.isInstagram ? "https://www.instagram.com/" : "https://x.com/"))
                            .font(compact ? .subheadline : .body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !post.media.isEmpty {
                        MediaGrid(media: post.media) { item in
                            if let u = MediaCache.url(for: item.src) { router.image = IdentifiableURL(url: u) }
                        }
                    }
                    if let q = post.quote.first {
                        PostRow(post: q, compact: true)
                            .padding(10)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.3)))
                    }
                    if !compact { stats }
                }
            }
        }
        .padding(.vertical, compact ? 0 : 12)
    }

    /// Name and handle open the profile; the time opens the thread (both in the app).
    private var header: some View {
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                if compact { Avatar(url: post.author.avatar, size: 18) }
                Text(post.author.name).fontWeight(.semibold).lineLimit(1)
                Text("@\(post.author.handle)").foregroundStyle(.secondary).lineLimit(1)
            }
            .opensProfile(source, post.author.handle, router)
            if let d = post.createdAt {
                Text("· \(relative(d))").foregroundStyle(.secondary).fixedSize()
                    .contentShape(Rectangle())
                    .onTapGesture { openThread() }
            }
            Spacer(minLength: 0)
        }
        .font(compact ? .footnote : .subheadline)
    }

    private func openThread() {
        if Controls.viewReplies { router.replies = post }
    }

    /// Each button only shows if Settings allows it; counts can be hidden too.
    private var stats: some View {
        HStack(spacing: 0) {
            if Controls.viewReplies || Controls.canReply {
                Button {
                    if Controls.viewReplies { router.replies = post }
                    else { router.compose = ComposeDraft(kind: .reply, post: post) }
                } label: {
                    Label(count(post.stats.replies), systemImage: "bubble.left")
                }
                Spacer()
            }
            if Controls.canRepost {
                Menu {
                    Button {
                        act { await store.toggleRepost(post) }
                    } label: {
                        Label(post.reposted == true ? "Undo repost" : "Repost", systemImage: "arrow.2.squarepath")
                    }
                    Button { router.compose = ComposeDraft(kind: .quote, post: post) } label: {
                        Label("Quote", systemImage: "quote.bubble")
                    }
                } label: {
                    Label(count(post.stats.reposts), systemImage: "arrow.2.squarepath")
                        .foregroundStyle(post.reposted == true ? Color.green : Color.secondary)
                }
                Spacer()
            } else if Controls.showCounts {
                Label(count(post.stats.reposts), systemImage: "arrow.2.squarepath")
                Spacer()
            }
            if Controls.canLike {
                Button { act { await store.toggleLike(post) } } label: {
                    Label(count(post.stats.likes), systemImage: post.liked == true ? "heart.fill" : "heart")
                        .foregroundStyle(post.liked == true ? Color.pink : Color.secondary)
                }
                Spacer()
            } else if Controls.showCounts {
                Label(count(post.stats.likes), systemImage: "heart")
                Spacer()
            }
            if Controls.showCounts, let v = post.stats.views {
                Label(short(v), systemImage: "chart.bar")
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .labelStyle(CompactLabel())
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 4)
    }

    /// Runs an action (errors show as a short message; nothing opens a link).
    private func act(_ action: @escaping () async -> FeedStore.ActionResult) {
        Task { _ = await action() }
    }

    /// Empty when counts are hidden, so only the icon shows.
    private func count(_ n: Int) -> String { Controls.showCounts ? short(n) : "" }

    private func short(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M") }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000).replacingOccurrences(of: ".0K", with: "K") }
        return "\(n)"
    }

    private func relative(_ d: Date) -> String {
        let s = Date().timeIntervalSince(d)
        if s < 3600 { return "\(max(1, Int(s / 60)))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
}

private struct CompactLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

struct Avatar: View {
    let url: String?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: MediaCache.url(for: url)) { img in
            img.resizable().scaledToFill()
        } placeholder: {
            Color.secondary.opacity(0.2)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct MediaGrid: View {
    let media: [MediaItem]
    var onTap: (MediaItem) -> Void

    var body: some View {
        let items = Array(media.prefix(4))
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: items.count == 1 ? 1 : 2)
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if item.video != nil {
                    InlineVideo(item: item)
                        .frame(height: items.count == 1 ? 260 : 140)
                        .clipped()
                } else {
                    Color.secondary.opacity(0.15)
                        .frame(height: items.count == 1 ? 240 : 140)
                        .overlay {
                            AsyncImage(url: MediaCache.url(for: item.src)) { img in
                                img.resizable().scaledToFill()
                            } placeholder: {
                                EmptyView()
                            }
                        }
                        .clipped()
                        .contentShape(Rectangle())
                        .onTapGesture { onTap(item) }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

/// Post text with real links for t.co URLs and @mentions.
enum RichText {
    private static let re = try! NSRegularExpression(pattern: #"(https://t\.co/\w+)|(@[A-Za-z0-9_.]{1,30})"#)

    static func make(_ text: String, links: [LinkItem], profileBase: String = "https://x.com/") -> AttributedString {
        let map = Dictionary(links.map { ($0.short, $0) }, uniquingKeysWith: { a, _ in a })
        let ns = text as NSString
        var out = AttributedString()
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += AttributedString(decode(ns.substring(with: NSRange(location: last, length: m.range.location - last))))
            let token = ns.substring(with: m.range)
            var piece: AttributedString
            if m.range(at: 1).location != NSNotFound {
                let link = map[token]
                piece = AttributedString(link?.display ?? token)
                // Article links open in Safari; links to X/Instagram posts stay as plain text.
                if let u = URL(string: link?.expanded ?? token), let host = u.host,
                   !(host.hasSuffix("x.com") || host.hasSuffix("twitter.com") || host.hasSuffix("instagram.com") || host == "t.co") {
                    piece.link = u
                }
            } else {
                // A mention ending a sentence ("thanks @sam.") shouldn't include the period.
                var handle = String(token.dropFirst())
                var trailing = ""
                while handle.hasSuffix(".") { handle.removeLast(); trailing += "." }
                piece = AttributedString("@" + handle)
                // Opens the profile in the app (never the website), if profiles are allowed.
                if Controls.viewProfiles {
                    let source: Source = profileBase.contains("instagram") ? .instagram
                        : profileBase.contains("tiktok") ? .tiktok : .x
                    piece.link = ProfileRef(source: source, handle: handle).link
                }
                if !trailing.isEmpty { piece += AttributedString(trailing) }
            }
            out += piece
            last = m.range.location + m.range.length
        }
        out += AttributedString(decode(ns.substring(from: last)))
        return out
    }

    private static func decode(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
