import AppKit
import SwiftUI
import Charts
import IMCore

/// One stacked chart row: a single target measured from one node.
struct TargetChartRow: View {
    @EnvironmentObject var model: AppModel
    let target: Target
    let live: LiveTarget?
    let series: Series?
    let summary: [SummaryWindow]?
    let domain: ClosedRange<Date>
    var showAxis: Bool

    @State private var plotBox = PlotBox()   // plot area inside the chart view, written by ChartBody, read by the overlay


    var color: Color { Theme.seriesColor(target.endpointKey) }
    var pts: [SeriesPoint] { series?.points ?? [] }
    /// What the chart actually draws: at most ~1 point per 2 px, so a long range doesn't mean thousands of marks.
    var marks: [SeriesPoint] { Downsample.buckets(pts, maxPoints: 420) }
    var yMax: Double {
        let m = marks.compactMap { $0.p95 ?? $0.avg }.max() ?? 20
        let top = marks.compactMap(\.max).max() ?? m
        return Swift.max(10, Swift.min(top, m * 2.5)) * 1.15
    }
    var step: TimeInterval { TimeInterval(series?.stepSec ?? 2) }

    var body: some View {
        HStack(spacing: 0) {
            info.frame(width: 190).padding(10)
            Rectangle().fill(Theme.line).frame(width: 1)
            chart.padding(.leading, 6).padding(.trailing, 10).padding(.vertical, 6)
        }
        .frame(height: showAxis ? 128 : 104)
        .background(Theme.panel)
    }

    var info: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StatusDot(state: live?.state ?? .unknown)
                Text(target.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }
            HStack(spacing: 4) {
                Text(target.kind.label).font(Theme.mono(8, .bold)).padding(.horizontal, 3).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(color.opacity(0.7))).foregroundStyle(color)
                Text(target.endpointLabel).font(Theme.mono(9)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(live?.state == .down ? "DOWN" : Fmt.ms(live?.lastRttMs)).font(Theme.mono(20, .bold))
                    .foregroundStyle(live?.state == .down ? Theme.red : Theme.latency(live?.lastRttMs))
                if live?.state != .down { Text("ms").font(Theme.mono(10)).foregroundStyle(Theme.dim) }
            }
            HStack(spacing: 10) {
                mini("AVG", Fmt.ms(live?.avgMs)); mini("P95", Fmt.ms(live?.p95Ms))
                mini("JIT", Fmt.ms(live?.jitterMs)); mini("LOSS", Fmt.pct(live?.lossPct), warn: (live?.lossPct ?? 0) > 0)
            }
            if let p = live?.pathHint { Text("TAILSCALE · \(p.uppercased())").font(Theme.mono(8, .bold)).foregroundStyle(p == "relay" ? Theme.amber : Theme.cyan) }
            else if let u = summary?.first(where: { $0.label == "24h" })?.uptimePct { Text("24H UPTIME \(Fmt.uptime(u))").font(Theme.mono(8, .bold)).foregroundStyle(Theme.faint) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    func mini(_ l: String, _ v: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(l).font(Theme.mono(7, .bold)).foregroundStyle(Theme.faint)
            Text(v).font(Theme.mono(10, .semibold)).foregroundStyle(warn ? Theme.red : Theme.text)
        }
    }

    /// Two layers: the Chart (cached; redrawn only when its data/domain change) and, above it, an AppKit overlay that owns
    /// the crosshair/tooltip/drag selection as plain Core Animation layers. Mouse moves never go through SwiftUI at all.
    var chart: some View {
        ZStack {
            ChartBody(marks: marks, domain: domain, color: color, step: step, yMax: yMax, showAxis: showAxis, box: plotBox).equatable()
                // clip on the left only: zoomed data outside the domain must not paint over the info panel, while the axis labels
                // (right/bottom) may extend past the frame
                .mask { Rectangle().padding(.vertical, -20).padding(.trailing, -20) }
            CrosshairLayer(box: plotBox, domain: domain, pts: pts, step: step,
                           onZoom: { model.zoom = $0 }, onReset: { model.zoom = nil })
        }
        .overlay {
            if pts.isEmpty { Text(series == nil ? "LOADING…" : "NO DATA IN RANGE").font(Theme.mono(10, .semibold)).tracking(1).foregroundStyle(Theme.faint) }
        }
    }
}

