import SwiftUI

struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct ContentView: View {
    @EnvironmentObject private var store: FeedStore
    @StateObject private var router = ActionRouter()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("selectedSource") private var sourceRaw = Source.x.rawValue
    @AppStorage("selectedFeed") private var feed = "forYou"
    /// YouTube mode: just a search box and one video. No feed, so nothing refreshes.
    @AppStorage("youtubeMode") private var youtubeModeRaw = false
    @ObservedObject private var controls = ControlsWatcher.shared
    @ObservedObject private var links = LinkRouter.shared
    /// YouTube can be switched off entirely in Settings.
    private var youtubeMode: Bool {
        get { youtubeModeRaw && Controls.youtubeOn }
        nonmutating set { youtubeModeRaw = newValue }
    }
    @State private var browserURL: IdentifiableURL?
    @State private var messagesSource: Source?
    @State private var loginSource: Source?
    @State private var showSettings = false
    @State private var storyStart: StoryStart?

    private var source: Source { Source(rawValue: sourceRaw) ?? .x }
    private var tab: Tab {
        let t = Tab(rawValue: feed) ?? .forYou
        let on = Controls.tabs(source)
        return on.contains(t) ? t : on[0]
    }
    private var showingReels: Bool { source.isPager(tab) }
    /// Feed posts after filters, trimmed to the current feed size (both can change in Settings).
    private func visible(_ posts: [Post]) -> [Post] { Array(Controls.filter(posts).prefix(Controls.postsPerFeed)) }

    var body: some View {
        NavigationStack {
            Group {
                if youtubeMode {
                    YouTubeView()
                } else if showingReels {
                    reelsContent
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            statusLine
                            feedContent
                        }
                        .padding(.horizontal, 16)
                    }
                    .overlay(alignment: .topTrailing) { tempRefreshButton(topPadding: 6) }
                    .overlay(alignment: .bottomTrailing) {
                        if source == .x, Controls.canPost {
                            Button { router.compose = ComposeDraft(kind: .newPost) } label: {
                                Image(systemName: "plus")
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 54, height: 54)
                                    .background(Circle().fill(Color.accentColor))
                                    .shadow(radius: 4, y: 2)
                            }
                            .padding(18)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)   // only the tab pill shows; no bar behind it
            .modifier(HideTopEdgeEffect())
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if youtubeMode {
                        Text("YouTube").font(.headline)
                    } else {
                        let tabs = Controls.tabs(source)
                        if tabs.count > 1 {
                            Picker("Feed", selection: $feed) {
                                ForEach(tabs, id: \.self) { t in
                                    Text(source.label(t)).tag(t.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: CGFloat(tabs.count) * 92)
                        } else {
                            Text(source.label(tab)).font(.headline)
                        }
                    }
                }
            }
        }
        // X and Instagram links open in the in-app browser (feeds blocked); others go to Safari.
        .environment(\.openURL, OpenURLAction { url in
            if let ref = ProfileRef(url: url) {   // @mentions: the profile, in the app
                if Controls.viewProfiles { router.profile = ref }
                return .handled
            }
            if let host = url.host,
               host == "x.com" || host.hasSuffix(".x.com") || host.hasSuffix("instagram.com") || host.hasSuffix("tiktok.com") {
                browserURL = IdentifiableURL(url: url)
                return .handled
            }
            return .systemAction
        })
        .environmentObject(router)
        .sheet(item: $browserURL) { PostBrowser(url: $0.url).playbackLayer() }
        .sheet(item: $messagesSource) { s in
            MessagesView(source: s).environmentObject(store).playbackLayer()
        }
        .sheet(item: $router.compose) { draft in
            ComposeView(draft: draft)
                .environmentObject(store)
                .environmentObject(router)
        }
        .sheet(item: $router.replies) { p in
            RepliesView(post: p).environmentObject(store)
        }
        .sheet(item: $router.profile) { r in
            ProfileView(ref: r).environmentObject(store)
        }
        // Links shared or pasted from other apps.
        .onOpenURL { LinkRouter.shared.handle($0) }
        .fullScreenCover(item: $links.tiktok) { link in
            TikTokLinkView(url: link.url).environmentObject(store).playbackLayer()
        }
        .onChange(of: links.browser?.id) { _, _ in
            if let b = links.browser { browserURL = b; links.browser = nil }
        }
        .onChange(of: links.message) { _, m in
            if let m { store.showToast(m); links.message = nil }
        }
        .onChange(of: links.youtubeID) { _, id in
            if id != nil { youtubeMode = true }
        }
        .overlay(alignment: .top) { PasteLinkBanner() }
        .fullScreenCover(item: $router.image) { ImageViewer(url: $0.url) }
        .sheet(item: $router.trend) { trend in
            TrendPostsView(trend: trend)
                .environmentObject(store)
        }
        .fullScreenCover(item: $storyStart) { start in
            StoryViewer(reels: visibleStories, reelIndex: start.index)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(onLogIn: { s in
                showSettings = false
                // Let the settings sheet finish closing before opening the login sheet.
                Task {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    loginSource = s
                }
            })
            .environmentObject(store)
        }
        .sheet(item: $loginSource) { s in
            LoginSheet(source: s) {
                loginSource = nil
                Task { await store.refreshDue(s, first: tab) }
            }
        }
        .overlay(alignment: .top) {
            if let toast = store.toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(.top, 54)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.toast)
        .task(id: "\(sourceRaw).\(feed).\(youtubeMode)") {
            if feed != tab.rawValue { feed = tab.rawValue }   // e.g. Reels selected, then switched to X
            guard !youtubeMode else { return }
            await store.refreshDue(source, first: tab)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !youtubeMode { Task { await store.refreshDue(source, first: tab) } }
        }
    }

    // MARK: - pieces

    private var bottomBar: some View {
        HStack(spacing: 0) {
            // Accounts: switch between X and Instagram; log out at the bottom.
            Menu {
                ForEach(Source.allCases) { s in
                    Button {
                        sourceRaw = s.rawValue
                        youtubeMode = false
                    } label: {
                        if s == source && !youtubeMode {
                            Label(s.name, systemImage: "checkmark")
                        } else {
                            Text(s.name)
                        }
                    }
                }
                if Controls.youtubeOn {
                    Button {
                        youtubeMode = true
                    } label: {
                        if youtubeMode { Label("YouTube", systemImage: "checkmark") } else { Text("YouTube") }
                    }
                }
            } label: {
                if youtubeMode {
                    barItem(title: "YouTube") { withCaret(YouTubeBadge(size: 24)) }
                } else {
                    barItem(title: source.name) { withCaret(SourceBadge(source: source, size: 24)) }
                }
            }

            if !youtubeMode, Controls.showMessages {
                Button {
                    messagesSource = source
                } label: {
                    barItem(title: "Messages") { Image(systemName: "paperplane").font(.system(size: 20)) }
                }
            }

            Button {
                showSettings = true
            } label: {
                barItem(title: "Controls") { Image(systemName: "slider.horizontal.3").font(.system(size: 20)) }
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    /// The app badge with a small down caret, so it reads as a menu.
    private func withCaret<V: View>(_ badge: V) -> some View {
        HStack(spacing: 3) {
            badge
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.primary)   // white in dark mode, black in light mode
        }
    }

    private func barItem<Icon: View>(title: String, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 3) {
            icon().frame(height: 26)
            Text(title).font(.caption2)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusLine: some View {
        let snap = store.snapshots[source]
        let hasContent = !store.isEmpty(source, tab)
        VStack(alignment: .leading, spacing: 8) {
            if let snap, hasContent, let at = snap.fetchedAt(tab) {
                Text(statusText(at: at, method: snap.method(tab)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            switch store.status(source, tab) {
            case .refreshing where hasContent:
                Label("Refreshing…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
            case .needsLogin where hasContent:
                Button("You're logged out. Log in to \(source.name)") { loginSource = source }
                    .font(.footnote)
            case .error(let msg) where hasContent:
                Text(msg).font(.footnote).foregroundStyle(.orange)
            default:
                EmptyView()
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var feedContent: some View {
        if tab == .trending {
            if Controls.showHeadlines { headlinesSection }
            trendingSection
        } else if store.isEmpty(source, tab) {
            tabEmptyState
                .frame(maxWidth: .infinity)
                .padding(.top, 100)
        } else if let s = store.snapshots[source] {
            let posts = visible(tab == .following ? s.following : s.forYou)
            if tab == .following, let note = s.followingNote {
                Label(note, systemImage: "clock.arrow.circlepath")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
            if source == .instagram, tab == .forYou, Controls.fetchStories, !visibleStories.isEmpty {
                StoryTray(reels: visibleStories) { i in storyStart = StoryStart(index: i) }
                    .padding(.horizontal, -16)
                Divider().padding(.horizontal, -16)
            }
            ForEach(posts) { post in
                if post.isInstagram {
                    InstagramPostRow(post: post)
                        .padding(.horizontal, -16)   // edge-to-edge photos
                } else {
                    PostRow(post: post)
                    Divider()
                }
            }
            Text("That's all of them. See you at the next refresh.")
                .font(.system(.callout, design: .serif))
                .italic()
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 56)
        }
    }

    /// Stories from accounts you haven't muted, up to the number allowed in Settings.
    private var visibleStories: [StoryReel] {
        let muted = Controls.mutedAccounts
        return Array((store.snapshots[.instagram]?.stories ?? [])
            .filter { !muted.contains($0.user.handle.lowercased()) }
            .prefix(Controls.storyAccounts))
    }

    @ViewBuilder
    private var headlinesSection: some View {
            Text("Headlines").font(.headline).padding(.top, 4)
            if let at = store.fetchedAt(.x, .headlines) {
                Text("Fetched \(at.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            switch store.status(.x, .headlines) {
            case .refreshing:
                ProgressView("Getting headlines…")
            case .error(let message):
                Text(message).font(.footnote).foregroundStyle(.orange)
            case .needsLogin:
                Button("Log in to X for headlines") { loginSource = .x }
            case .idle:
                if store.isEmpty(.x, .headlines) {
                    Text("Headlines haven't been fetched yet.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            let words = Controls.mutedWords
            let headlines = (store.snapshots[.x]?.headlines ?? [])
                .filter { !Controls.mentionsMuted($0.title + " " + ($0.summary ?? ""), words) }
                .prefix(Controls.headlinesCount)
            if !headlines.isEmpty {
                HeadlinesList(headlines: Array(headlines))
            }
    }

    @ViewBuilder
    private var trendingSection: some View {
            Text("Trending").font(.headline).padding(.top, 20)
            if store.isEmpty(.x, .trending) {
                tabEmptyState.frame(maxWidth: .infinity).padding(.vertical, 40)
            } else {
                let words = Controls.mutedWords
                let trends = Array((store.snapshots[.x]?.trends ?? [])
                    .filter { !Controls.mentionsMuted($0.name, words) }
                    .prefix(Controls.trendsCount))
                TrendsList(trends: trends)
                Text("That's the top \(trends.count). Tap a trend for its top \(Controls.trendPostsCount) posts.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 40)
            }
    }

    @ViewBuilder
    private var reelsContent: some View {
        let snap = store.snapshots[source]
        let all = source == .tiktok ? (tab == .following ? snap?.following : snap?.forYou) : snap?.reels
        if let all, case let reels = visible(all), !reels.isEmpty {
            ReelsView(reels: reels)
                .id("\(source.rawValue).\(tab.rawValue).\(store.fetchedAt(source, tab)?.timeIntervalSince1970 ?? 0)")
                .overlay(alignment: .topTrailing) { tempRefreshButton(topPadding: 52) }
        } else {
            tabEmptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// TEMPORARY (for testing): refresh every tab of this app now, as one batch, ignoring the schedule.
    private func tempRefreshButton(topPadding: CGFloat) -> some View {
        let busy = store.isRefreshingAny(source)
        let s = source, current = tab
        return Button {
            Task { await store.refreshAll(s, first: current) }
        } label: {
            Group {
                if busy {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "arrow.clockwise").font(.body.weight(.semibold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(.black.opacity(0.45), in: Circle())
        }
        .disabled(busy)
        .padding(.trailing, 14)
        .padding(.top, topPadding)
        .overlay(alignment: .topTrailing) {
            if case .error(let msg) = store.status(source, tab) {
                Text(msg).font(.caption2).foregroundStyle(.white)
                    .padding(8).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: 260, alignment: .trailing)
                    .padding(.top, topPadding + 46).padding(.trailing, 14)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Shown when the current tab has nothing yet: it's fetching, needs a login, or failed.
    @ViewBuilder
    private var tabEmptyState: some View {
        VStack(spacing: 16) {
            Text("Finite")
                .font(.system(.largeTitle, design: .serif))
            switch store.status(source, tab) {
            case .needsLogin:
                Text("Log in to \(source.name) once. After that each feed refreshes with \(Controls.postsPerFeed) posts, at most every \(Controls.refreshHours) hours.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Log in to \(source.name)") { loginSource = source }
                    .buttonStyle(.borderedProminent)
            case .error(let msg):
                Text(msg).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Try again") { Task { await store.refresh(source, tab) } }
                    .buttonStyle(.borderedProminent)
            default:
                ProgressView()
                Text("Getting \(source.name) \(source.label(tab))…").foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
    }

    /// "Fetched Tue 9:02 PM. Next after Wed 9:02 AM"
    private func statusText(at: Date, method: String) -> String {
        let f = Date.FormatStyle().weekday(.abbreviated).hour().minute()
        var t = "Fetched \(at.formatted(f))."
        if let next = store.nextRefresh(source) ?? store.nextRefresh(source, tab) {
            t += " Next after \(next.formatted(f))"
        }
        return t
    }
}

/// Plain letter badge for each source (not the companies' logos).
struct SourceBadge: View {
    let source: Source
    var size: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(source == .x ? Color.primary
                  : source == .tiktok ? Color(red: 0.10, green: 0.72, blue: 0.75)
                  : Color(red: 0.80, green: 0.25, blue: 0.45))
            .frame(width: size, height: size)
            .overlay {
                Text(source.badge)
                    .font(.system(size: size * (source == .x ? 0.5 : 0.4), weight: .heavy, design: .rounded))
                    .foregroundStyle(source == .x ? Color(uiColor: .systemBackground) : .white)
            }
    }
}

/// Plain letter badge for YouTube mode (not the company's logo).
struct YouTubeBadge: View {
    let size: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28)
            .fill(Color(red: 0.85, green: 0.15, blue: 0.15))
            .frame(width: size, height: size)
            .overlay(Text("YT").font(.system(size: size * 0.4, weight: .heavy, design: .rounded)).foregroundStyle(.white))
    }
}

/// iOS 26 adds a dark blur under the top bar when content scrolls beneath it; hide that too.
struct HideTopEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}
