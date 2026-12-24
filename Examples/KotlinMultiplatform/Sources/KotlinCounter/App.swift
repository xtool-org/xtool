import Shared
import SwiftUI

@main struct KotlinCounterApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

private struct ContentView: View {
    @State private var counter = Counter()
    @State private var label = "Tap to count"

    var body: some View {
        Button(label) {
            label = counter.increment()
        }
        .buttonStyle(.borderedProminent)
    }
}