/// Plain reference holder for the chart's plot rect (in the chart view's coordinate space). Deliberately not SwiftUI state:
/// preferences set inside a Chart overlay don't propagate out, and the overlay only needs the latest value at event time.
final class PlotBox { var rect: CGRect = .zero }

/// Merges neighbouring points so a chart never draws more than `maxPoints` marks. avg/loss are averaged, min/max/p95 keep
/// their extremes, so spikes stay visible.
enum Downsample {
    static func buckets(_ pts: [SeriesPoint], maxPoints: Int) -> [SeriesPoint] {
        guard pts.count > maxPoints, maxPoints > 0 else { return pts }
        let size = Int((Double(pts.count) / Double(maxPoints)).rounded(.up))
        var out: [SeriesPoint] = []; out.reserveCapacity(maxPoints + 1)
        var i = 0
        while i < pts.count {
            let g = pts[i..<Swift.min(i + size, pts.count)]
            func mean(_ f: (SeriesPoint) -> Double?) -> Double? { let v = g.compactMap(f); return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
            out.append(SeriesPoint(t: g.first!.t, n: g.compactMap(\.n).reduce(0, +), loss: mean { $0.loss },
                                   min: g.compactMap(\.min).min(), avg: mean { $0.avg }, max: g.compactMap(\.max).max(), p95: g.compactMap(\.p95).max()))
            i += size
        }
        return out
    }
}

/// The chart itself. Equatable + `.equatable()` at the call site means SwiftUI skips it entirely unless its data changed
/// (hover/drag live in the AppKit overlay and never invalidate it). Not wrapped in `.drawingGroup()`: that clips the axis
/// labels and hides the plot-area preference the overlay needs.
struct ChartBody: View, Equatable {
    let marks: [SeriesPoint]
    let domain: ClosedRange<Date>
    let color: Color
    let step: TimeInterval
    let yMax: Double
    let showAxis: Bool
    let box: PlotBox   // not part of equality

    static func == (a: ChartBody, b: ChartBody) -> Bool {
        a.marks == b.marks && a.domain == b.domain && a.color == b.color && a.step == b.step && a.yMax == b.yMax && a.showAxis == b.showAxis
    }

    var axisFormat: Date.FormatStyle {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        return span > 2 * 86400 ? .dateTime.month(.abbreviated).day() : (span > 3600 * 6 ? .dateTime.hour().minute() : .dateTime.hour().minute().second())
    }

    var body: some View {
        Chart {
            ForEach(marks, id: \.t) { p in
                if let lo = p.min, let hi = p.max {
                    AreaMark(x: .value("t", p.date), yStart: .value("min", lo), yEnd: .value("max", Swift.min(hi, yMax * 1.5)), series: .value("s", "band"))
                        .foregroundStyle(color.opacity(0.14)).interpolationMethod(.monotone)
                }
                if let a = p.avg {
                    LineMark(x: .value("t", p.date), y: .value("avg", a), series: .value("s", "avg"))
                        .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.6)).interpolationMethod(.monotone)
                }
                if (p.loss ?? 0) >= 99.9 {
                    RectangleMark(xStart: .value("a", p.date), xEnd: .value("b", p.date.addingTimeInterval(Swift.max(step, 1))), yStart: .value("y0", 0), yEnd: .value("y1", yMax))
                        .foregroundStyle(Theme.red.opacity(0.28))
                } else if let l = p.loss, l > 0 {
                    RectangleMark(xStart: .value("a", p.date), xEnd: .value("b", p.date.addingTimeInterval(Swift.max(step, 1))), yStart: .value("y0", 0), yEnd: .value("y1", yMax * 0.14))
                        .foregroundStyle(Theme.red.opacity(Swift.min(0.9, 0.3 + l / 100)))
                }
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...yMax)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.line)
                AxisValueLabel().font(Theme.mono(9)).foregroundStyle(Theme.faint)
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.line.opacity(0.6))
                if showAxis { AxisValueLabel(format: axisFormat).font(Theme.mono(9)).foregroundStyle(Theme.faint) }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                let _ = { box.rect = proxy.plotFrame.map { geo[$0] } ?? .zero }()
                Color.clear
            }
        }
    }
}


