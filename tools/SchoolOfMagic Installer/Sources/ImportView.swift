import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    @EnvironmentObject var state: AppState
    @State private var isTargeted = false
    @State private var isHovering = false
    @State private var showImporter = false

    private var nupType: UTType { UTType(filenameExtension: "nup") ?? .data }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            PageHeader(
                title: "Import .nup",
                centered: true)
            dropzone
        }
        .frame(maxWidth: 672)
        .padding(.horizontal, Theme.Space.lg)
        .padding(.bottom, Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [nupType]) { result in
            guard !state.isBuilding else { return }
            if case .success(let url) = result {
                state.selectNup(url)
                state.buildSelectedNup()
            }
        }
    }

    private var dropzone: some View {
        VStack(spacing: Theme.Space.md) {
            ZStack {
                Circle().fill(Theme.surfaceVariant)
                Image(systemName: "arrow.up.doc")
                    .font(.system(size: 20))
                    .foregroundColor(Theme.primary)
            }
            .frame(width: 48, height: 48)

            Text("Import .nup")
                .font(Theme.Typo.headlineMd)
                .foregroundColor(Theme.onSurface)

            Button { showImporter = true } label: {
                Label("Import .nup", systemImage: "folder")
            }
            .buttonStyle(PrimaryPillButtonStyle())

            if let label = state.selectedNupLabel {
                Text(label)
                    .font(Theme.Typo.monoSm)
                    .foregroundColor(Theme.primary)
            }
            if let error = state.importError {
                Text(error)
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Space.xl)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.md).fill(Theme.surfaceLowest))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.md)
                .strokeBorder(isTargeted || isHovering ? Theme.primary : Theme.outlineVariant,
                              style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
        .onHover { isHovering = $0 }
        .onDrop(of: [UTType.fileURL], isTargeted: $isTargeted) { providers in
            guard !state.isBuilding, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    state.selectNup(url)
                    state.buildSelectedNup()
                }
            }
            return true
        }
    }
}
