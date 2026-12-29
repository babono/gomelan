//
//  CoopPlayViewModel.swift
//  Kotek
//
//  Two players, one screen: one `PlayEngine` per player on one display link
//  and one start time, so the halves cannot drift apart (§6.6.3). The first
//  engine sounds the gong; the second is silent under it.
//
//  ponytail: play-along only. Nothing is judged and nothing is filed — the
//  sensors are not wired in yet. When they are, each engine takes its own
//  gangsa's strikes and `judging` goes on; the clock already is the shared one
//  judging would need.
//

import FactoryKit
import Foundation
import Observation
import QuartzCore
import SwiftUI

@Observable
@MainActor
final class CoopPlayViewModel {
    struct Lane: Identifiable {
        let id: Int
        /// A var for "switch", which swaps the two players' halves.
        var player: CoopPlayer
        let profile: InstrumentProfile
        let engine = PlayEngine()

        var keyCount: Int {
            max(1, profile.keys.count)
        }
    }

    let app: AppState
    let cue: CuePlayer
    let kotekan: Kotekan?
    /// In seat order, left to right.
    private(set) var lanes: [Lane]
    private let displayLink = DisplayLink()

    var paused = false
    /// 3, 2, 1 between Resume and the clock running again, as in solo — two
    /// players need their hands back over the bilah too. Nil otherwise.
    private(set) var resumeCount: Int?
    private var resumeTask: Task<Void, Never>?
    private var pauseStartedAt: Double = 0

    /// Learn's Watch runs this too: both halves on this gangsa, unnamed,
    /// polos on the left, each sounding its own half.
    private let watching: Bool
    private var live = false

    /// Voice commands, as in solo and on the same switch (`voiceCommands`):
    /// in coop both players' hands are on the panggul. Not in Learn's Watch,
    /// which nobody plays along to.
    let voice = VoiceCommandListener()
    var voiceOn: Bool = Defaults.bool("voiceCommands", false) {
        didSet {
            Defaults.set("voiceCommands", voiceOn)
            if voiceOn { voice.start() } else { voice.stop() }
        }
    }

    /// What was heard and done, for a moment over the stage — see
    /// `WaterfallPlayViewModel.voiceCaption`.
    private(set) var voiceCaption: String?
    private var captionTask: Task<Void, Never>?

    init(app: AppState, cue: CuePlayer = Container.shared.cueService(), watching: Bool = false) {
        self.app = app
        self.cue = cue
        self.watching = watching
        kotekan = app.selectedKotekan
        let players = watching
            ? [KotekanHalf.polos, .sangsih].map { CoopPlayer(name: "", instrumentID: app.profile.id, half: $0) }
            : (app.coop ?? CoopSetup(playerName: app.playerName, instrumentID: app.profile.id)).players
        lanes = players.enumerated().map { i, player in
            Lane(id: i, player: player, profile: app.coopProfile(player))
        }
    }

    var voicedKeys: ClosedRange<Int> {
        kotekan?.voicedKeyRange ?? 0 ... 0
    }

    /// The first lane's engine — the one with the gong — speaks for both.
    var clock: PlayEngine {
        lanes[0].engine
    }

    // MARK: - Lifecycle

    func setup() {
        guard kotekan != nil else { return }
        live = true
        configureLanes()

        // One stamp for both — see `PlayEngine.start(at:)`. The cue player
        // goes up first, as `start()` does, so its boot is not on the clock.
        cue.start()
        let now = CACurrentMediaTime()
        for lane in lanes {
            lane.engine.start(at: now)
        }
        displayLink.onFrame = { [weak self] now in
            guard let self else { return }
            for lane in lanes {
                lane.engine.tick(now: now)
            }
        }
        displayLink.start()
        if !watching {
            voice.onCommand = { [weak self] in self?.heard($0) }
            if voiceOn { voice.start() }
        }
    }

    private func configureLanes() {
        guard let kotekan else { return }
        // Watching, nobody plays along, so the halves are heard.
        let guideVoices = watching || (app.coop?.guideVoices ?? false)
        for lane in lanes {
            let engine = lane.engine
            engine.cue = cue
            engine.colotomicAudible = lane.id == 0
            engine.partnerAudible = false
            engine.yourVoiceAudible = guideVoices
            // Polos from the left of the stereo field, sangsih from the right,
            // whoever sits where — the halves read as two players by ear too.
            engine.yourPan = Self.pan(lane.player.half)
            // No partner half in either lane: the partner is the other lane,
            // drawn in full beside it, not a ghost inside this one.
            engine.configure(
                song: kotekan.makeSong(half: lane.player.half, cycles: 1),
                profile: lane.profile,
                // Watching is the figure as written; coop plays at the pair's speed.
                tempoScale: watching ? 1 : app.tempoScale,
                judging: false
            )
        }
    }

