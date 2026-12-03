import SwiftUI

@main
struct FiniteFeedApp: App {
    @StateObject private var store = FeedStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}
