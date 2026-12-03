import Combine
import AVFoundation
import SwiftUI

// MARK: - Instagram-style post

struct InstagramPostRow: View {
    let post: Post
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var store: FeedStore
    @EnvironmentObject private var router: ActionRouter
    @State private var expanded = false
    @State private var burst = false
    @ObservedObject private var controls = ControlsWatcher.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header (opens the profile in the app)
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Avatar(url: post.author.avatar, size: 32)
                    Text(post.author.handle)
                        .font(.subheadline.weight(.semibold))
                }
                .opensProfile(.instagram, post.author.handle, router)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)

            // Photos / carousel (double-tap to like)
            if !post.media.isEmpty {
                InstagramMedia(media: post.media, onDoubleTap: doubleTapLike)
                    .overlay { HeartBurst(show: $burst) }
            }

            // Action row
            HStack(spacing: 16) {
                if Controls.canLike {
                    Button { like(toggle: true) } label: {
                        Image(systemName: post.liked == true ? "heart.fill" : "heart")
                            .foregroundStyle(post.liked == true ? Color.red : Color.primary)
                    }
                }
                if Controls.viewReplies || Controls.canReply {
                    Button { openComments() } label: {
                        Image(systemName: "bubble.right")
                    }
                }
                ShareLink(item: post.url) { Image(systemName: "paperplane") }
                Spacer()
            }
            .buttonStyle(.plain)
            .font(.system(size: 22))
            .padding(.horizontal, 12)
            .padding(.top, 10)

            VStack(alignment: .leading, spacing: 4) {
                if Controls.showCounts, post.stats.likes > 0 {
                    Text("\(post.stats.likes.formatted()) likes")
                        .font(.subheadline.weight(.semibold))
                }
                if !post.text.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(caption)
                            .font(.subheadline)
                            .lineLimit(expanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                        if isLong(post.text) {
                            Text(expanded ? "less" : "more")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } }
                }
                if Controls.viewReplies, post.stats.replies > 0 {
                    Text(!Controls.showCounts ? "View comments"
                         : post.stats.replies == 1 ? "View 1 comment" : "View all \(post.stats.replies.formatted()) comments")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .onTapGesture { router.replies = post }
                }
                if let d = post.createdAt {
                    Text(d, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .padding(.bottom, 18)
    }

    private func doubleTapLike() {
        guard Controls.canLike else { return }
        burst = true
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            burst = false
        }
        if post.liked != true { like(toggle: true) }   // double-tap only likes, never unlikes
    }

    private func openComments() {
        if Controls.viewReplies { router.replies = post }
        else { router.compose = ComposeDraft(kind: .comment, post: post) }
    }

    private func like(toggle: Bool) {
        Task { await store.toggleLike(post) }
    }

    private var caption: AttributedString {
        var name = AttributedString(post.author.handle + " ")
        name.inlinePresentationIntent = .stronglyEmphasized
        return name + RichText.make(post.text, links: [], profileBase: "https://www.instagram.com/")
    }
}

/// Full-width photos; swipe through carousels.
struct InstagramMedia: View {
    let media: [MediaItem]
    var onDoubleTap: () -> Void
    @State private var page = 0

