import SwiftUI

/// An X or Instagram profile, in the app: header plus the latest few posts (Settings: 3–25).
/// Nothing here opens the website. Like everything else, the list ends.
struct ProfileView: View {
    let ref: ProfileRef
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var router = ActionRouter()
    @ObservedObject private var controls = ControlsWatcher.shared

    @State private var profile: Profile?
    @State private var loaded: [Post]?
    @State private var error: String?
    @State private var playing: Post?   // TikTok: the video opened from the grid

    /// Latest like/repost state for posts on this profile.
    private var posts: [Post] { (store.profilePosts[ref.id] ?? loaded ?? []).filter { Controls.allowed($0) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let profile {
                        header(profile)
                        Divider().padding(.vertical, 8)
                        if profile.isPrivate {
                            note("This account is private.")
                        } else if posts.isEmpty {
                            note("No posts to show.")
                        } else if ref.source == .tiktok {
                            videoGrid
                            endNote
                        } else {
                            ForEach(posts) { p in
                                if p.isInstagram {
                                    InstagramPostRow(post: p).padding(.horizontal, -16)
                                } else {
                                    PostRow(post: p)
                                    Divider()
                                }
                            }
                            endNote
                        }
                    } else if let error {
                        note(error)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                    }
                }
                .padding(.horizontal, 16)
            }
            .navigationTitle(ref.source == .instagram ? ref.handle : "@\(ref.handle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { await load() }
        }
        .environmentObject(router)
        .profileLinks(router)
        .sheet(item: $router.replies) { p in RepliesView(post: p).environmentObject(store) }
        .sheet(item: $router.compose) { d in ComposeView(draft: d).environmentObject(store).environmentObject(router) }
        .sheet(item: $router.profile) { r in ProfileView(ref: r).environmentObject(store) }
        .fullScreenCover(item: $router.image) { ImageViewer(url: $0.url) }
        .fullScreenCover(item: $playing) { start in
            ZStack(alignment: .topLeading) {
                ReelsView(reels: posts, startAt: start.id, endNote: "That's the latest \(posts.count).")
                    .ignoresSafeArea()
                Button { playing = nil } label: {
                    Image(systemName: "xmark").font(.title3.weight(.semibold)).foregroundStyle(.white)
                        .padding(12).background(.black.opacity(0.4), in: Circle())
                }
                .padding(.leading, 16).padding(.top, 8)
            }
            .environmentObject(store)
            .environmentObject(router)
            .playbackLayer()
        }
    }

    private var endNote: some View {
        Text("That's the latest \(posts.count).")
            .font(.system(.callout, design: .serif)).italic()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
    }

    /// TikTok profiles: video covers in a grid; tap one to watch them full screen.
    private var videoGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
            ForEach(posts) { p in
                Color.secondary.opacity(0.15)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay {
                        AsyncImage(url: MediaCache.url(for: p.media.first?.src)) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { EmptyView() }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if Controls.showCounts, let v = p.stats.views, v > 0 {
                            Label(v.formatted(.number.notation(.compactName)), systemImage: "play.fill")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                .shadow(radius: 2).padding(5)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture { playing = p }
            }
        }
        .padding(.horizontal, -16)
    }

    private func header(_ p: Profile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Avatar(url: p.avatar, size: 72)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(.title3.weight(.bold))
                    Text(p.source == .instagram ? p.handle : "@\(p.handle)").foregroundStyle(.secondary)
                }
            }
            if let bio = p.bio, !bio.isEmpty {
                Text(RichText.make(bio, links: [], profileBase: p.source.profileBase))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if Controls.showCounts {
                HStack(spacing: 16) {
                    if let n = p.postCount { count(n, "posts") }
                    if let n = p.followers { count(n, "followers") }
                    if let n = p.following { count(n, "following") }
                }
                .font(.subheadline)
            }
        }
        .padding(.top, 16)
    }

    private func count(_ n: Int, _ label: String) -> some View {
        Text("\(Text(n.formatted(.number.notation(.compactName))).bold()) \(label)")
    }

    private func note(_ s: String) -> some View {
        Text(s).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
    }

    private func load() async {
        guard profile == nil else { return }
        do {
            let (p, list) = try await store.profile(ref)
            profile = p
            loaded = list
        } catch FeedError.loggedOut {
            error = "Log in to \(ref.source.name) to see profiles."
        } catch {
            self.error = "Couldn't load this profile (\(error.localizedDescription))."
        }
    }
}

extension View {
    /// Tapping opens the author's profile in the app (when profiles are allowed in Settings).
    func opensProfile(_ source: Source, _ handle: String, _ router: ActionRouter) -> some View {
        contentShape(Rectangle())
            .onTapGesture {
                if Controls.viewProfiles { router.profile = ProfileRef(source: source, handle: handle) }
            }
    }
}
