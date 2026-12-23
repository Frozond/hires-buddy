import HiResBuddyCore
import LDACEncoder
import SwiftUI

/// The menu bar panel: headphones and status, the Hi-Res toggle, codec (when the headphones offer more than one),
/// LDAC quality, stream stats, device choice.
struct PanelView: View {
    @ObservedObject var controller: SessionController

    private var isOn: Bool { controller.phase == .connecting || controller.phase == .streaming }
    /// Stopping, or waiting for the headphones to reconnect to macOS: nothing but "Quit" may be touched.
    private var isBusy: Bool { controller.phase == .stopping || controller.isReturningHeadphones }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Toggle("Hi-Res", isOn: Binding(get: { isOn }, set: { controller.setEnabled($0) }))
                .toggleStyle(.switch)
                .disabled(isBusy || (!isOn && !controller.canEnable))
            if controller.phase == .streaming, let device = controller.outputDiverted { divertedNotice(device) }
            if !isOn && !isBusy && !controller.canEnable { hint }
            if !isOn && !isBusy, let selected = controller.selected, selected.isConnected { codecHint(selected) }
            if controller.showsCodecPicker { codecPicker }
            if controller.codec == .ldac { qualityPicker }
            if let stats = controller.stats { statsBlock(stats) }
            Divider()
            headphonePicker
            HStack {
                Button("Refresh List") { controller.refreshHeadphones() }
                    .disabled(isBusy || isOn)
                Spacer()
                Button("Quit") { controller.quit() }   // never disabled: a second press stops any wait
            }
        }
        .padding(14)
        .frame(width: 320)
        .task {
            controller.recheckDriver()
            controller.refreshHeadphones()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(controller.selected?.name ?? "No headphones selected").font(.headline)
            // A failure's text stays the main line; the return to macOS is only a small note under it.
            Text(controller.statusLine).font(.subheadline).foregroundStyle(statusColor)
            if let note = controller.statusNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var statusColor: Color {
        switch controller.phase {
        case .streaming: return .green
        case .error: return .red
        default: return .secondary
        }
    }

    /// The default output left HiRes Buddy during the stream: the music plays on `device`, not the headphones.
    private func divertedNotice(_ device: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Output switched to \(device)").font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("Switch Back to Hi-Res") { controller.reapplyOutput() }
        }
    }

    @ViewBuilder private var hint: some View {
        if !controller.driverInstalled {
            VStack(alignment: .leading, spacing: 6) {
                Text("Install the driver").font(.caption).foregroundStyle(.secondary)
                Button(controller.isInstallingDriver ? "Installing…" : "Install Driver…") { controller.installDriver() }
                    .disabled(controller.isInstallingDriver)
                if let error = controller.driverInstallError {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text("Connect headphones that support LDAC or aptX HD").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// What is known about the selected headphones' codecs before a stream.
    @ViewBuilder private func codecHint(_ h: Headphones) -> some View {
        let known = controller.knownCodecs(h.id)
        if known?.isEmpty == true || (known == nil && h.ldacSampleRates == 0) {
            Text("The headphones don't support Hi-Res codecs (try again?)").font(.caption).foregroundStyle(.secondary)
        } else if known == nil && h.ldacSampleRates == nil {
            Text("The codec is detected the first time you turn this on").font(.caption).foregroundStyle(.secondary)
        } else if let known, known.count == 1 {
            Text("Codec: \(known[0].displayName)").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "LDAC | aptX HD": only for headphones that offer both. While streaming, a switch renegotiates the stream on the
    /// same link (the headphones stay with HiRes Buddy).
    private var codecPicker: some View {
        Picker("Codec", selection: Binding(get: { controller.codec }, set: { controller.codec = $0 })) {
            ForEach(controller.availableCodecs, id: \.self) { kind in
                Text(kind.displayName).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .disabled(isBusy || controller.phase == .connecting)
    }

    /// The stream's rate (48 kHz before one runs): LDAC's bitrates depend on it (990/660/330 at 48/96 kHz,
    /// 909/606/303 at 44.1/88.2 kHz).
    private var streamRate: LDACSampleRate {
        controller.stats.flatMap { LDACSampleRate(rawValue: $0.sampleRate) } ?? .hz48000
    }

    /// "990 | 660 | 330 | Auto" (at the stream's rate): the chosen segment is filled; under Auto the bitrate being
    /// streamed is outlined.
    private var qualityPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(LDACQuality.manualCases, id: \.self) { q in
                    qualitySegment("\(LDACEncoder.nominalBitrate(quality: q, sampleRate: streamRate))",
                                   selected: controller.qualityMode == .manual(q),
                                   live: controller.qualityMode == .auto && controller.stats?.quality == q) {
                        controller.qualityMode = .manual(q)
                    }
                }
                qualitySegment("Auto", selected: controller.qualityMode == .auto, live: false) {
                    controller.qualityMode = .auto
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
            .disabled(isBusy)
            Text(qualityCaption).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var qualityCaption: String {
        guard controller.qualityMode == .auto else { return "Bitrate, kbps · can be changed while playing" }
        guard let q = controller.stats?.quality else { return "Auto: the bitrate follows the radio link" }
        return "Auto: now \(LDACEncoder.nominalBitrate(quality: q, sampleRate: streamRate)) kbps"
    }

    private func qualitySegment(_ title: String, selected: Bool, live: Bool,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.monospacedDigit())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: live ? 1.5 : 0))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 48 → "48", 44 100 → "44.1", 88 200 → "88.2".
    static func khz(_ hz: Int) -> String {
        hz % 1000 == 0 ? "\(hz / 1000)" : String(format: "%.1f", Double(hz) / 1000)
    }

    private func statsBlock(_ s: StreamStats) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            // aptX HD is constant-bitrate: its nominal rate (576 kbps at 48 kHz); LDAC: what is measured on the wire.
            let kbps = s.codec == .aptxHD ? s.nominalBitrateKbps : s.bitrateKbps
            Text("\(s.codecName) · \(Self.khz(s.sampleRate)) kHz · \(kbps) kbps").font(.callout.monospacedDigit())
            Group {
                // lost audio only: what was drained while the headphones had paused the stream is not counted
                Text("Packets: \(s.packets)   Drops: \(s.dropEvents)   Lost: \(String(format: "%.1f", s.lostSeconds)) s")
                Text("Uptime: \(Self.uptime(s.uptime))   Buffer: \(String(format: "%.2f", s.bufferSeconds)) s")
                if s.sinkDelayReporting {
                    Text("Headphone delay: " + (s.sinkDelayMs > 0 ? "\(s.sinkDelayMs) ms" : "—"))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if s.codec == .ldac, !controller.bitrateHistory.samples.isEmpty {
                BitrateChartView(history: controller.bitrateHistory, sampleRate: s.sampleRate)
                    .padding(.top, 4)
            }
        }
    }

    private var headphonePicker: some View {
        Picker("Headphones", selection: Binding(
            get: { controller.selected?.id },
            set: { id in if let h = controller.headphones.first(where: { $0.id == id }) { controller.selectHeadphones(h) } })) {
            if controller.headphones.isEmpty { Text("No paired headphones").tag(String?.none) }
            ForEach(controller.headphones) { h in
                Text(label(h)).tag(String?.some(h.id))
            }
        }
        .disabled(isBusy || isOn)
    }

    private func label(_ h: Headphones) -> String {
        guard h.isConnected else { return "\(h.name) — not connected" }
        if let known = controller.knownCodecs(h.id) {
            return known.isEmpty ? "\(h.name) — no Hi-Res" : "\(h.name) — " + known.map(\.displayName).joined(separator: ", ")
        }
        switch h.ldacSampleRates {
        case 0?: return "\(h.name) — no LDAC"
        case nil: return "\(h.name) — LDAC not checked"
        default: return "\(h.name) — LDAC"
        }
    }

    private static func uptime(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