    var body: some View {
        TabView(selection: $page) {
            ForEach(Array(media.enumerated()), id: \.offset) { i, item in
                if item.video != nil {
                    InlineVideo(item: item, isVisible: page == i, onDoubleTap: onDoubleTap)
                        .clipped()
                        .tag(i)
                } else {
                Color.secondary.opacity(0.12)
                    .overlay {
                        AsyncImage(url: MediaCache.url(for: item.src)) { img in
                            img.resizable().scaledToFill()
                        } placeholder: {
                            EmptyView()
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: onDoubleTap)
                    .tag(i)
                }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: media.count > 1 ? .always : .never))
        .aspectRatio(4.0 / 5.0, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            if media.count > 1 {
                Text("\(page + 1)/\(media.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(10)
            }
        }
    }
}

// MARK: - Reels

struct ReelsView: View {
    let reels: [Post]
    var startAt: String? = nil   // e.g. the video tapped on a profile
    var endNote = "See you at the next refresh."
    @State private var activeID: String?

    /// Each video once (a repeated id breaks snapping and which video counts as on screen).
    private var unique: [Post] {
        var seen = Set<String>()
        return reels.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        // Every page is exactly the size of the screen area (including under the see-through top
        // bar), and scrolling snaps to whole pages, so a video always fills the screen top to bottom.
        GeometryReader { geo in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(unique) { reel in
                        ReelView(post: reel, isActive: activeID == reel.id)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .id(reel.id)
                    }
                    VStack(spacing: 12) {
                        Text("That's all of them.")
                            .font(.system(.title3, design: .serif)).italic()
                        Text(endNote)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.white)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .id("end")
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
            .scrollPosition(id: $activeID, anchor: .center)   // the video filling the middle is the one playing
            .scrollIndicators(.hidden)
            .contentMargins(0, for: .scrollContent)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.black)
        .onAppear {
            if activeID == nil { activeID = startAt ?? unique.first?.id }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        }
    }
}

struct ReelView: View {
    let post: Post
    let isActive: Bool
    @State private var player: LoopingPlayer?
    @State private var muted = false
    @State private var expanded = false
    @State private var burst = false
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var store: FeedStore
    @EnvironmentObject private var router: ActionRouter
    @ObservedObject private var controls = ControlsWatcher.shared
    @ObservedObject private var playback = Playback.shared
    @Environment(\.playbackOwner) private var owner

    /// Current like state from the store (so taps here and in the feed stay in sync).
    private var current: Post { store.livePost(post.id) ?? post }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            // The cover always sits underneath, so a video that can't play shows its cover
            // instead of a black or frozen frame.
            // Overlay on a clear view: the filled image is cropped to the page and never changes
            // the page's size (which would push the caption and buttons off screen).
            Color.clear
                .overlay {
                    AsyncImage(url: MediaCache.url(for: post.media.first?.src)) { img in
                        img.resizable().scaledToFill()
                    } placeholder: { EmptyView() }
                }
                .overlay {
                    if let player { LoopingPlayerView(looping: player) }
                }
                .clipped()
                .allowsHitTesting(false)

            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Avatar(url: post.author.avatar, size: 30)
                        Text(post.author.handle).font(.subheadline.weight(.semibold))
                    }
                    .opensProfile(post.source, post.author.handle, router)
                    if !post.text.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(post.text)
                                .font(.subheadline)
                                .lineLimit(expanded ? 10 : 2)
                            if isLong(post.text) {
                                Text(expanded ? "less" : "more")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } }
                    }
                }
                Spacer(minLength: 24)
                VStack(spacing: 18) {
                    if Controls.canLike {
                        Button { toggleLike() } label: {
                            stat(current.liked == true ? "heart.fill" : "heart", current.stats.likes)
                                .foregroundStyle(current.liked == true ? Color.red : Color.white)
                        }
                        .buttonStyle(.plain)
                    }
                    if Controls.viewReplies || Controls.canReply {
                        Button {
                            if Controls.viewReplies { router.replies = current }
                            else { router.compose = ComposeDraft(kind: .comment, post: current) }
                        } label: {
                            stat("bubble.right", current.stats.replies)
                        }
                        .buttonStyle(.plain)
                    }
                    ShareLink(item: post.url) {
                        Image(systemName: "paperplane").font(.system(size: 24))
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.bottom, 24)

            HeartBurst(show: $burst)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if muted {
                Image(systemName: "speaker.slash.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard Controls.canLike else { return }
            burst = true
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                burst = false
            }
            if current.liked != true { toggleLike() }
        }
        .onTapGesture {
            muted.toggle()
            player?.player.isMuted = muted
        }
        .onAppear {
            if player == nil, let v = post.media.first?.video, let url = MediaCache.url(for: v) {
                player = LoopingPlayer(url: url, tiktok: post.isTikTok)
            }
            update()
        }
        .onChange(of: isActive) { _, _ in update() }
        .onChange(of: playback.top) { _, _ in update() }
        .onDisappear { player?.player.pause() }
    }

    /// Plays only while it's the video on screen and nothing (a link, a browser) covers it.
    private func update() {
        player?.player.isMuted = muted
        if isActive && playback.top == owner { player?.player.play() } else { player?.player.pause() }
    }

    private func toggleLike() {
        Task { await store.toggleLike(current) }
    }

    private func stat(_ icon: String, _ n: Int) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 26))
            if n > 0, Controls.showCounts { Text(n.formatted(.number.notation(.compactName))).font(.caption.weight(.semibold)) }
        }
    }
}

