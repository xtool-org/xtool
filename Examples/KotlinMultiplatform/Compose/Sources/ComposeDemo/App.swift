import ComposeProbe
import SwiftUI

struct ComposeContent: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        HomeKt.homeController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

@main struct ComposeDemoApp: App {
    var body: some Scene {
        WindowGroup {
            ComposeContent().frame(width: 300, height: 100)
        }
    }
}
