import Combine
import SwiftUI

struct ComposeDraft: Identifiable {
    enum Kind: Equatable {
        case newPost   // X
        case reply     // X
        case quote     // X
        case comment   // Instagram
    }

    let id = UUID()
    let kind: Kind
    var post: Post?

    var title: String {
        switch kind {
        case .newPost: return "New post"
        case .reply: return "Reply"
        case .quote: return "Quote"
        case .comment: return "Comment"
        }
    }

    var limit: Int? { kind == .comment ? (post?.isTikTok == true ? 150 : 2200) : 280 }
}

struct ComposeView: View {
    let draft: ComposeDraft
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            // Scrolls, so the quoted post can never push the typing box up under the top bar
            // when the keyboard takes half the screen.
            ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let p = draft.post, draft.kind != .quote {
                    Text(draft.kind == .comment ? "Commenting on @\(p.author.handle)'s post" : "Replying to @\(p.author.handle)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                TextEditor(text: $text)
                    .focused($focused)
                    .frame(height: draft.kind == .quote ? 130 : 180)
                    .scrollContentBackground(.hidden)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(draft.kind == .comment ? "Add a comment…" : "What's happening?")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8).padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }

                if draft.kind == .quote, let p = draft.post {
                    PostRow(post: p, compact: true)
                        .frame(maxHeight: 160, alignment: .top)   // a preview, not the whole post
                        .clipped()
                        .padding(10)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.3)))
                        .allowsHitTesting(false)
                }

                if let error {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
                if let limit = draft.limit {
                    Text("\(limit - text.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(text.count > limit ? .red : .secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(draft.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    if sending {
                        ProgressView()
                    } else {
                        Button(draft.kind == .comment ? "Post" : (draft.kind == .reply ? "Reply" : "Post")) { send() }
                            .bold()
                            .disabled(!canSend)
                    }
                }
            }
            .onAppear { focused = true }
        }
    }

    private var canSend: Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.kind == .quote { return text.count <= (draft.limit ?? .max) }
        return !t.isEmpty && text.count <= (draft.limit ?? .max)
    }

    @State private var error: String?

    private func send() {
        sending = true
        error = nil
        Task {
            let result = await store.send(draft, text: text)
            sending = false
            switch result {
            case .done: dismiss()
            case .failed(let why): error = "Couldn't send (\(why)). Your text is still here."
            }
        }
    }
}

// MARK: - Trend: top posts (Settings: 3–25, default 10)

struct TrendPostsView: View {
    let trend: Trend
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @State private var posts: [Post]?
    @StateObject private var router = ActionRouter()

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let loaded = posts {
                        let posts = store.trendCache[FeedStore.trendKey(trend)] ?? loaded   // live like/repost state
                        if posts.isEmpty {
                            Text("Couldn't load posts for this trend.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 80)
                        } else {
                            ForEach(posts) { p in
                                PostRow(post: p)
                                Divider()
                            }
                            Text("That's the top \(posts.count).")
                                .font(.system(.callout, design: .serif)).italic()
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                    }
                }
                .padding(.horizontal, 16)
            }
            .navigationTitle(trend.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { posts = await store.topPosts(for: trend) }
        }
        .environmentObject(router)
        .profileLinks(router)
        .sheet(item: $router.replies) { p in RepliesView(post: p).environmentObject(store) }
        .sheet(item: $router.profile) { r in ProfileView(ref: r).environmentObject(store) }
        .sheet(item: $router.compose) { draft in
            ComposeView(draft: draft)
                .environmentObject(store)
                .environmentObject(router)
        }
        .fullScreenCover(item: $router.image) { ImageViewer(url: $0.url) }
    }
}

// MARK: - Shared action plumbing for rows

/// Lets rows trigger actions without each one owning sheets: ContentView presents them.
final class ActionRouter: ObservableObject {
    @Published var compose: ComposeDraft?
    @Published var trend: Trend?
    @Published var replies: Post?
    @Published var image: IdentifiableURL?
    @Published var profile: ProfileRef?
}

/// Big heart that pops when you double-tap to like.
struct HeartBurst: View {
    @Binding var show: Bool

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 90))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 10)
            .scaleEffect(show ? 1 : 0.4)
            .opacity(show ? 1 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.55), value: show)
            .allowsHitTesting(false)
    }
}
