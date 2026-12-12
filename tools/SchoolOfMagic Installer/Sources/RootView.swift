import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ZStack(alignment: .top) {
            Theme.background.ignoresSafeArea()

            // Subtle warm ambient glow at the top (from-dark-primary/10 to transparent).
            LinearGradient(
                colors: [Theme.primary.opacity(0.10), .clear],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 130)
            .frame(maxWidth: .infinity)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                NavPill()
                    .padding(.top, Theme.Space.lg)
                    .padding(.bottom, Theme.Space.md)

                Group {
                    switch state.tab {
                    case .importNup: ImportView()
                    case .activity:  ActivityView()
                    case .settings:  SettingsView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundColor(Theme.onSurface)
    }
}

/// Segmented tab bar, styled like the launcher's nav: a surface-container track with the
/// selected tab tinted gold (bg-primary/15, border-primary/40, text-primary).
struct NavPill: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            ForEach(AppTab.allCases) { tab in
                let active = state.tab == tab
                Button {
                    withAnimation(.easeOut(duration: 0.12)) { state.tab = tab }
                } label: {
                    Text(tab.rawValue)
                        .font(Theme.Typo.titleSm)
                        .foregroundColor(active ? Theme.primary : Theme.onNavPill)
                        .padding(.horizontal, Theme.Space.lg)
                        .padding(.vertical, Theme.Space.sm)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                                .fill(active ? Theme.primary.opacity(0.15) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.sm)
                                .strokeBorder(active ? Theme.primary.opacity(0.40) : .clear, lineWidth: 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.sm))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Theme.Space.xs)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.md)
                .fill(Theme.surfaceContainer)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.md)
                .strokeBorder(Theme.outlineVariant.opacity(0.5), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
    }
}
