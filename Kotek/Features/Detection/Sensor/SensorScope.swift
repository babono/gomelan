//
//  SensorScope.swift
//  Kotek
//
//  The sensor test's oscilloscope: every input's vibration level (the LEVEL
//  stream, 50 Hz) traced over the last few seconds, one channel per input,
//  with each hit the controller reported (EVENT) marked on its trace at the
//  moment it happened and labelled with its strength.
//
//  The point is the shape. Three tiles with a level bar each said only "the
//  sensor moved"; a trace says how high a strike rings, how long it takes to
//  die, whether a neighbour's strike bleeds into this input — crosstalk shows
//  as a bump on one channel under another's hit — and whether a hit the
//  controller reported had a strike under it at all.
//
//  Not observed. It changes fifty times a second, and an @Observable history
//  would rebuild every view that read it on each packet; the scope is drawn
//  from a TimelineView instead, which redraws on the display's clock anyway.
//

import QuartzCore
import SwiftUI

@MainActor
final class SensorScope {
    struct Sample {
        let t: Double
        let level: Double
    }

    struct Mark {
        let t: Double
        let input: Int
        let strength: Int
    }

    /// Seconds of history across the width.
    static let window = 5.0

    private(set) var traces: [[Sample]] = []
    private(set) var marks: [Mark] = []
    /// Held: the picture stops at this instant, and nothing new is kept, so
    /// what is on screen can be read.
    private(set) var heldAt: Double?

    func append(_ levels: [Double], at t: Double = CACurrentMediaTime()) {
        guard heldAt == nil else { return }
        if traces.count != levels.count { traces = Array(repeating: [], count: levels.count) }
        for (i, level) in levels.enumerated() {
            traces[i].append(Sample(t: t, level: level))
        }
        prune(before: t - Self.window - 0.5)
    }

    func mark(_ hit: GangsaSensor.Hit) {
        guard heldAt == nil else { return }
        marks.append(Mark(t: hit.hostTime, input: hit.input, strength: hit.strength))
    }

    var isHeld: Bool {
        heldAt != nil
    }

    func toggleHold() {
        heldAt = heldAt == nil ? CACurrentMediaTime() : nil
    }

    func clear() {
        traces = traces.map { _ in [] }
        marks = []
    }

    /// The highest level on an input over the window ending at `now`.
    func peak(_ input: Int, now: Double) -> Double {
        guard traces.indices.contains(input) else { return 0 }
        return traces[input].lazy.filter { now - $0.t <= Self.window }.map(\.level).max() ?? 0
    }

    private func prune(before t: Double) {
        for i in traces.indices {
            if let cut = traces[i].firstIndex(where: { $0.t >= t }), cut > 0 {
                traces[i].removeFirst(cut)
            }
        }
        marks.removeAll { $0.t < t }
    }
}

/// Every input's channel, in a grid: one column for a few, two for more.
struct SensorScopeView: View {
    let scope: SensorScope
    let sensor: GangsaSensor
    /// Input → the bilah it sits on, on the gangsa in play — "Input 3 · bilah 5".
    let bilah: [Int: Int]

