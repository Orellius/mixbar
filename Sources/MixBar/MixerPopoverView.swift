import AppKit
import MixerAudio
import MixerCore
import SwiftUI

struct MixerPopoverView: View {
    @ObservedObject var model: MixerCoordinator
    var onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.permissionStatus == .missingUsageDescription || model.permissionStatus == .deniedOrSilent {
                permissionBanner
                    .padding(.bottom, 10)
            }
            outputSection
            Divider().padding(.vertical, 10)
            appSection
            footer
        }
        .padding(14)
        .frame(width: 344)
    }

    // MARK: - Permission Banner

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 12))
                Text(bannerTitle)
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(bannerDetail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if model.permissionStatus == .deniedOrSilent {
                    Button("Open Privacy Settings") {
                        openAudioPrivacySettings()
                    }
                    .controlSize(.small)
                }
                Button("Retry") {
                    model.retryPermissionCheck()
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
    }

    private var bannerTitle: String {
        switch model.permissionStatus {
        case .missingUsageDescription:
            return "Audio Capture Key Missing"
        case .deniedOrSilent:
            return "System Audio Permission Blocked"
        default:
            return ""
        }
    }

    private var bannerDetail: String {
        switch model.permissionStatus {
        case .missingUsageDescription:
            return "NSAudioCaptureUsageDescription is missing from the host app Info.plist. Per-app mixing is paused to prevent silent mute."
        case .deniedOrSilent:
            return "macOS returned silence for process taps. Taps were released so apps stay audible. Allow MixBar under Screen & System Audio Recording, then retry."
        default:
            return ""
        }
    }

    private func openAudioPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Output

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("OUTPUT")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .kerning(0.6)

            Menu {
                ForEach(model.outputs) { device in
                    Button {
                        model.selectOutput(device)
                    } label: {
                        HStack {
                            Label(device.name, systemImage: device.symbol)
                            if device.id == model.currentOutput {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: currentDevice?.symbol ?? "speaker.wave.2.fill")
                        .frame(width: 16)
                    Text(currentDevice?.name ?? "No output device")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.09)))

            mainLevel
            bassLevel
        }
    }

    private var bassLevel: some View {
        HStack(spacing: 9) {
            Button(action: model.toggleBassBoost) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 11, weight: model.bassBoost > 0.001 ? .semibold : .regular))
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.bassBoost > 0.001 ? Color.accentColor : Color.secondary)
            .accessibilityLabel(model.bassBoost > 0.001 ? "Disable Bass Boost" : "Enable Bass Boost")
            .help("Bass Boost (+0 to +12 dB at 95 Hz, saved per output device)")

            Slider(
                value: Binding(
                    get: { Double(model.bassBoost) },
                    set: { model.setBassBoost(Float($0)) }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .help("Bass Boost (+0 to +12 dB at 95 Hz)")

            Text("\(Int((model.bassBoost * 100).rounded()))%")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(model.bassBoost > 0.001 ? Color.accentColor : Color.secondary)
                .frame(width: 38, alignment: .trailing)
                .monospacedDigit()
        }
        .disabled(model.currentOutputUID == nil)
    }

    private var currentDevice: OutputDevice? {
        model.outputs.first { $0.id == model.currentOutput }
    }

    @ViewBuilder
    private var mainLevel: some View {
        if let volume = model.mainVolume {
            HStack(spacing: 9) {
                Button(action: model.toggleMainMute) {
                    Image(systemName: model.mainMuted ? "speaker.slash.fill" : speakerSymbol(volume))
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.mainMuted ? Color.orange : Color.primary)
                .accessibilityLabel(model.mainMuted ? "Unmute output" : "Mute output")

                Slider(
                    value: Binding(
                        get: { Double(model.mainMuted ? 0 : volume) },
                        set: { model.setMainVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .controlSize(.small)

                Text("\(Int(((model.mainMuted ? 0 : volume) * 100).rounded()))%")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
                    .monospacedDigit()
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "speaker.slash").font(.system(size: 11))
                Text("This output has no software volume")
                    .font(.system(size: 11))
            }
            .foregroundStyle(.tertiary)
        }
    }

    private func speakerSymbol(_ volume: Float) -> String {
        switch volume {
        case ..<0.01: return "speaker.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    // MARK: - Apps

    private var appSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("APPS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .kerning(0.6)
                Spacer()
                if model.rows.contains(where: \.needsTap) {
                    Button("Reset", action: model.resetApps)
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if model.rows.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nothing is playing")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("Apps appear here while they have audio.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 10)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 8) {
                        ForEach(model.rows) { row in
                            AppMixerRowView(
                                row: row,
                                icon: model.icons[row.id],
                                outputs: model.outputs,
                                maxSlider: model.maxSlider,
                                onSliderChange: { model.setSlider($0, for: row.id) },
                                onToggleMute: { model.toggleMute(for: row.id) },
                                onSelectOutput: { model.setTargetOutput(uid: $0, for: row.id) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 360)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().padding(.vertical, 8)
            HStack(spacing: 8) {
                Button(action: onQuit) {
                    HStack(spacing: 4) {
                        Image(systemName: "power").font(.system(size: 10))
                        Text("Quit MixBar").font(.system(size: 11))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Menu {
                    Button {
                        model.setBoostEnabled(!model.boostEnabled)
                    } label: {
                        if model.boostEnabled {
                            Label("Allow Boost (150%)", systemImage: "checkmark")
                        } else {
                            Text("Allow Boost (150%)")
                        }
                    }
                    if !LoginItem.isEmbedded {
                        Button(LoginItem.isEnabled ? "Stop Opening at Login" : "Open at Login") {
                            LoginItem.toggle()
                        }
                    }
                    Divider()
                    Button("Reset All Levels", action: model.resetAll)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 22)
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct AppMixerRowView: View {
    let row: AppMixerRow
    let icon: NSImage?
    let outputs: [OutputDevice]
    let maxSlider: Float
    let onSliderChange: (Float) -> Void
    let onToggleMute: () -> Void
    let onSelectOutput: (String?) -> Void

    var body: some View {
        HStack(spacing: 9) {
            appIcon
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(row.app.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if !row.app.isPlaying {
                        Text("idle")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    outputRouteMenu
                    Text("\(Int((row.effectiveSlider * 100).rounded()))%")
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(row.muted ? Color.orange : (row.sliderValue > 1.0 ? Color.accentColor : Color.secondary))
                        .frame(width: 34, alignment: .trailing)
                        .monospacedDigit()
                }

                HStack(spacing: 7) {
                    Slider(
                        value: Binding(
                            get: { Double(row.effectiveSlider) },
                            set: { onSliderChange(Float($0)) }
                        ),
                        in: 0...Double(maxSlider)
                    )
                    .controlSize(.small)
                    .overlay(alignment: .bottomLeading) {
                        if row.peak > 0.005 {
                            GeometryReader { geo in
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.accentColor.opacity(0.45))
                                    .frame(width: max(2, geo.size.width * CGFloat(min(row.peak, 1.0))), height: 3)
                            }
                            .frame(height: 3)
                            .allowsHitTesting(false)
                        }
                    }

                    Button(action: onToggleMute) {
                        Image(systemName: row.muted ? "speaker.slash.fill" : "speaker.wave.2")
                            .font(.system(size: 10))
                            .frame(width: 15)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(row.muted ? Color.orange : Color.secondary)
                    .accessibilityLabel(row.muted ? "Unmute \(row.app.name)" : "Mute \(row.app.name)")
                }
            }
        }
        .padding(.vertical, 2)
        .opacity(row.app.isPlaying ? 1.0 : 0.68)
    }

    private var outputRouteMenu: some View {
        Menu {
            Button {
                onSelectOutput(nil)
            } label: {
                if row.targetOutputUID == nil {
                    Label("Default Output", systemImage: "checkmark")
                } else {
                    Text("Default Output")
                }
            }
            Divider()
            ForEach(outputs) { device in
                Button {
                    onSelectOutput(device.uid)
                } label: {
                    if row.targetOutputUID == device.uid {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Label(device.name, systemImage: device.symbol)
                    }
                }
            }
        } label: {
            Image(systemName: row.targetOutputUID == nil ? "arrow.triangle.branch" : "hifispeaker.fill")
                .font(.system(size: 9))
                .foregroundStyle(row.targetOutputUID == nil ? Color.secondary.opacity(0.6) : Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 16)
        .help(routeTooltip)
    }

    private var routeTooltip: String {
        guard let uid = row.targetOutputUID,
              let device = outputs.first(where: { $0.uid == uid }) else {
            return "Route output (currently System Default)"
        }
        return "Routed to \(device.name)"
    }

    @ViewBuilder
    private var appIcon: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 26, height: 26)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 15))
                .foregroundStyle(.tertiary)
                .frame(width: 26, height: 26)
        }
    }
}
