//
//  SensorPlayViewModel.swift
//  Kotek
//
//  ViewModel coordinating the piezo sensor test session.
//  Coordinates GangsaSensor BLE events, PlayEngine score simulation,
//  CADisplayLink frame ticks, and CuePlayer audio cues.
//

import FactoryKit
import Foundation
import Observation
import QuartzCore
import SwiftUI

@Observable
@MainActor
final class SensorPlayViewModel {
    // MARK: - Dependencies

    let cue: CuePlayer
    let sensor: GangsaSensor
    let engine: PlayEngine
    private let displayLink: DisplayLink

    // MARK: - State

    var half: KotekanHalf = .polos
    // Half speed by default: 250 ms a slot is a lot to ask while watching
    // whether a breadboard is keeping up.
    var tempo: Double = 0.5
    var running: Bool = false
    var lastResult: SongResult?
    /// Every input's level over the last seconds, hits marked — see `SensorScope`.
    let scope = SensorScope()
    /// Mirrors `scope.isHeld` for the Hold button; the scope itself is not observed.
    private(set) var held = false

    let figure: Kotekan
    var keys: ClosedRange<Int> {
        figure.voicedKeyRange
    }

    // MARK: - Initialization

    init(
        cue: CuePlayer = Container.shared.cueService(),
        sensor: GangsaSensor? = nil,
        engine: PlayEngine? = nil,
        displayLink: DisplayLink? = nil
    ) {
        self.cue = cue
        self.sensor = sensor ?? Container.shared.sensorService()
        self.engine = engine ?? PlayEngine()
        self.displayLink = displayLink ?? DisplayLink()
        figure = Kotekan.bundled.first { $0.id == "ubitannyendok" }!
    }

    /// Ubitan Nyendok's three bilah, on inputs 1–3 — this screen predates the
    /// per-gangsa key map and keeps its fixed wiring on purpose.
    static let bars = 3

    func key(forBar bar: Int) -> Int {
        keys.lowerBound + bar
    }

    // MARK: - Lifecycle

    func onAppear() {
        sensor.onLevels = { [weak self] levels in self?.scope.append(levels) }
        sensor.onHit = { [weak self] hit in
            guard let self else { return }
            scope.mark(hit)
            // The session's figure is on the first three inputs only.
            guard running, hit.input < Self.bars else { return }
            engine.registerStrike(
                keyIndex: key(forBar: hit.input),
                hostTime: hit.hostTime,
                confidence: 1
            )
        }
        sensor.use(.any)
    }

    func onDisappear() {
        stopSession()
        sensor.onHit = nil
        sensor.onLevels = nil
        // Not `use(.none)`: RootView hands the controller back to the active
        // gangsa as this screen goes, and may already have.
    }

    // MARK: - Actions

    func updateHalf(_ newHalf: KotekanHalf) {
        half = newHalf
        guard running else { return }
        engine.setHalf(
            song: figure.makeSong(half: newHalf, cycles: 1),
            partner: figure.makeSong(half: newHalf.other, cycles: 1)
        )
    }

    func updateTempo(_ newTempo: Double) {
        tempo = newTempo
        if running {
            engine.setTempoScale(newTempo)
        }
    }

    func toggleSession(app: AppState) {
        if running {
            stopSession()
        } else {
            startSession(app: app)
        }
    }

    func clearHits() {
        sensor.clearHits()
        scope.clear()
    }

    func toggleHold() {
        scope.toggleHold()
        held = scope.isHeld
    }

    func startSession(app: AppState) {
        engine.cue = cue
        engine.callsStrokes = true
        // Partner on: you are playing one half of an interlocking figure, and
        // without the other half there is nothing to lock into.
        engine.partnerAudible = true
        engine.yourVoiceAudible = true
        engine.sessionSubtitle = "Sensor demo"
        // Results stay on this screen. Going through `app.finish` would file a
        // record against the real kotekan for a session played on a breadboard.
        engine.onComplete = { [weak self] result in
            Task { @MainActor in
                self?.lastResult = result
            }
        }
        engine.configure(
            song: figure.makeSong(half: half, cycles: 1),
            partner: figure.makeSong(half: half.other, cycles: 1),
            profile: app.profile,
            tempoScale: tempo
        )
        engine.start()
        displayLink.onFrame = { [weak self] now in
            self?.engine.tick(now: now)
        }
        displayLink.start()
        running = true
    }

    func stopSession() {
        guard running else { return }
        running = false
        displayLink.stop()
        engine.end()
        cue.stop()
    }
}