    var body: some View {
        let count = sensor.levels.count
        if count == 0 {
            Text("Connect a controller to see its sensors")
                .font(.sans(14))
                .foregroundStyle(Theme.cream.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let columns = count > 5 ? 2 : 1
            let rows = (count + columns - 1) / columns
            TimelineView(.animation(paused: scope.isHeld)) { timeline in
                // The samples and hits are on the `CACurrentMediaTime` clock;
                // the timeline's date is only what drives the redraw.
                let _ = timeline.date
                let now = scope.heldAt ?? CACurrentMediaTime()
                Grid(horizontalSpacing: 10, verticalSpacing: 8) {
                    ForEach(0 ..< rows, id: \.self) { row in
                        GridRow {
                            ForEach(0 ..< columns, id: \.self) { column in
                                // Down each column first, so inputs 1–5 read
                                // top to bottom on the left.
                                let input = column * rows + row
                                if input < count {
                                    channel(input, now: now)
                                } else {
                                    Color.clear
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func channel(_ input: Int, now: Double) -> some View {
        let plugged = sensor.info.map { !$0.hasPlugDetect || $0.plugged.contains(input) } ?? true
        let level = input < sensor.levels.count ? sensor.levels[input] : 0
        let hits = input < sensor.hitCounts.count ? sensor.hitCounts[input] : 0
        let last = sensor.hits.first { $0.input == input }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle()
                    .fill(plugged ? ScopeTrace.colour(input) : Theme.stone)
                    .frame(width: 8, height: 8)
                Text(bilah[input].map { "Input \(input + 1) · bilah \($0 + 1)" } ?? "Input \(input + 1)")
                    .font(.sans(12, weight: .semibold))
                    .foregroundStyle(Theme.cream.opacity(plugged ? 0.9 : 0.45))
                if !plugged {
                    Text("unplugged")
                        .font(.sans(11))
                        .foregroundStyle(Theme.cream.opacity(0.4))
                }
                Spacer(minLength: 4)
                // Readings, not prose: not translated.
                Text(
                    verbatim: "now \(Int(level * 100)) · peak \(Int(scope.peak(input, now: now) * 100)) · \(hits) hits · last \(last.map { "\($0.strength)" } ?? "—")"
                )
                .font(.sans(11).monospacedDigit())
                .foregroundStyle(Theme.cream.opacity(0.6))
                .lineLimit(1)
            }
            ScopeTrace(scope: scope, input: input, now: now, dim: !plugged)
        }
    }
}

/// One input's trace: the level over the window, newest at the right, with
/// the hits marked where they happened.
private struct ScopeTrace: View {
    let scope: SensorScope
    let input: Int
    let now: Double
    let dim: Bool

    /// One colour per input, so a bump on one channel under another's hit
    /// reads as whose it was.
    static func colour(_ input: Int) -> Color {
        Color(hue: (Double(input) * 0.13).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.95)
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let window = SensorScope.window
            func x(_ t: Double) -> CGFloat {
                w * CGFloat(1 - (now - t) / window)
            }
            func y(_ level: Double) -> CGFloat {
                h * CGFloat(1 - min(1, max(0, level)))
            }

            // Graticule: a line every second, and at a quarter, half and three quarters.
            var grid = Path()
            for s in 1 ..< Int(window) {
                let gx = w * CGFloat(Double(s) / window)
                grid.move(to: CGPoint(x: gx, y: 0))
                grid.addLine(to: CGPoint(x: gx, y: h))
            }
            for q in [0.25, 0.5, 0.75] {
                grid.move(to: CGPoint(x: 0, y: y(q)))
                grid.addLine(to: CGPoint(x: w, y: y(q)))
            }
            ctx.stroke(grid, with: .color(.white.opacity(0.07)), lineWidth: 1)

            let colour = dim ? Theme.stone : Self.colour(input)
            let samples = input < scope.traces.count ? scope.traces[input] : []
            if let first = samples.first {
                var line = Path()
                line.move(to: CGPoint(x: x(first.t), y: y(first.level)))
                for s in samples.dropFirst() {
                    line.addLine(to: CGPoint(x: x(s.t), y: y(s.level)))
                }
                var fill = line
                fill.addLine(to: CGPoint(x: x(samples.last!.t), y: h))
                fill.addLine(to: CGPoint(x: x(first.t), y: h))
                fill.closeSubpath()
                ctx.fill(fill, with: .color(colour.opacity(0.18)))
                ctx.stroke(line, with: .color(colour), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }

            // The controller's own verdicts: a hit, where it was reported.
            for mark in scope.marks where mark.input == input {
                let mx = x(mark.t)
                guard mx >= 0, mx <= w else { continue }
                var tick = Path()
                tick.move(to: CGPoint(x: mx, y: 0))
                tick.addLine(to: CGPoint(x: mx, y: h))
                ctx.stroke(tick, with: .color(Theme.gold), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                ctx.draw(
                    Text("\(mark.strength)").font(.sans(10, weight: .bold).monospacedDigit())
                        .foregroundStyle(Theme.gold),
                    at: CGPoint(x: mx + 3, y: 2),
                    anchor: .topLeading
                )
            }
        }
        .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .frame(minHeight: 30, maxHeight: .infinity)
    }
}