/// Plays one video on repeat.
final class LoopingPlayer: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var watch: NSKeyValueObservation?
    @Published private(set) var failed = false

    /// `tiktok`: a TikTok video that couldn't be saved is streamed with a tiktok.com referer
    /// (its cookies are in the shared cookie store), which TikTok's servers usually require.
    init(url: URL, tiktok: Bool = false) {
        var options: [String: Any] = [:]
        if tiktok, !url.isFileURL {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Referer": "https://www.tiktok.com/", "User-Agent": TikTok.userAgent]
            if let cookies = HTTPCookieStorage.shared.cookies(for: url) {
                options[AVURLAssetHTTPCookiesKey] = cookies
            }
        }
        let asset = AVURLAsset(url: url, options: options)
        if tiktok {
            Task {
                let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                if audio.isEmpty { print("[FiniteFeed] tiktok video has no sound track: \(url.lastPathComponent)") }
            }
        }
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
        self.looper = looper
        watch = looper.observe(\.status, options: [.new]) { [weak self] l, _ in
            guard l.status == .failed else { return }
            print("[FiniteFeed] video failed (\(url.isFileURL ? "saved file" : "streamed")): \(l.error?.localizedDescription ?? "unknown")")
            DispatchQueue.main.async { self?.failed = true }
        }
    }
}

/// Shows a looping player's video, or nothing (so the cover shows) if it failed.
struct LoopingPlayerView: View {
    @ObservedObject var looping: LoopingPlayer
    var body: some View {
        if !looping.failed { PlayerLayerView(player: looping.player) }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Rough check for captions that won't fit in two lines.
func isLong(_ text: String) -> Bool {
    text.count > 90 || text.filter { $0 == "\n" }.count >= 2
}

// MARK: - Inline video (feed posts, X and Instagram)

/// Plays a video in place: autoplays muted while on screen, loops, tap for sound.
struct InlineVideo: View {
    let item: MediaItem
    var isVisible: Bool = true
    var onDoubleTap: (() -> Void)? = nil
    @State private var player: LoopingPlayer?
    @State private var onScreen = false
    @State private var muted = true
    @ObservedObject private var playback = Playback.shared
    @Environment(\.playbackOwner) private var owner

    var body: some View {
        ZStack {
            Color.black
            AsyncImage(url: MediaCache.url(for: item.src)) { img in
                img.resizable().scaledToFill()
            } placeholder: { EmptyView() }
            if let player {
                PlayerLayerView(player: player.player)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if item.type != "animated_gif" {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(10)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleTap?() }
        .onTapGesture {
            guard item.type != "animated_gif" else { return }
            muted.toggle()
            if !muted { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
            player?.player.isMuted = muted
        }
        .onAppear {
            onScreen = true
            if player == nil, let url = MediaCache.url(for: item.video) { player = LoopingPlayer(url: url) }
            update()
        }
        .onDisappear {
            onScreen = false
            update()
        }
        .onChange(of: isVisible) { _, _ in update() }
        .onChange(of: playback.top) { _, _ in update() }
    }

    private func update() {
        player?.player.isMuted = muted
        if onScreen && isVisible && playback.top == owner { player?.player.play() } else { player?.player.pause() }
    }
}
