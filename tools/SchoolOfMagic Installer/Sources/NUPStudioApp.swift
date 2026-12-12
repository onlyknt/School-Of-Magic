import SwiftUI

@main
struct NUPStudioApp: App {
    // The real .nup → RomFS → shader → .app pipeline (scripts/build_ipa_from_nsp.py --platform mac-app).
    @StateObject private var state: AppState

    init() {
        _state = StateObject(wrappedValue: AppState(backend: NUPStudioBackend()))
    }

    var body: some Scene {
        WindowGroup("School Of Magic") {
            RootView()
                .environmentObject(state)
                .frame(minWidth: 640, minHeight: 480)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 720)
    }
}
