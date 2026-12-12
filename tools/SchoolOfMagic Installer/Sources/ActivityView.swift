import SwiftUI

struct ActivityView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                PageHeader(
                    title: "Activity",
                    subtitle: "Live build progress, shader compilation logs, and packaging steps for your .nup archive.")
                buildCard
                if !state.steps.isEmpty { stepsList }
            }
            .frame(maxWidth: 896)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: .infinity)
        }
    }

    private var buildCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(spacing: Theme.Space.sm) {
                        Text(state.buildTitle)
                            .font(Theme.Typo.headlineMd)
                            .foregroundColor(Theme.onSurface)
                        Text(state.buildBadge)
                            .font(Theme.Typo.monoSm)
                            .monospacedDigit()
                            .foregroundColor(Theme.onSurfaceVariant)
                            .padding(.horizontal, Theme.Space.sm)
                            .padding(.vertical, Theme.Space.xs)
                            .background(Capsule().fill(Theme.surfaceVariant))
                    }
                    Text(state.buildSubtitle)
                        .font(Theme.Typo.bodySm)
                        .foregroundColor(Theme.onSurfaceVariant)
                }
                Spacer(minLength: Theme.Space.md)
                if state.buildStatus == .running {
                    Button("Cancel build") { state.cancelBuild() }
                        .buttonStyle(SecondaryPillButtonStyle())
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.surfaceContainer)
                    let failed = state.buildStatus == .cancelled || state.buildStatus == .failed
                    let style: AnyShapeStyle = failed
                        ? AnyShapeStyle(Theme.error)
                        : AnyShapeStyle(LinearGradient(colors: [Theme.primary, Theme.secondary], startPoint: .leading, endPoint: .trailing))
                    Capsule()
                        .fill(style)
                        .frame(width: geo.size.width * min(max(state.buildProgress, 0), 1))
                        .shadow(color: state.buildStatus == .running ? Theme.goldGlow.opacity(0.5) : .clear, radius: 6)
                }
            }
            .frame(height: 8)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(state.log.joined(separator: "\n"))
                    .font(Theme.Typo.monoSm)
                    .monospacedDigit()
                    .foregroundColor(Theme.onSurface)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.md)
            }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.base).fill(Theme.surfaceLow))
        }
        .card()
    }

    private var stepsList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(state.steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
                    Text(glyph(for: step.state))
                        .font(Theme.Typo.monoMd)
                        .foregroundColor(step.state == .pending ? Theme.onSurfaceVariant : Theme.primary)
                        .frame(width: 24, alignment: .leading)
                    Text(step.title)
                        .font(Theme.Typo.titleMd)
                        .foregroundColor(Theme.onSurface)
                        .frame(width: 240, alignment: .leading)
                    Text(step.detail)
                        .font(Theme.Typo.bodyMd)
                        .foregroundColor(Theme.onSurfaceVariant)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, Theme.Space.xs)
    }

    private func glyph(for s: StepState) -> String {
        switch s {
        case .done: return "✓"
        case .active: return "●"
        case .pending: return "—"
        }
    }
}
