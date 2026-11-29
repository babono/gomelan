//
//  SensorPlayView.swift
//  Kotek
//
//  Dev screen: every input of the strike controller on a scope (`SensorScope`)
//  — up to the controller's whole input count, ten sensors and more at once —
//  and, on Play, a real practice session driven ONLY by the piezo sensors —
//  no camera, no microphone. Three sensors, three bilah, one three-tone kotekan.
//
//  The scope replaced three tiles, one per sensor, each a level bar and a
//  HIT flash: enough to see a sensor was alive, not how it rang, and no room
//  for more than the three the prototype had.
//
//  It runs the same `PlayEngine` as `PlayView`, so the count-in, the partner
//  half, the judgement windows and the score are the real thing; the only
//  difference is where `registerStrike` gets its key and time from. Use it to
//  answer: does the sensor's bar + timestamp alone carry a session, before any
//  work goes into fusing it with vision and audio.
//
//  Ubitan Nyendok, because it is the one figure that fits on three bilah
//  (keys 5…7). Sensor bar 0 sits on the lowest of them.
//

import FactoryKit
import SwiftUI

struct SensorPlayView: View {
    @Environment(AppState.self) private var app
    @State private var viewModel: SensorPlayViewModel

    @MainActor
    init(viewModel: SensorPlayViewModel? = nil) {
        _viewModel = State(wrappedValue: viewModel ?? SensorPlayViewModel())
    }

    var body: some View {
        @Bindable var vm = viewModel

        VStack(spacing: 0) {
            header(vm: vm)
                .headerBar()

            VStack(spacing: 8) {
                packetLine(sensor: vm.sensor)
                SensorScopeView(scope: vm.scope, sensor: vm.sensor, bilah: bilahByInput)
                summary(vm: vm)
            }
            .padding(.horizontal, Theme.headerInset)
            .padding(.bottom, 8)
            .frame(maxHeight: .infinity)

            // Only while a session runs: the rest of the time the scope has
            // the screen.
            if vm.running {
                NotesRiver(
                    engine: vm.engine,
                    keyRange: vm.keys,
                    keyCount: app.profile.keys.count,
                    yourHalf: vm.half
                )
            }
        }
        .background(Theme.ink)
        .onAppear {
            viewModel.onAppear()
        }
        .onDisappear {
            viewModel.onDisappear()
        }
        .onChange(of: vm.half) { _, new in
            viewModel.updateHalf(new)
        }
        .onChange(of: vm.tempo) { _, new in
            viewModel.updateTempo(new)
        }
    }

    /// Which bilah each input sits on, on the gangsa in play.
    private var bilahByInput: [Int: Int] {
        Dictionary(
            app.profile.keys.compactMap { key in key.sensorInput.map { ($0, key.index) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Chrome

    private func header(vm: SensorPlayViewModel) -> some View {
        @Bindable var bindableVM = vm

        return HStack(spacing: 12) {
            AppIconButton(systemImage: "chevron.left", label: "Back") {
                app.closeSensorTest()
            }
            statusPill(sensor: vm.sensor)
            Spacer()
            AppIconButton(
                systemImage: vm.held ? "play.fill" : "pause.fill",
                label: vm.held ? "Run the scope" : "Hold the scope",
                prominence: vm.held ? .primary : .secondary
            ) { vm.toggleHold() }
            AppIconButton(systemImage: "trash", label: "Clear the hits") { vm.clearHits() }
            Picker("Half", selection: $bindableVM.half) {
                ForEach([KotekanHalf.polos, .sangsih]) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
            Picker("Tempo", selection: $bindableVM.tempo) {
                ForEach(Theme.tempoScales, id: \.self) { Text(Theme.tempoLabel($0)).tag($0) }
            }
            .tint(Theme.gold)
            AppButton(
                title: vm.running ? "Stop" : "Play",
                systemImage: vm.running ? "stop.fill" : "play.fill"
            ) {
                vm.toggleSession(app: app)
            }
        }
    }

    private func statusPill(sensor: GangsaSensor) -> some View {
        let (text, color): (String, Color) = switch sensor.status {
        case .off: (String(localized: "Off"), Theme.stone)
        case .scanning: (String(localized: "Searching for Gangsa-Sensor…"), Theme.gold)
        case .connecting: (String(localized: "Connecting…"), Theme.gold)
        case .connected: (String(localized: "Sensor connected"), Theme.hit)
        case .locked: (String(localized: "Waiting for the PIN"), Theme.gold)
        case let .unavailable(why): (why, Theme.miss)
        }
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(text).font(.sans(12, weight: .semibold)).foregroundStyle(Theme.cream)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.black.opacity(0.35), in: Capsule())
    }

    @ViewBuilder
    private func packetLine(sensor: GangsaSensor) -> some View {
        if sensor.status == .scanning {
            Text(
                sensor.seenDevices.isEmpty
                    ? "scanning · no Bluetooth devices heard yet"
                    : "scanning · heard " + sensor.seenDevices.suffix(12).joined(separator: ", ")
            )
            .font(.sans(11).monospacedDigit())
            .foregroundStyle(Theme.gold)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        packetCounts(sensor: sensor)
    }

    private func packetCounts(sensor: GangsaSensor) -> some View {
        Text(
            "packets · events \(sensor.eventPackets) · levels \(sensor.levelPackets)"
                + (sensor.rejectedPackets > 0 ? " · rejected \(sensor.rejectedPackets)" : "")
        )
        .font(.sans(11).monospacedDigit())
        .foregroundStyle(sensor.rejectedPackets > 0 ? Theme.miss : Theme.cream.opacity(0.5))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(vm: SensorPlayViewModel) -> some View {
        Group {
            if vm.running {
                SensorSessionLine(engine: vm.engine)
            } else if let r = vm.lastResult {
                Text("Last run · \(r.landedNotes) notes landed")
            } else {
                Text(
                    "\(vm.figure.name) on bilah \(vm.keys.lowerBound + 1)–\(vm.keys.upperBound + 1). Press Play, then strike along."
                )
            }
        }
        .font(.sans(13, weight: .semibold))
        .foregroundStyle(Theme.cream.opacity(0.8))
    }
}

private struct SensorSessionLine: View {
    let engine: PlayEngine

    var body: some View {
        if let ms = engine.msUntilFirstNote {
            Text("Count-in · first note in \(Int(ms / 1000) + 1)s")
        } else {
            Text(
                "Cycle \(engine.loopIndex + 1) · \(engine.landedNotes) landed · best \(engine.bestSoFar.map { "\(Int($0 * 100))%" } ?? "—")"
            )
        }
    }
}