// MARK: - Hover overlay (AppKit + Core Animation)
//
// Why not SwiftUI: every SwiftUI redraw per mouse move (even a tiny Canvas, on each of ~8 rows) forces a Core Animation
// commit that waits on the render server, which stalled the main thread for 200+ ms. Moving CALayers directly with
// implicit animations disabled is handled by the window server without re-rendering any SwiftUI content.

/// Keeps the crosshair of every visible chart row on the same instant.
@MainActor final class HoverBus {
    static let shared = HoverBus()
    private let views = NSHashTable<CrosshairView>.weakObjects()
    var date: Date?
    func register(_ v: CrosshairView) { views.add(v) }
    func set(_ d: Date?) {
        if let d, let c = date, abs(c.timeIntervalSince(d)) < 0.05 { return }
        date = d
        for v in views.allObjects where v.window != nil { v.showHover(d) }
    }
}

struct CrosshairLayer: NSViewRepresentable {
    let box: PlotBox
    let domain: ClosedRange<Date>
    let pts: [SeriesPoint]
    let step: TimeInterval
    let onZoom: (ClosedRange<Date>) -> Void
    let onReset: () -> Void

    func makeNSView(context: Context) -> CrosshairView {
        let v = CrosshairView(); HoverBus.shared.register(v); return v
    }
    func updateNSView(_ v: CrosshairView, context: Context) {
        v.configure(box: box, domain: domain, pts: pts, step: step, onZoom: onZoom, onReset: onReset)
    }
}

@MainActor final class CrosshairView: NSView {
    private var box = PlotBox()
    private var plot: CGRect { box.rect }
    private var lastPlot: CGRect = .zero
    private var domain: ClosedRange<Date> = Date()...Date().addingTimeInterval(1)
    private var pts: [SeriesPoint] = []
    private var step: TimeInterval = 2
    private var onZoom: ((ClosedRange<Date>) -> Void)?
    private var onReset: (() -> Void)?

    private let line = CALayer(), tip = CALayer(), text = CATextLayer(), sel = CALayer()
    private var dragStartX: CGFloat?
    private var tipPointT: Int?
    private var tracking: NSTrackingArea?

