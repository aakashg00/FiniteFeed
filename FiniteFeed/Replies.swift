import SwiftUI

/// Top replies (X) or comments (Instagram), as many as Settings allows (default 10) for a post, with a reply box. All in the app.
struct RepliesView: View {
    let post: Post
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var router = ActionRouter()

    @State private var xReplies: [Post]?
    @State private var comments: [Comment]?
    @State private var text = ""
    @State private var sending = false
    @State private var sendError: String?
    @FocusState private var focused: Bool
    @ObservedObject private var controls = ControlsWatcher.shared

    private var live: Post {
        // Latest like/reply counts from the store, if this post is in a snapshot.
        for s in Source.allCases {
            if let snap = store.snapshots[s],
               let p = (snap.forYou + snap.following + (snap.reels ?? [])).first(where: { $0.id == post.id }) {
                return p
            }
        }
        return post
    }

    var body: some View {
        NavigationStack {
            Group {
                if post.isTikTok {
                    // TikTok only gives comments to its own page, so its comment section is shown
                    // (trimmed to just the comments, with its own comment box).
                    VStack(spacing: 0) {
                        original.padding(.horizontal, 16)
                        Divider()
                        TikTokCommentsWeb(post: post, allowPosting: Controls.canReply) { handle in
                            if Controls.viewProfiles { router.profile = ProfileRef(source: .tiktok, handle: handle) }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            original
                            Divider().padding(.vertical, 6)
                            if post.hasComments { commentList } else { replyList }
                        }
                        .padding(.horizontal, 16)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if Controls.canReply { replyBar }
                    }
                }
            }
            .navigationTitle(post.hasComments ? "Comments" : "Replies")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { await load() }
        }
        .environmentObject(router)
        .profileLinks(router)
        .sheet(item: $router.replies) { p in RepliesView(post: p).environmentObject(store) }
        .sheet(item: $router.profile) { r in ProfileView(ref: r).environmentObject(store) }
        .sheet(item: $router.compose) { d in ComposeView(draft: d).environmentObject(store).environmentObject(router) }
        .fullScreenCover(item: $router.image) { ImageViewer(url: $0.url) }
    }

    // MARK: pieces

    @ViewBuilder
    private var original: some View {
        if post.hasComments {
            HStack(alignment: .top, spacing: 10) {
                Avatar(url: post.author.avatar, size: 32)
                    .opensProfile(post.source, post.author.handle, router)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Text(post.author.handle).bold()) \(post.text)")
                        .font(.subheadline)
                    if let d = post.createdAt {
                        Text(d, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 10)
        } else {
            PostRow(post: live)
        }
    }

    @ViewBuilder
    private var replyList: some View {
        if let xReplies {
            if xReplies.isEmpty {
                empty("No replies to show.")
            } else {
                ForEach(xReplies) { r in
                    PostRow(post: r)
                    Divider()
                }
                footer("Top \(xReplies.count) replies")
            }
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    @ViewBuilder
    private var commentList: some View {
        if let comments {
            if comments.isEmpty {
                empty("No comments to show.")
                if let info = store.commentsInfo[post.id] {
                    Text(info).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 8)
                }
            } else {
                ForEach(comments) { c in
                    HStack(alignment: .top, spacing: 10) {
                        Avatar(url: c.author.avatar, size: 30)
                            .opensProfile(post.source, c.author.handle, router)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(Text(c.author.handle).bold()) \(c.text)")
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 12) {
                                if let d = c.createdAt {
                                    Text(d, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                                }
                                if c.likes > 0, Controls.showCounts { Text("\(c.likes.formatted()) likes") }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 8)
                }
                footer("Top \(comments.count) comments")
            }
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    private var replyBar: some View {
        VStack(spacing: 4) {
            if let sendError {
                Text(sendError).font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                TextField(post.hasComments ? "Add a comment…" : "Post your reply", text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                if sending {
                    ProgressView()
                } else {
                    Button(post.hasComments ? "Post" : "Reply") { send() }
                        .bold()
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func empty(_ s: String) -> some View {
        Text(s).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
    }

    private func footer(_ s: String) -> some View {
        Text(s)
            .font(.system(.footnote, design: .serif)).italic()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }

    // MARK: actions

    private func load() async {
        if post.isTikTok { return }   // TikTok's own comment section loads itself
        if post.hasComments {
            comments = post.isTikTok ? await store.ttComments(post) : await store.igComments(post)
        } else {
            xReplies = await store.xReplies(post)
        }
    }

    private func send() {
        let body = text
        sending = true
        sendError = nil
        Task {
            let draft = ComposeDraft(kind: post.hasComments ? .comment : .reply, post: post)
            let result = await store.send(draft, text: body)
            sending = false
            switch result {
            case .done:
                text = ""
                focused = false
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await load()   // show it in the list if it ranks
            case .failed(let why):
                sendError = "Couldn't send (\(why))."
            }
        }
    }
}

/// Full-screen photo. Pinch to zoom, tap to close.
struct ImageViewer: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AsyncImage(url: url) { img in
                img.resizable().scaledToFit()
            } placeholder: {
                ProgressView().tint(.white)
            }
            .scaleEffect(scale)
            .gesture(
                MagnificationGesture()
                    .onChanged { scale = max(1, $0) }
                    .onEnded { _ in withAnimation(.spring()) { scale = 1 } }
            )
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .statusBarHidden()
    }
}
