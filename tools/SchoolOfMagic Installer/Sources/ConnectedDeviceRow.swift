import SwiftUI

struct ConnectedDevicesCard: View {
    @ObservedObject var state: AppState

    private var selectedID: String? {
        state.selectedDeviceID
    }

    private var missingSelection: String? {
        guard let selectedID,
              !state.connectedDevices.contains(where: { $0.id == selectedID }) else { return nil }
        return selectedID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Connected devices")
                        .font(Theme.Typo.titleMd)
                        .foregroundColor(Theme.onSurface)
                    Text("Select an iPhone or iPad to build, install, and launch Hogwarts Legacy automatically.")
                        .font(Theme.Typo.bodySm)
                        .foregroundColor(Theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if state.isDeviceDiscoveryRunning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Discovering devices")
                }
                Button {
                    Task { await state.refreshConnectedDevices() }
                } label: {
                    Label("Refresh devices", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SecondaryPillButtonStyle())
                .disabled(state.isDeviceDiscoveryRunning || state.isBuilding)
            }

            if let selectedID, state.connectedDevices.contains(where: { $0.id == selectedID }) {
                Label("Next import: build Hogwarts Legacy and install on the selected device.", systemImage: "checkmark.circle.fill")
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.primary)
            } else if missingSelection != nil {
                Label("The saved device is disconnected. Reconnect it or choose another destination.", systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Label("Next import: build a Mac app (no device selected).", systemImage: "desktopcomputer")
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.onSurfaceVariant)
            }

            VStack(spacing: Theme.Space.sm) {
                macOnlyButton
                ForEach(state.connectedDevices) { device in
                    DeviceRow(device: device, isSelected: selectedID == device.id) {
                        state.selectDevice(device.id)
                    }
                }
            }

            if state.connectedDevices.isEmpty && !state.isDeviceDiscoveryRunning {
                Text(missingSelection == nil
                     ? "No paired iPhone or iPad found. Connect and trust your device, turn on Developer Mode, then refresh."
                     : "The saved device is disconnected. Reconnect it or choose another destination.")
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = state.deviceDiscoveryError {
                Text(error)
                    .font(Theme.Typo.bodySm)
                    .foregroundColor(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .task { await state.refreshConnectedDevices() }
        .onDisappear { state.cancelDeviceDiscovery() }
        .disabled(state.isBuilding)
    }

    private var macOnlyButton: some View {
        DestinationRow(
            icon: "desktopcomputer",
            title: "Mac only",
            subtitle: "Package a Mac app without installing Hogwarts Legacy",
            isSelected: selectedID == nil,
            action: { state.selectDevice(nil) }
        )
    }
}

private struct DeviceRow: View {
    let device: ConnectedDevice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        DestinationRow(
            icon: device.iconName,
            title: device.name,
            subtitle: device.subtitle,
            isSelected: isSelected,
            action: action
        )
        .accessibilityLabel(device.name)
        .accessibilityValue(device.subtitle)
    }
}

private struct DestinationRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.md) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundColor(isSelected ? Theme.primary : Theme.onSurfaceVariant)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(title)
                        .font(Theme.Typo.titleSm)
                        .foregroundColor(Theme.onSurface)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(Theme.Typo.monoSm)
                        .foregroundColor(Theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.sm)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? Theme.primary : Theme.outline)
            }
            .padding(Theme.Space.md)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.base)
                    .fill(isSelected ? Theme.primary.opacity(0.09) : Theme.surfaceLowest)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.base)
                    .strokeBorder(isSelected ? Theme.primary : Theme.outlineVariant.opacity(0.5), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.base))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected ? "Selected installation destination" : "Set as installation destination")
    }
}
