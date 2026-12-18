import SwiftUI

@main
struct IchibanPlayerApp: App {
    @StateObject private var engine = PlayerEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .tint(Color(red: 0.22, green: 0.77, blue: 0.73))
        }
    }
}
