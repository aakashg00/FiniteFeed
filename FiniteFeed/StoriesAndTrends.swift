import AVFoundation
import Combine
import SwiftUI

// MARK: - Stories tray (top of Instagram Home)

struct StoryTray: View {
    let reels: [StoryReel]
    var onOpen: (Int) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(Array(reels.enumerated()), id: \.element.id) { i, reel in
                    Button { onOpen(i) } label: {
                        VStack(spacing: 5) {
                            Avatar(url: reel.user.avatar, size: 60)
                                .padding(3)
                                .overlay(
                                    Circle().stroke(
                                        LinearGradient(colors: [.orange, .pink, .purple],
                                                       startPoint: .bottomLeading, endPoint: .topTrailing),
                                        lineWidth: 2.5)
                                )
                            Text(reel.user.handle)
                                .font(.caption2)
                                .lineLimit(1)
                                .frame(width: 70)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .scrollIndicators(.hidden)
    }
}

struct StoryStart: Identifiable {
    let index: Int
    var id: Int { index }
}

// MARK: - Full-screen story viewer

struct StoryViewer: View {
    let reels: [StoryReel]
    @State var reelIndex: Int
    @State private var itemIndex = 0
    @State private var progress: Double = 0
    @State private var paused = false
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()
    private let photoSeconds = 5.0

    private var reel: StoryReel { reels[reelIndex] }
    private var item: StoryItem { reel.items[min(itemIndex, reel.items.count - 1)] }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                if let player {
                    PlayerLayerView(player: player)
                } else {
                    AsyncImage(url: MediaCache.url(for: item.image)) { img in
                        img.resizable().scaledToFit()
                    } placeholder: { ProgressView().tint(.white) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Tap left half: back. Tap right half: next. Swipe down: close.
            HStack(spacing: 0) {
                Color.clear.contentShape(Rectangle()).onTapGesture { previous() }
                    .frame(maxWidth: .infinity)
                Color.clear.contentShape(Rectangle()).onTapGesture { next() }
                    .frame(maxWidth: .infinity)
            }
            .gesture(
                DragGesture(minimumDistance: 30).onEnded { v in
                    if v.translation.height > 80 { dismiss() }
                }
            )

            VStack(spacing: 10) {
                // Progress bars
                HStack(spacing: 4) {
                    ForEach(0..<reel.items.count, id: \.self) { i in
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.35))
                                Capsule().fill(.white)
                                    .frame(width: geo.size.width * fill(i))
                            }
                        }
                        .frame(height: 2.5)
                    }
                }
                HStack(spacing: 10) {
                    Avatar(url: reel.user.avatar, size: 32)
                    Text(reel.user.handle).font(.subheadline.weight(.semibold))
                    if let d = item.takenAt {
                        Text(d, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.title3.weight(.semibold)).padding(6)
                    }
                }
                Spacer()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.top, 8)
        }
        .statusBarHidden()
        .onAppear { load() }
        .onDisappear { player?.pause() }
        .onReceive(tick) { _ in advanceClock() }
    }

    private func fill(_ i: Int) -> Double {
        if i < itemIndex { return 1 }
        if i > itemIndex { return 0 }
        return progress
    }

    private func load() {
        progress = 0
        player?.pause()
        player = nil
        if let v = item.video, let url = MediaCache.url(for: v) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let p = AVPlayer(url: url)
            player = p
            if !paused { p.play() }
        }
    }

    private func advanceClock() {
        guard !paused else { return }
        if let player, let item = player.currentItem {
            let dur = item.duration.seconds
            let cur = player.currentTime().seconds
            if dur.isFinite, dur > 0 {
                progress = min(1, cur / dur)
                if cur >= dur - 0.05 { next() }
            }
        } else {
            progress += 0.05 / photoSeconds
            if progress >= 1 { next() }
        }
    }

    private func setPaused(_ p: Bool) {
        paused = p
        if p { player?.pause() } else { player?.play() }
    }

    private func next() {
        if itemIndex < reel.items.count - 1 {
            itemIndex += 1
        } else if reelIndex < reels.count - 1 {
            reelIndex += 1
            itemIndex = 0
        } else {
            dismiss()
            return
        }
        load()
    }

    private func previous() {
        if itemIndex > 0 {
            itemIndex -= 1
        } else if reelIndex > 0 {
            reelIndex -= 1
            itemIndex = 0
        }
        load()
    }
}

// MARK: - X Trending

struct TrendsList: View {
    let trends: [Trend]
    @EnvironmentObject private var router: ActionRouter

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(trends.enumerated()), id: \.element.id) { i, t in
                Button {
                    router.trend = t
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Text("\(i + 1)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 3) {
                            if let c = t.context, !c.isEmpty {
                                Text(c).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(t.name).font(.body.weight(.semibold))
                            if let m = t.meta, !m.isEmpty {
                                Text(m).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }
}

// MARK: - X headlines

struct HeadlinesList: View {
    let headlines: [Headline]
    @EnvironmentObject private var router: ActionRouter

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(headlines) { h in
                Button {
                    // Top 10 posts about this headline.
                    router.trend = Trend(name: h.title, context: nil, meta: h.meta)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(h.title).font(.body.weight(.semibold)).multilineTextAlignment(.leading)
                        if let s = h.summary {
                            Text(s).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                        if let m = h.meta, !m.isEmpty {
                            Text(m).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }
}
