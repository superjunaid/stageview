import SwiftUI

// The ATEM switcher: set up in Settings → Camera, used from the button on the camera preview.

/// Settings → Camera → ATEM switcher.
struct AtemSettingsSection: View {
    @ObservedObject var switcher: AtemSwitcher

    var body: some View {
        SettingsSection("ATEM switcher") {
            Toggle("Connect to an ATEM on the network", isOn: $switcher.enabled)
            if switcher.enabled {
                SettingsRow("Address") {
                    HStack {
                        TextField("192.168.1.50", text: $switcher.draftAddress)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { switcher.connect() }
                        Button("Connect") { switcher.connect() }
                            .disabled(switcher.draftAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                SettingsRow("Switch with") {
                    Picker("Switch with", selection: $switcher.style) {
                        ForEach(AtemSwitcher.Style.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                }
                AtemStatus(switcher: switcher)
                Toggle("Record on the ATEM too", isOn: $switcher.recordsTogether)
                    .disabled(switcher.recording.phase != .idle)
                SettingsFooter("StageView's Record and Stop buttons start and stop the ATEM as well, and its files get the same name. The ATEM can't pause, so it keeps recording while StageView is paused. Its own file name comes back afterwards.")
            }
            SettingsFooter("Shows what's live and switches cameras, from the button on the camera preview. The ATEM needs an Ethernet connection; its address is in ATEM Setup. "
                           + "While it's recording or streaming, StageView won't connect to a Canon, because that darkens the camera's picture.")
        }
    }
}

/// One line on the connection, and what the switcher is doing.
private struct AtemStatus: View {
    @ObservedObject var switcher: AtemSwitcher

    var body: some View {
        switch switcher.phase {
        case .off: EmptyView()
        case .needsAddress: note("Enter the ATEM's address and press Connect.")
        case .connecting: note("Connecting…")
        case .noAnswer:
            note("No answer from \(switcher.address). Still trying. Check the address, and that StageView is allowed in System Settings → Privacy & Security → Local Network.")
        case .connected:
            HStack(spacing: 6) {
                Text("\(switcher.state.model): \(switcher.liveName ?? "nothing") is live")
                    .font(.callout)
                if switcher.state.recording { Badge(text: "REC", color: .red) }
                if switcher.state.streaming { Badge(text: "STREAMING", color: .red) }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// By the Record button: that the ATEM is recording too, or why it isn't.
struct AtemRecordingNote: View {
    @ObservedObject var switcher: AtemSwitcher

    var body: some View {
        if let note = switcher.recording.note {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
                .frame(maxWidth: 260, alignment: .trailing)
                .help(note)
        } else if switcher.recording.phase == .running {
            Text("ATEM recording too").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// On the camera preview while the ATEM is on: what's live, and a click to switch.
struct AtemPreviewButton: View {
    @ObservedObject var switcher: AtemSwitcher

    var body: some View {
        if switcher.enabled {
            Button { switcher.showingPanel.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle.split.2x2")
                        .font(.system(size: 11, weight: .semibold))
                    if switcher.phase == .connected {
                        if switcher.state.onAir { Circle().fill(.red).frame(width: 7, height: 7) }
                        Text(switcher.liveName ?? "").font(.caption.weight(.semibold)).lineLimit(1)
                    }
                }
                .foregroundStyle(Color.white.opacity(switcher.phase == .connected ? 0.9 : 0.4))
                .padding(2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(switcher.phase == .connected ? "ATEM: \(switcher.liveName ?? "nothing") is live. Click to switch." : "ATEM: not connected")
            .popover(isPresented: $switcher.showingPanel, arrowEdge: .top) {
                AtemPanel(switcher: switcher).padding(16).frame(width: 340)
            }
        }
    }
}

private struct AtemPanel: View {
    @ObservedObject var switcher: AtemSwitcher

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AtemStatus(switcher: switcher)
            if switcher.phase == .connected {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(switcher.state.switchable) { input in
                        let live = switcher.state.program == input.id
                        Button { switcher.switchTo(input) } label: {
                            Text(input.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(live ? Color.white : Color.primary)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(live ? Color.red : Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!switcher.canSwitch)
                        .help(live ? "\(input.name) is live" : "Put \(input.name) live")
                    }
                }
            }
        }
    }
}
