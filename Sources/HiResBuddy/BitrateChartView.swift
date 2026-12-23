import Charts
import HiResBuddyCore
import SwiftUI

/// Compact 60-second LDAC bitrate chart: overlays Auto's target step (`targetKbps`), measured wire bitrate
/// (`measuredKbps`), and markers for seconds with socket backpressure or drops.
struct BitrateChartView: View {
    let history: BitrateHistory
    let sampleRate: Int

    private var samples: [BitrateSample] { history.samples }
    private var tiers: [Int] { BitrateHistory.referenceTiers(sampleRate: sampleRate) }

    private var yMax: Int {
        let topTier = tiers.last ?? 990
        let peak = samples.map { max($0.measuredKbps, $0.targetKbps) }.max() ?? topTier
        return max(topTier + 60, peak + 40)
    }

    private func age(of sample: BitrateSample) -> Double {
        max(-BitrateHistory.windowSeconds, sample.uptime - history.latestUptime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Chart {
                ForEach(samples) { sample in
                    let x = age(of: sample)
                    AreaMark(
                        x: .value("Age", x),
                        yStart: .value("Baseline", 0),
                        yEnd: .value("Measured", sample.measuredKbps)
                    )
                    .interpolationMethod(.linear)
                    .foregroundStyle(LinearGradient(
                        colors: [Color.accentColor.opacity(0.22), Color.accentColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom))

                    LineMark(
                        x: .value("Age", x),
                        y: .value("Target", sample.targetKbps),
                        series: .value("Series", "Target")
                    )
                    .interpolationMethod(.stepEnd)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .foregroundStyle(Color.secondary.opacity(0.65))

                    LineMark(
                        x: .value("Age", x),
                        y: .value("Measured", sample.measuredKbps),
                        series: .value("Series", "Measured")
                    )
                    .interpolationMethod(.linear)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(Color.accentColor)
                }

                // One point alone draws no line segment; show a dot until the second 1 s tick arrives.
                if samples.count == 1, let only = samples.first {
                    PointMark(x: .value("Age", age(of: only)), y: .value("Measured", only.measuredKbps))
                        .symbolSize(16)
                        .foregroundStyle(Color.accentColor)
                }

                ForEach(samples.filter { $0.issue != nil }) { sample in
                    PointMark(x: .value("Age", age(of: sample)), y: .value("Measured", sample.measuredKbps))
                        .symbolSize(sample.issue == .drop ? 28 : 22)
                        .foregroundStyle(sample.issue == .drop ? Color.red : Color.orange)
                }
            }
            .chartXScale(domain: -BitrateHistory.windowSeconds...0)
            .chartYScale(domain: 0...yMax)
            .chartXAxis {
                AxisMarks(values: [-60.0, -30.0, 0.0]) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(Color.secondary.opacity(0.15))
                    if let seconds = value.as(Double.self) {
                        AxisValueLabel(anchor: seconds == 0 ? .topTrailing : (seconds == -60 ? .topLeading : .top)) {
                            Text(seconds == 0 ? "now" : "\(Int(seconds))s")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: tiers) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                        .foregroundStyle(Color.secondary.opacity(0.28))
                    AxisValueLabel {
                        if let kbps = value.as(Int.self) {
                            Text("\(kbps)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .animation(nil, value: samples.last?.id)
            .frame(height: 68)
            .accessibilityLabel("LDAC bitrate over the past minute")

            legend
        }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Rectangle().fill(Color.accentColor).frame(width: 10, height: 1.5)
                Text("Actual")
            }
            HStack(spacing: 4) {
                DashedLine().stroke(Color.secondary.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .frame(width: 10, height: 1)
                Text("Target")
            }
            Spacer()
            if history.hasBackpressure {
                HStack(spacing: 3) {
                    Circle().fill(Color.orange).frame(width: 5, height: 5)
                    Text("Stall")
                }
            }
            if history.hasDrop {
                HStack(spacing: 3) {
                    Circle().fill(Color.red).frame(width: 5, height: 5)
                    Text("Drop")
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

private struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}
