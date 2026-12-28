import SwiftUI

// A Canon's own exposure and white balance: Settings → Camera, and the aperture button on the
// camera preview. Unlike Picture Quality, these change the camera itself.

/// Settings → Camera → Canon camera.
struct CanonSettingsSection: View {
    @ObservedObject var canon: CanonStudio
    @ObservedObject var switcher: AtemSwitcher
    let recording: Bool
    private var busy: Bool { recording || switcher.holdsCameras }

    var body: some View {
        SettingsSection("Canon camera controls") {
            Toggle("Control a Canon over USB", isOn: $canon.enabled)
                .disabled(busy)
            if switcher.holdsCameras { SettingsFooter("Can't change while the ATEM is recording or streaming.") }
            if canon.enabled { CanonCameraList(canon: canon, recording: busy) }
            SettingsFooter("Changes the camera itself, so every app and recorder that gets its picture sees it. Keep its HDMI going to your switcher or capture card, and add a USB cable to this Mac. "
                           + "The camera's picture goes dark for about 5 seconds when StageView connects, and may blink when it lets go, so connect before a show.")
        }
    }
}

/// Every connected Canon, with its controls.
struct CanonCameraList: View {
    @ObservedObject var canon: CanonStudio
    let recording: Bool

    var body: some View {
        if canon.cameras.isEmpty {
            Text("No Canon found. Turn it on in movie mode and connect it with a USB data cable.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(canon.cameras) { camera in
            CanonCameraControls(camera: camera, title: canon.title(of: camera), recording: recording)
        }
    }
}

private struct CanonCameraControls: View {
    @ObservedObject var camera: CanonCamera
    let title: String
    let recording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.callout.weight(.semibold))
                if camera.phase == .connecting || camera.changing != nil { ProgressView().controlSize(.mini) }
            }
            switch camera.phase {
            case .ready:
                ForEach(camera.state.shown) { CanonSettingRow(camera: camera, setting: $0) }
                if camera.state.shown.isEmpty { note("The camera hasn't reported any settings yet.") }
                if let problem = camera.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .connecting:
                note("Connecting. The camera's picture comes back in a few seconds.")
            case .waiting:
                note("Connects when nothing is recording or streaming.")
            case .untested:
                note("StageView hasn't been tested with this model. Try it when you're not recording or streaming.")
                connectButton("Connect")
            case .failed(let reason):
                note("\(reason) Quit EOS Utility, Photos and Image Capture, then try again. If the picture is dark, unplug the USB cable.")
                connectButton("Try Again")
            }
        }
    }

    private func connectButton(_ title: String) -> some View {
        Button(title) { camera.connect() }.disabled(recording)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One setting: the values the camera offers now, or just its value when it offers none.
private struct CanonSettingRow: View {
    @ObservedObject var camera: CanonCamera
    let setting: CanonSetting

    var body: some View {
        let value = camera.state.value(setting) ?? 0
        let options = camera.state.options(setting)
        SettingsRow(setting.name) {
            if options.count > 1 {
                Picker(setting.name, selection: Binding(get: { value }, set: { camera.change(setting, to: $0) })) {
                    // The value now, if the camera's list leaves it out.
                    if !options.contains(value) { Text(setting.label(value) ?? "Other").tag(value) }
                    ForEach(options, id: \.self) { Text(setting.label($0) ?? "").tag($0) }
                }
                .labelsHidden()
                .disabled(camera.changing != nil)
            } else {
                Text(setting.label(value) ?? "Other")
                    .foregroundStyle(.secondary)
                    .help("The camera sets this itself in its current mode. Turn it to M to change it here.")
            }
        }
    }
}

/// On the camera preview while Canon control is on: the same controls, for during a show.
struct CanonPreviewButton: View {
    @ObservedObject var canon: CanonStudio
    @ObservedObject var switcher: AtemSwitcher
    let recording: Bool

    var body: some View {
        if canon.enabled {
            Button { canon.showingPanel.toggle() } label: {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(canon.cameras.isEmpty ? 0.4 : 0.9))
                    .padding(2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Canon camera controls: ISO, aperture, shutter and white balance")
            .popover(isPresented: $canon.showingPanel, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 12) { CanonCameraList(canon: canon, recording: recording || switcher.holdsCameras) }
                    .padding(16)
                    .frame(width: 340)
            }
        }
    }
}
