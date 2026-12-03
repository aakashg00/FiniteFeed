import SwiftUI

/// Controls for the whole app: how often feeds refresh, how much you see, what you can do,
/// and what gets filtered out. Defaults are the values the app has always used.
struct SettingsView: View {
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controls = ControlsWatcher.shared
    var onLogIn: (Source) -> Void

    @State private var loggedIn: [Source: Bool] = [:]
    @State private var confirmReset = false

    typealias K = Controls.Key
    // Feeds
    @AppStorage(K.refreshHours) private var refreshHours = 12
    @AppStorage(K.postsPerFeed) private var postsPerFeed = 20
    // Interactions
    @AppStorage(K.viewReplies) private var viewReplies = true
    @AppStorage(K.canReply) private var canReply = true
    @AppStorage(K.canLike) private var canLike = true
    @AppStorage(K.canRepost) private var canRepost = true
    @AppStorage(K.canPost) private var canPost = true
    @AppStorage(K.showCounts) private var showCounts = true
    @AppStorage(K.showMessages) private var showMessages = true
    @AppStorage(K.repliesCount) private var repliesCount = 10
    // Stories
    @AppStorage(K.fetchStories) private var fetchStories = true
    @AppStorage(K.storyAccounts) private var storyAccounts = 15
    @AppStorage(K.storyItems) private var storyItems = 10
    // Trending
    @AppStorage(K.trendsCount) private var trendsCount = 20
    @AppStorage(K.showHeadlines) private var showHeadlines = true
    @AppStorage(K.headlinesCount) private var headlinesCount = 10
    @AppStorage(K.trendPostsCount) private var trendPostsCount = 10
    // Profiles
    @AppStorage(K.viewProfiles) private var viewProfiles = true
    @AppStorage(K.profilePostsCount) private var profilePostsCount = 10
    // Filters
    @AppStorage(K.hideReposts) private var hideReposts = false
    @AppStorage(K.hideQuotes) private var hideQuotes = false
    @AppStorage(K.mediaOnly) private var mediaOnly = false
    // YouTube
    @AppStorage(K.youtubeOn) private var youtubeOn = true
    @AppStorage(K.ytMatch) private var ytMatch = 70
    @AppStorage(K.ytResults) private var ytResults = 1
    @AppStorage(K.ytSuggestions) private var ytSuggestions = false

