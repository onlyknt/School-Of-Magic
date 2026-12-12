import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// Design tokens ported 1:1 from the Stitch Tailwind config (dark palette only).
///
/// Palette: the Hogwarts Legacy launcher — warm gold on near-black surfaces.
/// Mapped to the `dark-*` Tailwind tokens (darkMode: 'class'):
///   background surface  #0B0E15, lowest #07090E, low #0F131C, container #151A24,
///   high #1A202B, highest #1F2634, variant #1F2634, outline-variant #414857, outline #6F7586,
///   on-surface #DFE5F8, on-surface-variant #A5ABBD,
///   primary #E2C287, on-primary #523D0E, primary-container #664F1F, secondary #E6C27C,
///   gold-glow #917331, tertiary (frosted blue) #BADEFF, error #FF7164.
enum Theme {
    // Surfaces
    static let background        = Color(hex: 0x0B0E15)   // dark-background / dark-surface
    static let surfaceLowest     = Color(hex: 0x07090E)   // dark-surface-container-lowest
    static let surfaceLow        = Color(hex: 0x0F131C)   // dark-surface-container-low
    static let surfaceContainer  = Color(hex: 0x151A24)   // dark-surface-container
    static let surfaceHigh       = Color(hex: 0x1A202B)   // dark-surface-container-high
    static let surfaceVariant    = Color(hex: 0x1F2634)   // dark-surface-container-highest / variant
    static let outlineVariant    = Color(hex: 0x414857)   // dark-outline-variant
    static let outline           = Color(hex: 0x6F7586)   // dark-outline

    // Content
    static let onSurface         = Color(hex: 0xDFE5F8)   // dark-on-surface
    static let onSurfaceVariant  = Color(hex: 0xA5ABBD)   // dark-on-surface-variant

    // Accents — warm gold
    static let primary           = Color(hex: 0xE2C287)   // dark-primary
    static let onPrimary         = Color(hex: 0x523D0E)   // dark-on-primary
    static let primaryContainer  = Color(hex: 0x664F1F)   // dark-primary-container
    static let primaryContainerOn = Color(hex: 0xFFDFA4)  // dark-on-primary-container
    static let secondary         = Color(hex: 0xE6C27C)   // dark-secondary
    static let goldGlow          = Color(hex: 0x917331)   // gold-glow
    static let tertiary          = Color(hex: 0xBADEFF)   // dark-tertiary (frosted blue)
    static let error             = Color(hex: 0xFF7164)   // dark-error

    // Nav pill
    static let navPill           = Color(hex: 0x151A24)   // dark-surface-container
    static let onNavPill         = Color(hex: 0xA5ABBD)   // dark-on-surface-variant
    static let navPillActive     = Color(hex: 0xE2C287)   // dark-primary
    static let onNavPillActive   = Color(hex: 0x523D0E)   // dark-on-primary

    // Spacing (gutter-*)
    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 32
    }

    // Radii (Tailwind: sm 6, DEFAULT 10, md 12, lg 16)
    enum Radius {
        static let sm: CGFloat = 6
        static let base: CGFloat = 10
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
    }

    /// Typography. The design uses Jost (display/headline), Instrument Sans (title/body/label)
    /// and Spline Sans Mono (mono). Those font files aren't bundled, so these fall back to system
    /// fonts shaped to match (rounded for the geometric display face, monospaced for the mono).
    /// To use the real ones: add the .ttf files, set ATSApplicationFontsPath in Info.plist,
    /// then swap `.system(...)` for `.custom("Jost", size:)` etc. in this one place.
    enum Typo {
        static let displayLg = Font.system(size: 32, weight: .bold, design: .rounded)   // display-lg-mobile, Jost 700
        static let headlineLg = Font.system(size: 26, weight: .bold, design: .rounded)  // Jost 700
        static let headlineMd = Font.system(size: 20, weight: .semibold, design: .rounded) // Jost 600
        static let titleSm    = Font.system(size: 14, weight: .semibold)                 // Instrument Sans 600
        static let titleMd    = Font.system(size: 16, weight: .semibold)                 // Instrument Sans 600
        static let bodyMd     = Font.system(size: 14, weight: .regular)                  // Instrument Sans 400
        static let bodySm     = Font.system(size: 12, weight: .regular)                  // Instrument Sans 400 (11 in HTML; 12 reads better on macOS)
        static let labelLg    = Font.system(size: 16, weight: .bold)                      // label-lg
        static let labelSm    = Font.system(size: 12, weight: .semibold)                  // label-sm (11 in HTML)
        static let monoMd     = Font.system(size: 13, weight: .medium, design: .monospaced) // Spline Sans Mono
        static let monoSm     = Font.system(size: 11, weight: .medium, design: .monospaced) // Spline Sans Mono 500
    }
}

// MARK: - Shared components

struct PrimaryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typo.labelLg)
            .foregroundColor(Theme.onPrimary)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.vertical, Theme.Space.sm)
            .background(
                Capsule().fill(
                    LinearGradient(colors: [Theme.primary, Theme.secondary],
                                   startPoint: .top, endPoint: .bottom)
                )
                .shadow(color: Theme.goldGlow.opacity(0.45), radius: configuration.isPressed ? 2 : 8, y: 2)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SecondaryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typo.labelLg)
            .foregroundColor(Theme.onSurface)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(Capsule().fill(configuration.isPressed ? Theme.surfaceHigh : Theme.surfaceContainer))
            .overlay(Capsule().strokeBorder(Theme.outlineVariant.opacity(0.6), lineWidth: 1))
    }
}

struct CardModifier: ViewModifier {
    var padding: CGFloat = Theme.Space.xl
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.md).fill(Theme.surfaceLow))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md)
                .strokeBorder(Theme.outlineVariant.opacity(0.5), lineWidth: 1))
    }
}

extension View {
    func card(padding: CGFloat = Theme.Space.xl) -> some View {
        modifier(CardModifier(padding: padding))
    }
}

struct PageHeader: View {
    let title: String
    var subtitle: String? = nil
    var centered = false

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: centered ? Theme.Space.sm : Theme.Space.xs) {
            Text(title)
                .font(Theme.Typo.headlineLg)
                .foregroundColor(Theme.onSurface)
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typo.bodyMd)
                    .foregroundColor(Theme.onSurfaceVariant)
                    .multilineTextAlignment(centered ? .center : .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}