    private static func pan(_ half: KotekanHalf) -> Float {
        half == .polos ? -0.32 : 0.32
    }

    func teardown() {
        // Once: Watch tears down before moving on, then again on disappear,
        // and a late `cue.stop()` would silence the next step's session.
        guard live else { return }
        live = false
        resumeTask?.cancel()
        displayLink.stop()
        voice.onCommand = nil
        voice.stop()
        captionTask?.cancel()
        cue.stop()
    }

    // MARK: - Controls

    /// A tap, unless the opening count-in is running — see
    /// `WaterfallPlayViewModel.tapped`.
    func tapped() {
        if clock.msUntilFirstNote == nil { pause() }
    }

    func pause() {
        guard !paused else { return }
        paused = true
        pauseStartedAt = CACurrentMediaTime()
        displayLink.stop()
        cue.stopKeySamples()
    }

    /// Count 3, 2, 1, then run. Still paused while it counts, so the clock is
    /// shifted past the countdown too — see `WaterfallPlayViewModel.resume`.
    func resume() {
        guard paused, resumeCount == nil else { return }
        resumeTask = Task { [weak self] in
            for n in [3, 2, 1] {
                self?.resumeCount = n
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            self?.finishResume()
        }
    }

    private func finishResume() {
        resumeCount = nil
        guard paused else { return }
        let seconds = CACurrentMediaTime() - pauseStartedAt
        for lane in lanes {
            lane.engine.resumeAfterPause(seconds: seconds)
        }
        displayLink.start()
        paused = false
    }

    /// Backgrounded mid-count: stay paused, and ask for Resume again.
    private func cancelResume() {
        resumeTask?.cancel()
        resumeTask = nil
        resumeCount = nil
    }

    /// Both lanes at once, on one instant — see `PlayEngine.setTempoScale`.
    /// Tempo is set while paused now, so anchored at the pause, as in solo:
    /// anchored to now, the resume added the whole pause on top.
    func tempoChanged(_ scale: Double) {
        let now = paused ? pauseStartedAt : CACurrentMediaTime()
        for lane in lanes {
            lane.engine.setTempoScale(scale, now: now)
        }
    }

    var guideVoices: Bool {
        app.coop?.guideVoices ?? false
    }

    func setGuideVoices(_ on: Bool) {
        app.coop?.guideVoices = on
        for lane in lanes {
            lane.engine.yourVoiceAudible = on
        }
        if !on { cue.stopKeySamples() }
    }

    func leave() {
        cancelResume()
        teardown()
        app.leaveCoop()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        guard phase != .active else { return }
        cancelResume()
        pause()
    }

    /// From the top, both lanes on one stamp, as `setup` starts them.
    func restart() {
        guard live else { return }
        cancelResume()
        paused = false
        cue.stopKeySamples()
        configureLanes()
        let now = CACurrentMediaTime()
        for lane in lanes {
            lane.engine.start(at: now)
        }
        displayLink.start()
    }

    /// The two players trade halves without the clock stopping, as a change
    /// of half does in solo (`PlayEngine.setHalf`). The setup keeps it, so
    /// the next session starts as they left this one.
    func swapHalves() {
        guard let kotekan else { return }
        for i in lanes.indices {
            let half = lanes[i].player.half.other
            lanes[i].player.half = half
            lanes[i].engine.yourPan = Self.pan(half)
            lanes[i].engine.setHalf(song: kotekan.makeSong(half: half, cycles: 1), partner: nil)
        }
        app.coop?.swapHalves()
    }

    // MARK: - Voice

    /// Solo's commands, less the ones that name one player's half: "polos"
    /// said to two players is nobody's in particular. "Switch" swaps both.
    private func heard(_ command: VoiceCommand) {
        guard live else { return }
        switch command {
        case .slower, .faster, .normalSpeed:
            let scales = Theme.tempoScales
            let i = scales.firstIndex(of: app.tempoScale) ?? scales.firstIndex(of: 1) ?? 0
            let next = switch command {
            case .slower: scales[max(0, i - 1)]
            case .faster: scales[min(scales.count - 1, i + 1)]
            default: 1.0
            }
            app.tempoScale = next
            say(command, Theme.tempoLabel(next))
        case .switchHalf:
            swapHalves()
            say(command, nil)
        case .pause:
            guard !paused, clock.msUntilFirstNote == nil else { return }
            pause()
            say(command, nil)
        case .resume:
            guard paused, resumeCount == nil else { return }
            resume()
            say(command, nil)
        case .restart:
            restart()
            say(command, nil)
        case .end:
            say(command, nil)
            leave()
        case .half, .next:
            return
        }
    }

    private func say(_ command: VoiceCommand, _ detail: String?) {
        voiceCaption = ["“\(command.title)”", detail].compactMap(\.self).joined(separator: " · ")
        captionTask?.cancel()
        captionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.voiceCaption = nil
        }
    }
}
