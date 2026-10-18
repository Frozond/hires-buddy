import HiResBuddyCore
import LDACEncoder
import SwiftUI

/// The menu bar panel: headphones and status, the LDAC toggle, quality, stream stats, device choice.
struct PanelView: View {
    @ObservedObject var controller: SessionController

    private var isOn: Bool { controller.phase == .connecting || controller.phase == .streaming }
    /// Stopping, or waiting for the headphones to reconnect to macOS: nothing but «Выход» may be touched.
    private var isBusy: Bool { controller.phase == .stopping || controller.isReturningHeadphones }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Toggle("Hi-Res", isOn: Binding(get: { isOn }, set: { controller.setEnabled($0) }))
                .toggleStyle(.switch)
                .disabled(isBusy || (!isOn && !controller.canEnable))
            if !isOn && !isBusy && !controller.canEnable { hint }
            if !isOn && !isBusy, let selected = controller.selected, selected.isConnected {
                switch selected.ldacSampleRates {
                case nil: Text("Кодек определится при первом включении").font(.caption).foregroundStyle(.secondary)
                case 0?: Text("Наушники не поддерживают Hi-Res кодеки (повторить попытку?)").font(.caption).foregroundStyle(.secondary)
                default: EmptyView()
                }
            }
            qualityPicker
            if let stats = controller.stats { statsBlock(stats) }
            Divider()
            headphonePicker
            HStack {
                Button("Обновить список") { controller.refreshHeadphones() }
                    .disabled(isBusy || isOn)
                Spacer()
                Button("Выход") { controller.quit() }   // never disabled: a second press stops any wait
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
            Text(controller.selected?.name ?? "Наушники не выбраны").font(.headline)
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

    @ViewBuilder private var hint: some View {
        if !controller.driverInstalled {
            VStack(alignment: .leading, spacing: 6) {
                Text("Установите драйвер").font(.caption).foregroundStyle(.secondary)
                Button(controller.isInstallingDriver ? "Устанавливаю…" : "Установить драйвер…") { controller.installDriver() }
                    .disabled(controller.isInstallingDriver)
                if let error = controller.driverInstallError {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text("Подключите наушники с LDAC").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// «990 | 660 | 330 | Авто»: the chosen segment is filled; under Авто the bitrate being streamed is outlined.
    private var qualityPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(LDACQuality.allCases, id: \.self) { q in
                    qualitySegment("\(LDACEncoder.nominalBitrate(quality: q, sampleRate: .hz48000))",
                                   selected: controller.qualityMode == .manual(q),
                                   live: controller.qualityMode == .auto && controller.stats?.quality == q) {
                        controller.qualityMode = .manual(q)
                    }
                }
                qualitySegment("Авто", selected: controller.qualityMode == .auto, live: false) {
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
        guard controller.qualityMode == .auto else { return "Битрейт, kbps · меняется на лету" }
        guard let q = controller.stats?.quality else { return "Авто: битрейт по состоянию радиоканала" }
        return "Авто: сейчас \(LDACEncoder.nominalBitrate(quality: q, sampleRate: .hz48000)) kbps"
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
            Text("\(s.codecName) · \(Self.khz(s.sampleRate)) kHz · \(s.bitrateKbps) kbps").font(.callout.monospacedDigit())
            Group {
                Text("Пакеты: \(s.packets)   Провалы: \(s.dropEvents)")
                Text("Аптайм: \(Self.uptime(s.uptime))   Буфер: \(String(format: "%.2f", s.bufferSeconds)) с")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var headphonePicker: some View {
        Picker("Наушники", selection: Binding(
            get: { controller.selected?.id },
            set: { id in if let h = controller.headphones.first(where: { $0.id == id }) { controller.selectHeadphones(h) } })) {
            if controller.headphones.isEmpty { Text("Нет сопряжённых наушников").tag(String?.none) }
            ForEach(controller.headphones) { h in
                Text(Self.label(h)).tag(String?.some(h.id))
            }
        }
        .disabled(isBusy || isOn)
    }

    private static func label(_ h: Headphones) -> String {
        guard h.isConnected else { return "\(h.name) — не подключены" }
        switch h.ldacSampleRates {
        case 0?: return "\(h.name) — без LDAC"
        case nil: return "\(h.name) — LDAC не проверено"
        default: return "\(h.name) — LDAC"
        }
    }

    private static func uptime(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
