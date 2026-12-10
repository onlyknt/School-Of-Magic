import SwiftUI

// Values transcribed from Design/reference.html. All dimensions are in the
// reference's CSS-pixel coordinate system, before FitToScreen scales them.
enum LauncherTheme {
    static let designSize = CGSize(width: 844, height: 390)

    static let radiusSM: CGFloat = 6
    static let radiusDefault: CGFloat = 10
    static let radiusMD: CGFloat = 12
    static let radiusXL: CGFloat = 20

    static let background = color("07090E")
    static let surface = color("0B0E15")
    static let surfaceContainer = color("151A24")
    static let surfaceContainerLow = color("0F131C")
    static let surfaceContainerHigh = color("1A202B")
    static let surfaceContainerHighest = color("1F2634")
    static let primary = color("E2C287")
    static let onPrimary = color("523D0E")
    static let secondary = color("E6C27C")
    static let onSurface = color("DFE5F8")
    static let onSurfaceVariant = color("A5ABBD")
    static let outlineVariant = color("414857")
    static let error = color("FF7164")

    static let display = Font.custom("Jost-Bold", fixedSize: 24)
    static let title = Font.custom("InstrumentSans-SemiBold", fixedSize: 14)
    static let label = Font.custom("InstrumentSans-SemiBold", fixedSize: 11)
    static let body = Font.custom("InstrumentSans-Regular", fixedSize: 12)
    static let playLabel = Font.custom("Jost-Bold", fixedSize: 16)
    static let version = Font.custom("SplineSansMono-Medium", fixedSize: 11)

    static func color(_ hex: String) -> Color {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        return Color(
            .sRGB,
            red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }
}