    var body: some View {
        NavigationStack {
            Form {
                accounts
                feeds
                interactions
                filters
                stories
                trending
                profiles
                youtube
                nextRefresh

                if let err = store.lastDirectError {
                    Section("X direct API") {
                        Text(err).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button("Reset all controls to defaults", role: .destructive) { confirmReset = true }
                } footer: {
                    Text("Finite: \(postsPerFeed) posts per feed, refreshed at most every \(refreshHours) hours. When you reach the end, you're done.")
                }
            }
            .navigationTitle("Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { await checkLogins() }
            .confirmationDialog("Reset every control to its default? Muted words and accounts are kept.",
                                isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive, action: resetDefaults)
            }
        }
    }

    // MARK: Sections

    private var accounts: some View {
        Section("Accounts") {
            ForEach(Source.allCases) { s in
                HStack(spacing: 12) {
                    SourceBadge(source: s, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.name)
                        Text(loggedIn[s] == true ? "Logged in" : "Not logged in")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if loggedIn[s] == true {
                        Button("Log out", role: .destructive) {
                            Task {
                                await store.logOut(s)
                                await checkLogins()
                            }
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Button("Log in") { onLogIn(s) }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var feeds: some View {
        Section {
            SliderRow("Refresh at most every", value: $refreshHours, in: 4...48) { "\($0) hours" }
            SliderRow("Posts per feed", value: $postsPerFeed, in: 3...25) { "\($0)" }
            ForEach(Source.allCases) { s in
                ForEach(s.tabs, id: \.self) { t in
                    let on = Controls.tabOn(s, t)
                    let isLast = on && Controls.tabs(s) == [t]
                    Toggle("\(s.name) \(s.label(t))", isOn: Binding(
                        get: { on },
                        set: { Controls.setTab(s, t, on: $0) }))
                        .disabled(isLast)
                }
            }
        } header: {
            Text("Feeds")
        } footer: {
            Text("A shorter refresh time takes effect right away. More posts per feed show up at the next refresh. Tabs you switch off disappear and stop being fetched; each app keeps at least one.")
        }
    }

    private var interactions: some View {
        Section {
            Toggle("See replies and comments", isOn: $viewReplies)
            if viewReplies {
                SliderRow("Replies or comments shown", value: $repliesCount, in: 3...25) { "\($0)" }
            }
            Toggle("Reply and comment", isOn: $canReply)
            Toggle("Like", isOn: $canLike)
            Toggle("Repost and quote (X)", isOn: $canRepost)
            Toggle("Write new posts (X)", isOn: $canPost)
            Toggle("Show like, repost and view counts", isOn: $showCounts)
            Toggle("Messages button", isOn: $showMessages)
        } header: {
            Text("What you can do")
        } footer: {
            Text("Buttons for anything switched off are removed. Replies and comments show the top ones, as X and Instagram rank them.")
        }
    }

    private var filters: some View {
        Section {
            NavigationLink {
                ListEditor(key: K.mutedWords, title: "Muted words",
                           placeholder: "Add a word or phrase",
                           footer: "Posts, replies, comments, trends and headlines that contain any of these are hidden. Matches whole words, ignoring case: muting “ai” won't hide “said”.")
            } label: {
                LabeledContent("Muted words", value: count(K.mutedWords))
            }
            NavigationLink {
                ListEditor(key: K.mutedAccounts, title: "Muted accounts",
                           placeholder: "Add a username", isAccounts: true,
                           footer: "Posts, reposts, quotes, replies, comments and stories from these accounts are hidden, on both X and Instagram.")
            } label: {
                LabeledContent("Muted accounts", value: count(K.mutedAccounts))
            }
            Toggle("Hide reposts (X)", isOn: $hideReposts)
            Toggle("Hide quote posts (X)", isOn: $hideQuotes)
            Toggle("Only posts with photos or videos", isOn: $mediaOnly)
        } header: {
            Text("Filters")
        } footer: {
            Text("Filters apply right away. When any filter is on, each refresh fetches extra posts so feeds still fill up.")
        }
    }

    private var stories: some View {
        Section {
            Toggle("Instagram stories", isOn: $fetchStories)
            if fetchStories {
                SliderRow("Accounts", value: $storyAccounts, in: 1...30) { "\($0)" }
                SliderRow("Stories per account", value: $storyItems, in: 1...20) { "\($0)" }
                if let info = store.storiesInfo {
                    Text(info).font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Stories")
        } footer: {
            Text("To get stories, the app opens Instagram's story viewer in the background. It blocks the requests that mark stories as seen, but that can't be guaranteed. Turn this off if you don't want to risk showing up as a viewer.")
        }
    }

    private var trending: some View {
        Section {
            SliderRow("Trends shown", value: $trendsCount, in: 3...25) { "\($0)" }
            Toggle("Headlines", isOn: $showHeadlines)
            if showHeadlines {
                SliderRow("Headlines shown", value: $headlinesCount, in: 1...20) { "\($0)" }
            }
            SliderRow("Posts per trend or headline", value: $trendPostsCount, in: 3...25) { "\($0)" }
        } header: {
            Text("X Trending")
        } footer: {
            Text("More trends or headlines than were fetched show up at the next refresh.")
        }
    }

    private var profiles: some View {
        Section {
            Toggle("Open profiles", isOn: $viewProfiles)
            if viewProfiles {
                SliderRow("Posts shown on a profile", value: $profilePostsCount, in: 3...25) { "\($0)" }
            }
        } header: {
            Text("Profiles")
        } footer: {
            Text("Tap a name, photo or @mention to see the profile in the app: bio, counts and the latest posts. Off: names and mentions aren't tappable.")
        }
    }

    private var youtube: some View {
        Section {
            Toggle("YouTube", isOn: $youtubeOn)
            if youtubeOn {
                SliderRow("Title match needed", value: $ytMatch, in: 50...100, step: 5) { "\($0)%" }
                SliderRow("Results shown", value: $ytResults, in: 1...5) { "\($0)" }
                Toggle("Suggestions at the end of a video", isOn: $ytSuggestions)
            }
        } header: {
            Text("YouTube")
        } footer: {
            Text("There's never a YouTube feed or home page. A search shows only videos whose title matches what you typed by this much, both ways. With suggestions on, YouTube's end-of-video picks show, and tapping one plays it here.")
        }
    }

    private var nextRefresh: some View {
        Section {
            ForEach(Source.allCases) { s in
                LabeledContent {
                    if let next = store.nextRefresh(s) {
                        Text(next < Date() ? "When you next open it" : next.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                    } else {
                        Text("When you open it")
                    }
                } label: {
                    HStack(spacing: 10) {
                        SourceBadge(source: s, size: 22)
                        Text(s.name)
                    }
                }
            }
        } header: {
            Text("Next refresh")
        } footer: {
            Text("Each app's tabs refresh together every \(refreshHours) hours, when you open the app. An empty tab fetches right away on its own, then joins the others' schedule. There's no pull-to-refresh on purpose.")
        }
    }

    // MARK: Helpers

    private func count(_ key: String) -> String {
        let n = Controls.list(key).count
        return n == 0 ? "None" : "\(n)"
    }

    private func checkLogins() async {
        for s in Source.allCases {
            loggedIn[s] = await SiteCookies.isLoggedIn(s)
        }
    }

    private func resetDefaults() {
        let keep: Set<String> = [K.mutedWords, K.mutedAccounts]
        for (k, _) in UserDefaults.standard.dictionaryRepresentation()
        where (k.hasPrefix("c.") || k == K.fetchStories) && !keep.contains(k) {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }
}

/// A labeled whole-number slider.
struct SliderRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    let label: (Int) -> String

    init(_ title: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1, label: @escaping (Int) -> String) {
        self.title = title
        _value = value
        self.range = range
        self.step = step
        self.label = label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(label(min(max(value, range.lowerBound), range.upperBound)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: Binding(
                get: { Double(min(max(value, range.lowerBound), range.upperBound)) },
                set: { value = Int($0.rounded()) }),
                   in: Double(range.lowerBound)...Double(range.upperBound),
                   step: Double(step))
        }
    }
}

/// Edits a muted words or accounts list (stored one per line).
struct ListEditor: View {
    let key: String
    let title: String
    let placeholder: String
    var isAccounts = false
    let footer: String

    @AppStorage private var raw: String
    @State private var draft = ""

    init(key: String, title: String, placeholder: String, isAccounts: Bool = false, footer: String) {
        self.key = key
        self.title = title
        self.placeholder = placeholder
        self.isAccounts = isAccounts
        self.footer = footer
        _raw = AppStorage(wrappedValue: "", key)
    }

    private var items: [String] { Controls.list(key) }

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField(placeholder, text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } footer: {
                Text(footer)
            }
            if !items.isEmpty {
                Section {
                    ForEach(items, id: \.self) { item in
                        Text(isAccounts ? "@\(item)" : item)
                    }
                    .onDelete { idx in
                        var list = items
                        list.remove(atOffsets: idx)
                        raw = list.joined(separator: "\n")
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        var entry = draft.trimmingCharacters(in: .whitespaces)
        if isAccounts {
            entry = entry.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            // Accept a pasted profile link too.
            if let u = URL(string: entry), u.host != nil, let last = u.path.split(separator: "/").first {
                entry = String(last)
            }
        }
        guard !entry.isEmpty, !items.contains(where: { $0.lowercased() == entry.lowercased() }) else { draft = ""; return }
        raw = (items + [entry]).joined(separator: "\n")
        draft = ""
    }
}