    private static let timeFmt: DateFormatter = { let f = DateFormatter(); f.timeStyle = .medium; f.dateStyle = .none; return f }()
    private static let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        line.backgroundColor = NSColor(Theme.text).withAlphaComponent(0.5).cgColor
        sel.backgroundColor = NSColor(Theme.amber).withAlphaComponent(0.18).cgColor
        tip.backgroundColor = NSColor(Theme.bg).withAlphaComponent(0.95).cgColor
        tip.borderColor = NSColor(Theme.line).cgColor; tip.borderWidth = 1
        text.alignmentMode = .left; text.isWrapped = false
        // Implicit animations off per layer (instead of wrapping every update in its own CATransaction: an explicit top-level
        // begin/commit flushes immediately, i.e. one window-server round trip per row per mouse move).
        let off: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "hidden": NSNull(),
                                       "opacity": NSNull(), "contents": NSNull(), "string": NSNull(), "backgroundColor": NSNull()]
        for l in [sel, line, tip, text] { l.actions = off }
        for l in [sel, line, tip] { l.isHidden = true; layer?.addSublayer(l) }
        tip.addSublayer(text)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        text.contentsScale = s; tip.contentsScale = s; line.contentsScale = s
    }

    func configure(box: PlotBox, domain: ClosedRange<Date>, pts: [SeriesPoint], step: TimeInterval,
                   onZoom: @escaping (ClosedRange<Date>) -> Void, onReset: @escaping () -> Void) {
        self.box = box
        let changed = plot != lastPlot || domain != self.domain || pts.count != self.pts.count || pts.last?.t != self.pts.last?.t
        lastPlot = plot; self.domain = domain; self.pts = pts; self.step = step; self.onZoom = onZoom; self.onReset = onReset
        if changed { tipPointT = nil; showHover(HoverBus.shared.date) }
    }

    // MARK: geometry
    private func x(_ d: Date) -> CGFloat {
        let span = Swift.max(domain.upperBound.timeIntervalSince(domain.lowerBound), 1)
        return plot.minX + CGFloat(d.timeIntervalSince(domain.lowerBound) / span) * plot.width
    }
    private func date(atX px: CGFloat) -> Date? {
        guard plot.width > 1 else { return nil }
        let f = Swift.min(1, Swift.max(0, Double((px - plot.minX) / plot.width)))
        return domain.lowerBound.addingTimeInterval(f * domain.upperBound.timeIntervalSince(domain.lowerBound))
    }
    private func nearest(_ d: Date) -> SeriesPoint? {
        guard !pts.isEmpty else { return nil }
        var lo = 0, hi = pts.count
        while lo < hi { let m = (lo + hi) / 2; if pts[m].date < d { lo = m + 1 } else { hi = m } }
        var best = pts[Swift.min(lo, pts.count - 1)]
        if lo > 0, abs(pts[lo - 1].date.timeIntervalSince(d)) < abs(best.date.timeIntervalSince(d)) { best = pts[lo - 1] }
        return abs(best.date.timeIntervalSince(d)) <= Swift.max(step * 2, 5) ? best : nil
    }

    // MARK: drawing (plain layers, implicit animations off)
    func showHover(_ d: Date?) {
        guard let d, domain.contains(d), plot.width > 1 else { line.isHidden = true; tip.isHidden = true; return }
        let px = (x(d)).rounded(.down)
        line.frame = CGRect(x: px, y: plot.minY, width: 1, height: plot.height); line.isHidden = false
        guard let p = nearest(d) else { tip.isHidden = true; tipPointT = nil; return }
        if tipPointT != p.t { tipPointT = p.t; buildTip(p) }
        let w = tip.bounds.width
        tip.frame.origin = CGPoint(x: Swift.min(px + 5, Swift.max(plot.minX, plot.maxX - w)), y: plot.minY)
        tip.isHidden = false
    }

    private func buildTip(_ p: SeriesPoint) {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ c: Color) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(NSAttributedString(string: s, attributes: [.font: Self.font, .foregroundColor: NSColor(c)]))
        }
        add(Self.timeFmt.string(from: p.date), Theme.dim)
        if let a = p.avg { add("avg \(Fmt.ms(a))  max \(Fmt.ms(p.max)) ms", Theme.text) } else { add("no response", Theme.red) }
        if let l = p.loss, l > 0 { add("loss \(Fmt.pct(l))", Theme.red) }
        let sz = out.size()
        text.string = out
        text.frame = CGRect(x: 5, y: 5, width: ceil(sz.width) + 2, height: ceil(sz.height) + 1)
        tip.bounds = CGRect(x: 0, y: 0, width: ceil(sz.width) + 12, height: ceil(sz.height) + 11)
    }

    // MARK: mouse
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    private func localX(_ e: NSEvent) -> CGFloat { convert(e.locationInWindow, from: nil).x }

    override func mouseMoved(with e: NSEvent) { if let d = date(atX: localX(e)) { HoverBus.shared.set(d) } }
    override func mouseExited(with e: NSEvent) { if dragStartX == nil { HoverBus.shared.set(nil) } }

    override func mouseDown(with e: NSEvent) {
        if e.clickCount >= 2 { onReset?(); return }
        dragStartX = localX(e)
    }
    override func mouseDragged(with e: NSEvent) {
        let cx = localX(e)
        if let d = date(atX: cx) { HoverBus.shared.set(d) }
        guard let sx = dragStartX, abs(cx - sx) >= 6 else { return }
        sel.frame = CGRect(x: Swift.min(sx, cx), y: plot.minY, width: abs(cx - sx), height: plot.height); sel.isHidden = false
    }
    override func mouseUp(with e: NSEvent) {
        defer { dragStartX = nil; sel.isHidden = true }
        guard let sx = dragStartX, abs(localX(e) - sx) >= 6, let a = date(atX: sx), let b = date(atX: localX(e)) else { return }
        let lo = Swift.min(a, b), hi = Swift.max(a, b)
        if hi.timeIntervalSince(lo) >= 10 { onZoom?(lo...hi) }
    }
}
