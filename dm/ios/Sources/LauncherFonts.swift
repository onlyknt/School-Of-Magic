import CoreText
import Foundation

enum LauncherFonts {
    private static var didRegister = false

    /// Register the bundled fonts for both the app and SwiftUI previews.
    static func register() {
        guard !didRegister else { return }
        didRegister = true

        let names = [
            "InstrumentSans-Regular",
            "InstrumentSans-SemiBold",
            "Jost-Bold",
            "SplineSansMono-Medium",
            "MaterialSymbolsOutlined-Regular",
        ]
        for name in names {
            let url = Bundle.main.url(forResource: name, withExtension: "ttf")
                ?? Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts")
                ?? Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "dm/Fonts")
            guard let fontURL = url else { continue }
            CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
        }
    }
}
