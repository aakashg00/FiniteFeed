import Combine
import SwiftUI
import UIKit

/// Links from outside the app: the share-sheet Shortcut opens finitefeed://open?url=<link>, and a
/// copied link can be pasted. YouTube links play in the locked-down player, a TikTok link opens
/// just that one video, and X/Instagram links open in the feed-blocking in-app browser.
@MainActor
final class LinkRouter: ObservableObject {
    static let shared = LinkRouter()

    @Published var youtubeID: String?           // YouTubeView plays it
    @Published var tiktok: IdentifiableURL?     // ContentView shows TikTokLinkView
    @Published var browser: IdentifiableURL?    // ContentView shows the in-app browser
    @Published var message: String?             // ContentView shows it as a toast

    /// The web link inside a finitefeed:// link (or the link itself).
    static func target(of url: URL) -> URL? {
        if url.scheme == "finitefeed" {
            if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "url" || $0.name == "u" })?.value {
                return firstLink(in: q)
            }
            // finitefeed://https://... or finitefeed://open/https://...
            var rest = url.absoluteString.replacingOccurrences(of: "finitefeed://", with: "")
            if rest.hasPrefix("open/") { rest.removeFirst(5) }
            return firstLink(in: rest.removingPercentEncoding ?? rest)
        }
        return url.scheme?.hasPrefix("http") == true ? url : nil
    }

    /// The first web link in some text (a shared caption often has words around the link).
    static func firstLink(in text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: t), u.scheme?.hasPrefix("http") == true, u.host != nil { return u }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(t.startIndex..., in: t)
        return detector?.firstMatch(in: t, range: range)?.url
    }

    /// Returns false if the link isn't one the app can open.
    @discardableResult
    func open(_ link: URL) -> Bool {
        guard let host = link.host?.lowercased() else { return false }
        if let id = YouTube.videoID(from: link.absoluteString) {
            guard Controls.youtubeOn else { message = "YouTube is switched off in Controls."; return true }
            UserDefaults.standard.set(true, forKey: "youtubeMode")
            youtubeID = id
            return true
        }
        if host.hasSuffix("youtube.com") || host == "youtu.be" {
            message = "That YouTube link isn't a video. Only single videos open here."
            return true
        }
        if host.hasSuffix("tiktok.com") {
            tiktok = IdentifiableURL(url: link)
            return true
        }
        if host == "x.com" || host.hasSuffix(".x.com") || host.hasSuffix("twitter.com") || host.hasSuffix("instagram.com") {
            browser = IdentifiableURL(url: link)
            return true
        }
        message = "FiniteFeed opens YouTube, TikTok, X and Instagram links."
        return false
    }

    func handle(_ url: URL) {
        guard let link = Self.target(of: url) else {
            message = "Couldn't find a link in that."
            return
        }
        open(link)
    }
}

// MARK: - One TikTok video from a link

struct TikTokLinkView: View {
    let url: URL
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var router = ActionRouter()
    @State private var post: Post?
    @State private var error: String?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let post {
                ReelsView(reels: [store.livePost(post.id) ?? post], endNote: "That was the one video from your link.")
                    .ignoresSafeArea()
            } else if let error {
                VStack(spacing: 14) {
                    Text(error).foregroundStyle(.white).multilineTextAlignment(.center)
                    Button("Close") { dismiss() }.buttonStyle(.bordered).tint(.white)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Getting the video…").tint(.white).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.title3.weight(.semibold)).foregroundStyle(.white)
                    .padding(12).background(.black.opacity(0.4), in: Circle())
            }
            .padding(.leading, 16).padding(.top, 8)
        }
        .environmentObject(router)
        .profileLinks(router)
        .sheet(item: $router.replies) { p in RepliesView(post: p).environmentObject(store) }
        .sheet(item: $router.compose) { d in ComposeView(draft: d).environmentObject(store).environmentObject(router) }
        .sheet(item: $router.profile) { r in ProfileView(ref: r).environmentObject(store) }
        .task { await load() }
    }

    private func load() async {
        guard post == nil else { return }
        do { post = try await store.ttSingle(url) } catch FeedError.loggedOut {
            error = "Log in to TikTok (Accounts → TikTok) to open TikTok links."
        } catch {
            self.error = "Couldn't open that TikTok (\(error.localizedDescription))."
        }
    }
}

// MARK: - "Open copied link" banner

/// Shown when the clipboard looks like it holds a web link. Uses the system Paste button, so iOS
/// doesn't ask for permission and nothing is read until you tap it.
struct PasteLinkBanner: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasLink = false
    @State private var dismissedCount = -1

    var body: some View {
        Group {
            if hasLink && UIPasteboard.general.changeCount != dismissedCount {
                HStack(spacing: 10) {
                    Image(systemName: "link")
                    Text("Copied a link?").font(.footnote.weight(.medium))
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            dismissedCount = UIPasteboard.general.changeCount
                            if let link = strings.lazy.compactMap(LinkRouter.firstLink(in:)).first {
                                LinkRouter.shared.open(link)
                            } else {
                                LinkRouter.shared.message = "Couldn't find a link in what you copied."
                            }
                        }
                    }
                    .labelStyle(.titleOnly)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    Button { dismissedCount = UIPasteboard.general.changeCount } label: {
                        Image(systemName: "xmark").font(.caption.weight(.bold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 50)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: hasLink)
        .task { await check() }
        .onChange(of: scenePhase) { _, p in if p == .active { Task { await check() } } }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
            Task { await check() }
        }
    }

    /// Asks iOS only whether the clipboard probably holds a link (this doesn't read it or prompt).
    private func check() async {
        let found = (try? await UIPasteboard.general.detectedPatterns(for: [\.probableWebURL])) ?? []
        hasLink = !found.isEmpty
    }
}
