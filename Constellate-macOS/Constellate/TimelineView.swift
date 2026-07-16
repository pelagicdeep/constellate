import SwiftUI
import ConstellateCore

/// Bottom strip: weekly histogram of conversation dates. Drag to filter a time
/// range, double-click to clear — the web timeline's exact behavior.
struct TimelineView: View {
    @Bindable var model: AppModel
    @State private var brush: (start: CGFloat, end: CGFloat)? = nil

    private var bins: (counts: [Int], t0: Double, t1: Double)? {
        let times = model.conversations.map(\.created).filter { $0 != 0 }
        guard let lo = times.min(), let hi = times.max() else { return nil }
        let t0 = lo, t1 = hi + 1
        let weeks = max(1, Int(ceil((t1 - t0) / (7 * 86_400_000))))
        let nb = min(200, max(30, weeks))
        var counts = [Int](repeating: 0, count: nb)
        for t in times {
            counts[min(nb - 1, Int((t - t0) / (t1 - t0) * Double(nb)))] += 1
        }
        return (counts, t0, t1)
    }

    var body: some View {
        GeometryReader { geo in
            if let bins {
                let width = geo.size.width
                Canvas { ctx, size in
                    let maxCount = max(1, bins.counts.max() ?? 1)
                    let bw = size.width / CGFloat(bins.counts.count)
                    for (i, v) in bins.counts.enumerated() {
                        let h = CGFloat(v) / CGFloat(maxCount) * (size.height - 18)
                        let binTime = bins.t0 + Double(i) / Double(bins.counts.count) * (bins.t1 - bins.t0)
                        let inRange = binTime >= model.filters.timeMin && binTime <= model.filters.timeMax
                        let rect = CGRect(x: CGFloat(i) * bw + 0.5, y: size.height - 6 - h,
                                          width: max(1, bw - 1.5), height: h)
                        ctx.fill(Path(rect), with: .color(inRange ? Color(nsColor: NSColor(hexRGB: 0xe0a458)).opacity(0.53)
                                                                  : Color(nsColor: NSColor(hexRGB: 0x2e2b25))))
                    }
                    let label = Text("\(fmtDate(bins.t0))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    ctx.draw(label, at: CGPoint(x: 6, y: 8), anchor: .leading)
                    let label2 = Text("\(fmtDate(bins.t1))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    ctx.draw(label2, at: CGPoint(x: size.width - 6, y: 8), anchor: .trailing)
                    if let brush {
                        let x0 = min(brush.start, brush.end)
                        let x1 = max(brush.start, brush.end)
                        ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)),
                                 with: .color(Color(nsColor: NSColor(hexRGB: 0xe0a458)).opacity(0.13)))
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            brush = (value.startLocation.x, value.location.x)
                            let t: (CGFloat) -> Double = { px in
                                bins.t0 + Double(max(0, min(1, px / width))) * (bins.t1 - bins.t0)
                            }
                            model.filters.timeMin = t(min(value.startLocation.x, value.location.x))
                            model.filters.timeMax = t(max(value.startLocation.x, value.location.x))
                            model.drawGeneration += 1
                        }
                        .onEnded { value in
                            if abs(value.location.x - value.startLocation.x) < 4 {
                                clearFilter()
                            }
                            brush = nil
                        }
                )
                .onTapGesture(count: 2) { clearFilter() }
                .overlay(alignment: .topTrailing) {
                    Text(model.timelapseActive
                         ? "time-lapse — watching the archive assemble"
                         : "drag to filter a time range · double-click to clear")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 12)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    // time-lapse playback: filters.timeMax is the playhead, so
                    // the histogram itself lights up as the window advances
                    HStack(spacing: 6) {
                        Button {
                            model.toggleTimelapse()
                        } label: {
                            Image(systemName: model.timelapseActive ? "pause.fill" : "play.fill")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Time-lapse: replay the archive chronologically")
                        if model.timelapseActive {
                            Picker("", selection: $model.timelapseSpeed) {
                                Text("1×").tag(1.0)
                                Text("2×").tag(2.0)
                                Text("4×").tag(4.0)
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.mini)
                            .labelsHidden()
                            .frame(width: 108)
                        }
                    }
                    .padding(.leading, 88)
                    .padding(.top, 2)
                }
            }
        }
        .frame(height: 62)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func clearFilter() {
        model.filters.timeMin = 0
        model.filters.timeMax = .infinity
        model.drawGeneration += 1
    }
}
