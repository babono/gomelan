//
//  PlayEngine.swift
//  Kotek
//
//  The core loop (PRD §4 Flow C, §5.1). Timing, judgement, overlay state and cue
//  triggering. Driven by tick(now:) from a TimelineView(.animation) so timing is
//  frame-accurate (§13.5).
//
//  ONE session, looping until the player stops it. This used to be four things:
//  a demo role that played the figure at you, a scored mode that ran N cycles
//  and ended, a no-fail practice mode that waited for the right key, and a
//  screen apiece to configure them. A gangsa player's verdict on that flow was
//  that it is too much to get through before you can play a note — so the
//  figure now simply goes around, scoring quietly in the background, and the
//  only decision left inside a session is which half you are taking.
//
//  Nothing here fails or ends on its own. `end()` is called by the screen.
//

import QuartzCore
import SwiftUI

/// One completed pass, accumulated while it runs.
private struct CycleTally {
    var startMs: Double = 0
    var noteCount = 0
    var score = 0
    var onBeat = 0
    var mistakes = 0
}

@Observable
final class PlayEngine {
    typealias Floater = Kotek.Floater
    typealias FloaterLabel = Kotek.FloaterLabel

    /// Rendering outputs
    private(set) var renderStates: [Int: KeyRenderState] = [:]

    private(set) var floaters: [Floater] = []
    private var floaterSeq = 0
    /// Host time of the frame being drawn, so the overlay can age each floater.
    private(set) var renderNow: Double = 0

    /// Milliseconds until the figure's first note, or nil once it has passed.
    ///
    /// The count-in is 16 beats of gong — four seconds at the bundled tempo —
    /// and the 3-2-1 used to be three wall-clock sleeps that ran BEFORE the
    /// engine was even started. So the player counted down to nothing, and then
    /// four more seconds of gong went by before the figure arrived. Two clocks,
    /// neither aware of the other.
    ///
    /// Published so the cue can be derived from the music instead: one clock,
    /// and the "1" lands on the beat before the first stroke at any tempo.
    private(set) var msUntilFirstNote: Double?

    /// 3, 2, 1 — nil outside the last three seconds before the first note.
    var countdownNumber: Int? {
        guard let ms = msUntilFirstNote, ms <= 3000 else { return nil }
        return max(1, Int((ms / 1000).rounded(.up)))
    }

    /// How long a verdict stays up. Short on purpose: it has to be readable in
    /// peripheral vision without ever becoming something to look AT.
    let floaterDuration: Double = 0.9

    /// Whether verdicts are called at all. Off restores the wordless overlay.
    var callsStrokes = true

    /// Whether a stroke that matched NO note announces itself.
    ///
    /// Off, and only because of how often it fires. With `scoresWrongBar` off —
    /// the default — every travelling phantom lands here, so one floater per
    /// phantom buried the verdicts worth reading under the ones that were only
    /// noise. The label stays in `FloaterLabel` and this is the one line that
    /// brings it back, because it remains the right instrument for the next
    /// "notes are vanishing" report; it is simply the wrong thing to leave on
    /// while playing.
    var callsUnmatchedStrokes = false

    /// Strokes this session that found no note to bind to.
    ///
    /// Counted whether or not they are announced, so turning the floater off
    /// hides the noise without discarding what it was measuring. Nothing
    /// displays this yet — it is here so the question "how much is travel
    /// costing me" has an answer that does not require turning the spam back on.
    private(set) var discardedStrikes = 0

    /// Whether a stroke that matches no due note may still take the note that
    /// IS due, and be scored as a wrong bar.
    ///
    /// Off by default, and the asymmetry is the reason. A travelling mallet
    /// crossing a bilah on its way somewhere else is a real sighting in
    /// camera-only mode — vision has no way to know the mallet was passing
    /// rather than landing — and with this on, that phantom BINDS to the note
    /// actually due, marks it judged, and scores it wrong. The correct stroke
    /// then arrives to find nothing open. One phantom costs a note the player
    /// played properly.
    ///
    /// With it off, a genuine wrong bar becomes a miss instead of a wrong-bar:
    /// the player still loses the note, just with less specific feedback. Losing
    /// precision on a stroke you got wrong is a far smaller price than losing a
    /// stroke you got right, so the default follows the cheaper mistake.
    ///
    /// Worth turning ON when the microphone is in the loop, where it costs
    /// nothing: an onset only fires on an actual attack, so there are no
    /// travelling phantoms for it to mis-bind.
    var scoresWrongBar = false
    /// The figure laid out across one PAGE of the score, still. See `scorePage`.
    private(set) var cycleNotes: [CycleNote] = []
    /// Where in the page the music is now, 0…1. The only thing that moves.
    private(set) var playhead: Double = 0
    private(set) var trackMarkers: [TrackMarker] = []
    /// Which page of the score is showing, and how many the pattern has.
    ///
    /// A page is ONE COLOTOMIC CYCLE — 32 beats, gong to gong. Everything that
    /// was ever a kotekan here is 8, 16 or 32 slots and so is a single page,
    /// drawn exactly as it always was. The melodies are not: Gundul-Gundul Pacul
    /// is 128 slots, and a whole song squeezed edge to edge puts its blocks at
    /// the 3pt floor where the shape stops being legible at all.
    ///
    /// Paging rather than scrolling, and rather than shrinking. Scrolling is
    /// what this score used to do and was taken away from it on purpose (see
    /// `NotesRiver`'s header) — a shape that never stays still is never learned.
    /// A page holds the density steady at what Babaru already draws at, and the
    /// turn lands on the gong, so the one moment the score redraws is a moment
    /// you can hear coming.
    ///
    /// The cost is read-ahead: the last strokes of a page have nothing visible
    /// after them. That is survivable here and would not be in a rhythm game —
    /// the score is peripheral, and the guidance you actually play from is the
    /// bilah lighting up under your hands.
    private(set) var scorePage = 0
    private(set) var scorePageCount = 1
    private(set) var currentTimeMs: Double = 0
    /// Time spent playing since the first note fell due, pauses excluded.
    private(set) var practiceSeconds: Double = 0
    /// Whole passes played, judged or not — what a session with no sensor
    /// can still say about itself on the results screen.
    private(set) var passesPlayed = 0
    /// The fastest speed the session reached; the results screen's top tempo.
    private(set) var topTempoScale: Double = 1
    private var lastTickHostTime: Double?
    private(set) var currentBeatIndex: Int = 0
    private(set) var isFinished = false
    private(set) var phase: SessionPhase = .countIn
    /// How many times the figure has come round. It only ever goes up.
    private(set) var loopIndex: Int = 0
    /// The bilah the figure is asking for right now — the nearest unplayed
    /// stroke, when one is within reach. Read by the vision detector, which
    /// lowers its bar for this key and raises it for every other: see
    /// `VisionStrikeDetector`.
    private(set) var dueKey: Int?
    /// Your best eight consecutive passes SO FAR, on the half and speed you are
    /// playing now — the same question the results screen answers, asked live.
    ///
    /// A best rather than a running accuracy, and that is the whole point: a
    /// live average falls on every mistake, which puts a dropping number in
    /// front of somebody in the middle of a figure and gives them something to
    /// watch that is not the instrument. This can only go up. Recomputed once
    /// per pass, never per frame.
    private(set) var bestSoFar: Double?

    /// Live judgement feed (for debug / practice feedback)
    private(set) var lastJudgement: NoteJudgement?
    /// The pass banked last — Learn's Build up reads it to decide whether to
    /// speed up. Voided passes never reach it.
    private(set) var lastClosedCycle: CycleScore?

    /// Learn's Step: the clock stops on each of your notes until it is struck
    /// (`registerStrike`, on the right bar) or let go (`releaseStep`). One
    /// pass, then it runs on and `stepsDone` says so. Set before `start`, on
    /// an engine configured with no count-in and judging off: nothing here is
    /// scored, a note is simply waited for.
    ///
    /// The stop is made by moving the clock's origin, the way a pause is, so
    /// everything downstream — the falling blocks, the cue on the bar — sees
    /// time standing still with the block sitting on its bilah.
    var waitsForEachNote = false
    /// The bar the clock is held on, while it is.
    private(set) var heldKey: Int?
    private(set) var stepsDone = false
    private var stepIndex = 0

    /// The bar the next note in Step is for — while it falls as well as once
    /// the clock is held on it — so the gangsa can mark it (`BilahCue.next`).
    var stepKey: Int? {
        guard waitsForEachNote, !stepsDone, notes.indices.contains(stepIndex) else { return nil }
        return notes[stepIndex].keyIndex
    }

    // Dependencies set before start
    var cue: CuePlayer?
    var onComplete: ((SongResult?) -> Void)?
    /// "Kotekan Telu · Polos" — shown on the results screen.
    var sessionSubtitle = ""

    /// Config
    private var song: Song = ResourceLoader.bundledSongs().first ?? Song(
        id: "",
        title: "",
        difficulty: .beginner,
        bpm: 60,
        requiredKeys: 0,
        durationMs: 0,
        notes: []
    ) {
        didSet {
            kajarSlots = Set(song.kajarBeats ?? [])
            figureColotomic = song.colotomic
                .map { Dictionary(grouping: $0, by: \.slot).mapValues { $0.map(\.instrument) } }
        }
    }

    /// A player's figure's own cycle, by slot (`Song.colotomic`): played as
    /// written, gong and kempur included, in place of the engine's.
    private var figureColotomic: [Int: [ColotomicInstrument]]?

    /// Where in the cycle the figure's own kajar falls. Only what the figure
    /// carries is sounded: a kajar laid under it by the engine was a second,
    /// unwritten pulse.
    private var kajarSlots: Set<Int> = []
    private var cycleBeats = 1
    private var profile: InstrumentProfile?
    private var tempoScale: Double = 1
    /// Whether strokes are scored. See `configure`. Views read it to drop the
    /// score from the screen when a session is guidance only.
    private(set) var judging = true

    // Play-mode state
    private var notes: [Note] = []
    private var judged: [Bool] = []
    /// How each of your notes turned out this loop — colours its trail on the
    /// river. Separate from `judged`, which the example also uses as a "fired".
    private var outcomes: [JudgementResult?] = []
    private var referencedNotes: Set<String> = []
    private var lastBeatIndex = -1

    /// Finished passes and every judgement, kept PER HALF and keyed on the
    /// song's id ("ubitannyendok-polos").
    ///
    /// Accuracy is a claim about one half, so mixing polos passes into a sangsih
    /// score would be meaningless — but simply clearing the history on a switch
    /// sets a trap: peek at the other side for one cycle, come back, and an
    /// otherwise good session reports nothing. Parking each half's history
    /// instead means a switch costs nothing and coming back restores what you
    /// had. `end()` reports the half you finished on.
    ///
    /// Keyed on the song id rather than on a `KotekanHalf` so the engine stays
    /// ignorant of what a half is — it is handed songs, and that is all it needs
    /// to know to keep two ledgers apart. SPEED is part of the key for the same
    /// reason the half is: eight cycles at half tempo and eight at 1.5× are not
    /// the same achievement, and averaging them describes neither.
    private var cyclesByPart: [String: [CycleScore]] = [:]
    private var judgementsByPart: [String: [NoteJudgement]] = [:]
    private var partKey: String {
        "\(song.id)@\(tempoScale)"
    }

    /// The other half's ledger at this speed — only the results graph reads it.
    private var partnerSongID: String?

    /// Notes that landed anywhere this session, either half — the one number
    /// that feeds the gangsa's total, and the only running total worth putting
    /// in front of the player mid-session.
    private(set) var landedNotes = 0
    /// When each bilah last had a strike accepted, so one physical hit reported
    /// by both sensors is only scored once. See `registerStrike`.
    private var lastStrikeAt: [Int: Double] = [:]
    private var tally = CycleTally()
    /// Set when the half changes mid-pass. The pass is then dropped rather than
    /// banked — see `setHalf`.
    private var cycleVoided = false
    /// Your own strokes that have already sounded this pass, so the guide voice
    /// fires once each. Separate from `judged`, which means "scored".
    private var guideFired: [Bool] = []

    // The partner's half: sounded by the app, never judged (§7).
    private var partnerNotes: [Note] = []
    private var partnerFired: [Bool] = []
    /// Damps owed to bilah the guide and the partner have sounded, by the
    /// sounds' clock (`currentTimeMs + audioLeadMs`) they fall due on. Kept apart from the pass:
    /// the last stroke of one pass is damped in the next.
    private var pendingDamps: [(atMs: Double, key: Int, partner: Bool)] = []
    /// The two voices you can silence — see `AppState` for which starts where
    /// and why. Defaults here match: your half on, the partner off.
    ///
    /// Worth knowing when detection is poor: your half is played back through
    /// the speaker on the SAME bilah you are striking, and echo cancellation is
    /// off because it would corrupt the analysis this engine depends on. So the
    /// guide raises the onset detector's threshold and muddies the ear's key
    /// opinion in a way the partner's half — different keys, mostly — does not.
    /// Muting it is the first thing to try before touching anything in Settings.
    ///
    /// The gong is NOT on this list. The colotomic frame is what the cycle is
    /// measured against; silencing it leaves the figure floating free with
    /// nothing to be early or late against, and every judgement this engine
    /// makes becomes meaningless.
    var partnerAudible = false
    var yourVoiceAudible = true
    /// Whether this engine sounds the gong, kempur, kajar and metronome. Off
    /// only for the second engine of one-screen coop: two engines on one clock
    /// would strike every gong twice, a hair apart, and it would ring flanged.
    var colotomicAudible = true
    /// Stereo placement of the two halves, so they read as two players. Coop
    /// sets it per lane, so each player's guide comes from their own side.
    var yourPan: Float = -0.32
    private let partnerPan: Float = 0.32

    /// Transient flash bookkeeping: keyIndex -> (kind, expiry host time)
    /// Key -> when its flash expires, and the judgement it shows.
    private var flashes: [Int: (expiry: Double, result: JudgementResult)] = [:]

    /// Each bar's live flash for the waterfall: seconds since it began and the
    /// judgement — a green glow over the bar for a hit, red for a missed note.
    var keyFlashes: [Int: (age: Double, result: JudgementResult)] {
        flashes.filter { renderNow <= $0.value.expiry }
            .mapValues { (renderNow - ($0.expiry - flashDuration), $0.result) }
    }

    private var startHostTime: Double = 0

    /// Tunables
    /// How far ahead a stroke starts announcing itself, in BEATS.
    ///
    /// Beats rather than milliseconds so it tracks the tempo control: at 0.5×
    /// the ring takes twice as long in wall-clock terms, which is what slowing
    /// a figure down has to mean, and "four pulses out" goes on meaning the
    /// same thing at every speed. Four is about a second at the tempo the
    /// bundled figures are notated at.
    ///
    /// This is the clutter dial as well as the warning time — every stroke
    /// inside it is drawn — but not the SPEED dial. The speed is constant at
    /// any value, which is the whole point of the constant existing.
    private let approachBeats: Double = 4

    /// How many nested rings one bilah may carry.
    ///
    /// Two. One is a countdown; two is a countdown plus "and again straight
    /// after", which is the shape of a kotekan. Three rings on one bar stop
    /// being readable as distinct distances and start being a target.
    private let maxApproachRings = 2
    /// The widest a strike may ever be from a note and still be taken as that
    /// note, and the longest an unplayed note is ever left open. Both are
    /// really `strokeGap(around:)`; this is only the cap for a sparse figure.
    private let maxWindowMs: Double = 500
    /// Long enough for the hit's flare on the line to bloom and fade
    /// (`WaterfallCanvas.drawHit`); it was 0.3 s while the hit was a column.
    let flashDuration: Double = 0.5

    /// The count-in, in beats.
    ///
    /// HALF a colotomic cycle, and the colotomic phase is measured from the end
    /// of it (see `colotomicIndex`) — so the count-in runs kempur → kajar → kajar
    /// and lands the GONG exactly on the first slot of the figure.
    ///
    /// This was wrong before and did not show: 16 beats of count-in with the
    /// pulse counted from zero put the figure's first slot on the kempur, with
    /// the gong landing halfway through a 32-slot figure. Nothing on the old
    /// scrolling river made that visible. On a static cycle the gong rule is
    /// drawn straight through the pattern, and a figure that starts on the wrong
    /// half of the colotomic cycle is immediately, obviously wrong.
    private var introBeats = 16
    /// Silent beats between loops. Zero: the figure repeats forever, so the gong
    /// has to land exactly on the turn of the cycle. Any gap here and the pulse
    /// walks away from the pattern a little more on every pass.
    private var loopGapBeats = 0

    private var introMs: Double = 0
    private var patternMs: Double = 0
    private var patternOriginMs: Double = 0
    /// One page of the score, in ms — `patternMs` for anything that fits in a
    /// single colotomic cycle, a whole-number fraction of it otherwise.
    private var pageMs: Double = 0
    private var lastLoopIndex = -1 // 300ms fades (§13.5)

    /// How far ahead of the picture the app's own sounds — the gong cycle,
    /// your guide, your partner, their damps — are sent: the cue player's
    /// output latency (`CuePlayer.outputLeadMs`). Sent on the note's own
    /// frame, every sound came out after the note had landed, and on
    /// Bluetooth a good fifth of a second after: the player striking with the
    /// picture heard themselves ahead of the app. Zero in Learn's Step, whose
    /// clock stops on each note — a sound sent ahead would go out before the
    /// player had struck the one it is waiting on.
    private var audioLeadMs: Double = 0
    /// The pass the sounds are in, `audioLeadMs` ahead of `loopIndex`, and
    /// where it began. The guide and the partner are fired, and reset, on it.
    private var soundLoop = -1
    private var soundOriginMs: Double = 0
    private var lastSoundBeat = -1

    // MARK: - Lifecycle

    /// `judging` off and `countIn` off is PREVIEW: the kotekan picker runs this
    /// engine to sound a figure and draw it, with nobody at the instrument.
    /// Without the first it would auto-miss every stroke nobody played and
    /// paint the score red; without the second you would wait four seconds of
    /// gong every time you swiped to another figure.
    func configure(
        song: Song,
        partner: Song? = nil,
        profile: InstrumentProfile,
        tempoScale: Double,
        judging: Bool = true,
        countIn: Bool = true
    ) {
        self.judging = judging
        introBeats = countIn ? 16 : 0
        self.song = song
        self.profile = profile
        self.tempoScale = max(0.25, tempoScale)
        topTempoScale = self.tempoScale
        passesPlayed = 0
        cyclesByPart = [:]
        judgementsByPart = [:]
        landedNotes = 0
        lastStrikeAt = [:]
        floaters = []
        discardedStrikes = 0
        tally = CycleTally()
        cycleVoided = false
        referencedNotes = []
        lastBeatIndex = -1
        lastSoundBeat = -1
        soundLoop = -1
        soundOriginMs = 0
        flashes = [:]
        isFinished = false
        renderStates = [:]
        lastLoopIndex = -1
        phase = .countIn
        loopIndex = 0
        bestSoFar = nil
        lastClosedCycle = nil
        stepIndex = 0
        heldKey = nil
        stepsDone = false
        playhead = 0
        // R Reset with it. A figure configured while the last one was on page 4
        // R keeps that page until the first tick, and page 4 of a single-page
        // R kotekan is off the end of the pattern — one frame of empty score
        // R every time you swipe off a melody in the picker.
        scorePage = 0
        currentTimeMs = 0
        loadHalves(song: song, partner: partner)
        recomputeTiming()
    }

    /// Swap which half you are playing WITHOUT stopping the clock.
    ///
    /// The gong keeps going, the cycle count keeps climbing and everything
    /// already scored is kept — you are changing seats, not starting again. The
    /// two halves of a kotekan are the same length at the same tempo, so
    /// `patternMs` and the pattern origin are unaffected and the swap lands
    /// mid-cycle without the pulse shifting under it.
    ///
    /// The pass in progress is written OFF, not half-scored. Its notes belonged
    /// to the other half, and the new half's strokes that are already behind the
    /// playhead auto-miss the instant they load — so banking it would drop a
    /// meaningless near-zero into the graph every time somebody changed sides.
    ///
    /// Everything else about the half you are leaving is parked, not discarded:
    /// see `cyclesByPart`.
    func setHalf(song: Song, partner: Song?) {
        self.song = song
        loadHalves(song: song, partner: partner)
        cycleVoided = true
        recomputeTiming()
        // R The new half's strokes already behind the playhead are passed over,
        // R not judged. `loadHalves` resets them to unjudged, and the next tick
        // R auto-missed every one — the player never had a chance at them, yet
        // R each switch wrote a column of misses into this half's ledger, which
        // R the results graph then marked as that half's worst strokes.
        // R `cycleVoided` only ever kept them out of the pass scores.
        let patternTime = currentTimeMs - patternOriginMs
        for i in notes.indices where patternTime > scaledTime(notes[i]) + strokeGap(around: i) {
            judged[i] = true
        }
        refreshBestSoFar()
    }

    private func loadHalves(song: Song, partner: Song?) {
        notes = song.notes.sorted { $0.timeMs < $1.timeMs }
        judged = Array(repeating: false, count: notes.count)
        outcomes = Array(repeating: nil, count: notes.count)
        guideFired = Array(repeating: false, count: notes.count)
        partnerNotes = (partner?.notes ?? []).sorted { $0.timeMs < $1.timeMs }
        partnerSongID = partner?.id
        partnerFired = Array(repeating: false, count: partnerNotes.count)
        pendingDamps = []
    }

    /// `hostTime` is for engines that must share one clock — the two lanes of
    /// one-screen coop. Two plain `start()`s a line apart would put them a few
    /// microseconds out, harmless now, but every pause and resume would then
    /// have to keep that gap exactly; one stamp keeps it zero by construction.
    func start(at hostTime: Double? = nil) {
        // R Booting the audio engine loads and decodes 13 samples, which took
        // R long enough that the clock had already run on without the cues.
        // R Start the cue player first, then stamp the clock.
        cue?.start()
        refreshAudioLead()
        startHostTime = hostTime ?? CACurrentMediaTime()
    }

    /// Read again at every pass, so headphones put on mid-session are
    /// followed by the next cycle.
    private func refreshAudioLead() {
        audioLeadMs = waitsForEachNote ? 0 : cue?.outputLeadMs ?? 0
    }

    /// Change speed mid-session without the music jumping.
    ///
    /// Everything downstream is derived from `beatMs`, which tempo divides — so
    /// naively assigning it moves the pattern boundaries under a clock that has
    /// not moved. `currentTimeMs` stays put while `patternMs` shrinks, and going
    /// to 1.5× would throw the cycle counter forward by a third of the session
    /// and land the colotomic pulse somewhere unrelated to where the gong just
    /// was.
    ///
    /// So the clock is rebased instead: measure where we are in BEATS, which is
    /// the one position that should survive a tempo change, then move
    /// `startHostTime` so the new beat length puts us at the same beat. The
    /// fractional part carries too, so nothing re-triggers and nothing is
    /// skipped — the next beat simply arrives sooner or later than the last one
    /// did.
    ///
    /// `now` lets coop's two engines rebase on one instant: each reading the
    /// clock for itself would land them microseconds apart, and every later
    /// change would add to the gap.
    ///
    /// `voidsPass` false is for a change made on the turn of a cycle (Learn's
    /// Build up), where the pass just begun is all at the new speed and is
    /// exactly the one whose score decides the next step.
    func setTempoScale(_ scale: Double, now: Double = CACurrentMediaTime(), voidsPass: Bool = true) {
        let next = min(2, max(0.25, scale))
        guard abs(next - tempoScale) > 0.001 else { return }
        let beatsElapsed = currentTimeMs / beatMs
        tempoScale = next
        topTempoScale = max(topTempoScale, next)
        recomputeTiming()
        startHostTime = now - beatsElapsed * beatMs / 1000
        // R The clock too, not only its origin. Left for the next tick, the
        // R screen drew one frame of new-tempo note times against the old
        // R clock — every block somewhere else, then back — and Learn's Build
        // R up, which changes speed from a view update between ticks, blinked
        // R at every step up.
        currentTimeMs = beatsElapsed * beatMs
        if currentTimeMs >= introMs { patternOriginMs = introMs + Double(loopIndex) * patternMs }
        if soundLoop >= 0 { soundOriginMs = introMs + Double(soundLoop) * patternMs }
        // R The pass in progress spans two speeds, so it is not a fair reading of
        // R either. Same reasoning as a mid-pass change of half.
        if voidsPass { cycleVoided = true }
        refreshBestSoFar()
    }

    private var beatMs: Double {
        60000.0 / Double(song.bpm) / tempoScale
    }

    /// Absorb a pause: shift the clock forward by how long the session was
    /// stopped, so the music picks up exactly where it left off instead of
    /// jumping forward to catch up with wall-clock time.
    ///
    /// The pass in progress is voided. The clock was frozen, so nothing
    /// auto-missed while you were away and the pass would otherwise bank as a
    /// clean one with a silence in the middle of it — which is not what
    /// happened. Same reasoning as a mid-pass change of half or of speed.
    func resumeAfterPause(seconds: Double) {
        startHostTime += seconds
        cycleVoided = true
    }

    /// Start or stop scoring mid-session — the waterfall, as its sensors come
    /// and go. Nothing hears your strokes without them, so judging on would
    /// auto-miss every one and paint the lane red.
    ///
    /// The pass in progress is voided either way, and strokes already behind
    /// the playhead are passed over rather than missed — same as `setHalf`.
    func setJudging(_ on: Bool) {
        guard on != judging else { return }
        judging = on
        cycleVoided = true
        let patternTime = currentTimeMs - patternOriginMs
        for i in notes.indices where patternTime > scaledTime(notes[i]) + strokeGap(around: i) {
            judged[i] = true
        }
    }

    /// Stop the session and hand back what was played.
    ///
    /// Only COMPLETED passes are reported. The one in progress when the player
    /// hits stop is discarded: it is a fragment of a figure, it would score as
    /// near-total failure on the notes it never reached, and it would land in
    /// the graph as a cliff at the end of every single session.
    ///
    /// A session that was never judged (no sensor: guidance only) still
    /// reports — passes, time and tempo — with `sensed` false. Whether to file
    /// it is the caller's call: an unjudged result filed as a record and a
    /// PracticeSession would be filing nothing.
    func end() {
        guard !isFinished else { return }
        isFinished = true
        cue?.stop()
        onComplete?(SongResult(
            songTitle: song.title,
            subtitle: sessionSubtitle,
            judgements: judgementsByPart[partKey] ?? [],
            partnerJudgements: partnerSongID.flatMap { judgementsByPart["\($0)@\(tempoScale)"] } ?? [],
            cycles: cyclesByPart[partKey] ?? [],
            strokes: notes,
            cycleMs: song.durationMs,
            landedNotes: landedNotes,
            practiceSeconds: practiceSeconds,
            passes: passesPlayed,
            topTempoScale: topTempoScale,
            sensed: !judgementsByPart.isEmpty
        ))
    }

    private func recomputeTiming() {
        introMs = Double(introBeats) * beatMs
        // R The loop has to be the figure's MUSICAL length (whole gong cycles),
        // R not the end of its last note — the last slots of a kotekan are often
        // R rests, and cutting them made every repeat land early and rush.
        let lastEnd = notes.map { Double($0.timeMs + $0.durationMs) }.max() ?? 0
        patternMs = max(Double(song.durationMs), lastEnd) / tempoScale + Double(loopGapBeats) * beatMs
        if patternMs <= 0 { patternMs = beatMs * 4 }

        // R Pages are counted in BEATS, not in ms: both sides of the division are
        // R tempo-scaled, so the count is the same at 0.5× as at 2× and the score
        // R does not repaginate when somebody moves the speed dial.
        let beats = max(1, Int((patternMs / beatMs).rounded()))
        cycleBeats = beats
        scorePageCount = max(1, (beats + Self.colotomicBeats - 1) / Self.colotomicBeats)
        // R Divided from `patternMs` rather than built up from the beat length, so
        // R the pages always sum to exactly the pattern. A pattern that is not a
        // R whole number of colotomic cycles gets pages slightly wider than a gong
        // R apart, which is the honest way to draw it: the gong genuinely is
        // R walking through that figure.
        pageMs = patternMs / Double(scorePageCount)
    }

    private func scaledTime(_ note: Note) -> Double {
        Double(note.timeMs) / tempoScale
    }

    /// Whether the figure writes a kajar on this beat. Wraps the count-in the
    /// same way, so the lead-in is the tail of a cycle.
    private func isKajar(beat: Int) -> Bool {
        kajarSlots.contains(((beat - introBeats) % cycleBeats + cycleBeats) % cycleBeats)
    }

    /// Where an absolute beat sits in the 32-beat colotomic cycle, counted from
    /// the first slot of the figure rather than from the start of the session.
    /// Negative beats (the count-in) wrap, so the lead-in is the tail of a cycle
    /// rather than a separate thing.
    private func colotomicIndex(forBeat beat: Int) -> Int {
        let fromFigure = beat - introBeats
        let n = Self.colotomicBeats
        return ((fromFigure % n) + n) % n
    }

    /// Beats from one gong to the next. Also the width of a score page, which is
    /// not a coincidence — see `scorePage`. The `case 0` / `case 16` labels that
    /// read this index are gong and kempur, positions inside this cycle.
    static let colotomicBeats = 32

    // MARK: - Waterfall

    /// The strokes of both halves inside a time window around now, for the
    /// waterfall. Built from the same note arrays, clock and loop origin the
    /// judge uses, so a block reaches the bilah at the exact moment the note
    /// is due — the river's page coordinates cannot say that, they wrap.
    ///
    /// Walks every loop the window touches rather than only the current one:
    /// the next pass has to be visible falling in before this one ends, and
    /// the first pass has to fall in during the count-in.
    func fallingNotes(aheadMs: Double, behindMs: Double) -> [FallingNote] {
        guard patternMs > 0 else { return [] }
        let from = currentTimeMs - behindMs
        let to = currentTimeMs + aheadMs
        let firstLoop = max(0, Int(((from - introMs) / patternMs).rounded(.down)))
        let lastLoop = Int(((to - introMs) / patternMs).rounded(.down))
        guard lastLoop >= firstLoop else { return [] }

        var out: [FallingNote] = []
        func add(_ list: [Note], voice: NoteVoice) {
            for loop in firstLoop ... lastLoop {
                let origin = introMs + Double(loop) * patternMs
                for (i, note) in list.enumerated() {
                    let at = origin + scaledTime(note)
                    let duration = Double(note.durationMs) / tempoScale
                    guard at + duration >= from, at <= to else { continue }
                    // The stroke after the last one of a pass is the first one
                    // of the next — the figure goes round without a seam.
                    let next = i + 1 < list.count ? list[i + 1] : list[0]
                    let damps = voice == .yours && (note.damped ?? (next.keyIndex != note.keyIndex))
                    let outcome = voice == .yours && loop == loopIndex && phase == .userTurn
                        && outcomes.indices.contains(i) ? outcomes[i] : nil
                    out.append(FallingNote(
                        id: "\(voice == .yours ? "y" : "p")-\(loop)-\(i)",
                        keyIndex: note.keyIndex,
                        voice: voice,
                        msAhead: at - currentTimeMs,
                        durationMs: duration,
                        outcome: outcome,
                        dampsAfter: damps
                    ))
                }
            }
        }
        add(partnerNotes, voice: .partner)
        add(notes, voice: .yours)
        return out
    }

    /// Beat rules for the same window, counted from the figure's first slot so
    /// the strong rule lands on the kajar.
    func fallingBeats(aheadMs: Double, behindMs: Double) -> [FallingBeat] {
        let first = Int(((currentTimeMs - behindMs) / beatMs).rounded(.up))
        let last = Int(((currentTimeMs + aheadMs) / beatMs).rounded(.down))
        guard last >= first else { return [] }
        return (first ... last).map { b in
            FallingBeat(
                id: b,
                msAhead: Double(b) * beatMs - currentTimeMs,
                strong: isKajar(beat: b)
            )
        }
    }

    /// Where each pass of the figure begins, for the waterfall's cycle rule.
    /// From the same `introMs` / `patternMs` as `fallingNotes`, so the rule
    /// reaches the bilah with the first stroke of its pass and `number` is
    /// the "Cycle N" the counter shows once it lands.
    func fallingCycles(aheadMs: Double, behindMs: Double) -> [FallingCycle] {
        guard patternMs > 0 else { return [] }
        let first = max(0, Int(((currentTimeMs - behindMs - introMs) / patternMs).rounded(.up)))
        let last = Int(((currentTimeMs + aheadMs - introMs) / patternMs).rounded(.down))
        guard last >= first else { return [] }
        return (first ... last).map { loop in
            FallingCycle(
                number: loop + 1,
                msAhead: introMs + Double(loop) * patternMs - currentTimeMs
            )
        }
    }

    /// One beat, in ms at the current tempo — the waterfall's unit of height.
    var beatLengthMs: Double {
        beatMs
    }

    // MARK: - Frame tick

    func tick(now: Double) {
        guard !isFinished else { return }
        // Wall-clock frames, not the song clock: `currentTimeMs` is rebased on
        // every tempo change, so it is musical time, not time spent. Gaps are
        // capped, so a pause (the display link stops) adds nothing, and the
        // count-in is not practice.
        if let last = lastTickHostTime, msUntilFirstNote == nil {
            practiceSeconds += min(now - last, 0.1)
        }
        lastTickHostTime = now
        currentTimeMs = (now - startHostTime) * 1000
        holdOnStep(now: now)
        renderNow = now
        // R Monotonic, so this falls to nil exactly once and never returns — the
        // R cue cannot reappear at the top of a loop.
        let firstNoteAt = introMs + (notes.first.map(scaledTime) ?? 0)
        let untilFirst = currentTimeMs < firstNoteAt ? firstNoteAt - currentTimeMs : nil
        // Only when it changes, like everything observed below: an @Observable
        // property notifies on every assignment, equal or not, and a view
        // reading it was rebuilt sixty times a second.
        if msUntilFirstNote != untilFirst { msUntilFirstNote = untilFirst }
        // R Only assign when something actually expired. `floaters` is observed,
        // R and rewriting an identical array sixty times a second would
        // R invalidate the overlay every frame for nothing.
        if let first = floaters.first, now - first.bornAt > floaterDuration {
            floaters.removeAll { now - $0.bornAt > floaterDuration }
        }

        let beatMs = beatMs

        let previousPhase = phase // R

        // phase and loop bookkeeping
        // Assigned only on a change. Every tick, they notified every reader
        // each frame — `WaterfallPlayView` reads `loopIndex` in its body for
        // its onChange, so the whole play screen was rebuilt every frame, and
        // the turn of a cycle, with its own work on top, dropped frames: the
        // falling notes jumped at every loop.
        if currentTimeMs < introMs {
            if phase != .countIn { phase = .countIn }
            if loopIndex != 0 { loopIndex = 0 }
            if patternOriginMs != introMs { patternOriginMs = introMs }
        } else {
            let sinceIntro = currentTimeMs - introMs
            let idx = Int((sinceIntro / patternMs).rounded(.down))
            if loopIndex != idx { loopIndex = idx }
            let origin = introMs + Double(idx) * patternMs
            if patternOriginMs != origin { patternOriginMs = origin }
            // R The demo and the hand-over used to be two loops of one session,
            // R which meant sitting through the whole figure before playing a
            // R note. They are separate screens now, so the role decides.
            if phase != .userTurn { phase = .userTurn }

            if idx != lastLoopIndex {
                // R Close the pass that just ended BEFORE the arrays are wiped —
                // R this is the one moment its score is final, and the turn of
                // R the cycle is also the only place a running total can be cut
                // R without splitting a note's judgement across two passes.
                if lastLoopIndex >= 0 {
                    closeCycle(index: lastLoopIndex)
                    passesPlayed += 1
                }
                lastLoopIndex = idx
                tally = CycleTally(startMs: patternOriginMs)
                cycleVoided = false
                judged = Array(repeating: false, count: notes.count)
                outcomes = Array(repeating: nil, count: notes.count)
                // Flashes are left to expire on their own. They were wiped
                // here, which cut the last stroke's flare on the line — and
                // the first stroke's, struck a touch early — at every turn
                // of the cycle: a stutter on the loop.
            }
        }
        _ = previousPhase

        var states: [Int: KeyRenderState] = [:]

        for (key, flash) in flashes where now <= flash.expiry && flash.result.isHit {
            var s = states[key] ?? KeyRenderState()
            s.hit = true
            states[key] = s
        }
        flashes = flashes.filter { now <= $0.value.expiry }

        let beatIndex = Int(currentTimeMs / beatMs)
        if currentBeatIndex != max(0, beatIndex) { currentBeatIndex = max(0, beatIndex) }
        if beatIndex != lastBeatIndex, currentTimeMs >= 0 {
            lastBeatIndex = beatIndex
        }

        // The sounds run on their own clock, `audioLeadMs` ahead of the
        // picture — see there.
        let heardMs = currentTimeMs + audioLeadMs
        let heardBeat = Int(heardMs / beatMs)
        if heardBeat != lastSoundBeat, heardMs >= 0 {
            lastSoundBeat = heardBeat
            // R Unconditional — but for coop's second engine, see
            // R `colotomicAudible`. The colotomic frame is what everything else
            // R is measured against — silence it and the figure floats free,
            // R with nothing to be early or late against.
            if colotomicAudible { soundColotomic(beat: heardBeat) }
        }

        let patternTime = currentTimeMs - patternOriginMs

        if phase == .userTurn {
            // R Judge first, so a note retired this frame doesn't also get cued.
            tickPlay(now: now, patternTime: patternTime, states: &states)
            tickUserTurnCue(patternTime: patternTime, beatMs: beatMs, states: &states)
        }

        if heardMs >= introMs {
            let pass = Int(((heardMs - introMs) / patternMs).rounded(.down))
            if pass != soundLoop {
                soundLoop = pass
                soundOriginMs = introMs + Double(pass) * patternMs
                guideFired = Array(repeating: false, count: notes.count)
                partnerFired = Array(repeating: false, count: partnerNotes.count)
                refreshAudioLead()
            }
            let heardPattern = heardMs - soundOriginMs
            // R Your partner sounds under both phases: in the demo you hear the two
            // R halves woven together, and in your turn the other half keeps going
            // R around you, which is the whole point of kotekan.
            tickPartner(patternTime: heardPattern)
            tickGuide(patternTime: heardPattern)
        }
        tickDamps()

        renderStates = states
        dueKey = phase.isUserPlaying ? nearestOpenKey(patternTime: patternTime) : nil
        scorePage = pageMs > 0
            ? min(scorePageCount - 1, max(0, Int(patternTime / pageMs)))
            : 0
        playhead = pageMs > 0
            ? min(1, max(0, (patternTime - Double(scorePage) * pageMs) / pageMs))
            : 0
        rebuildTrack(patternTime: patternTime, beatMs: beatMs)
    }

    /// The kajar the figure wrote, and the gong and kempur of one beat of the
    /// 32-beat cycle.
    ///
    /// No metronome click under them any more. The kajar (kempli) already
    /// keeps the pulse, and a click on top of it was a second, synthetic
    /// beat competing with the real one.
    private func soundColotomic(beat: Int) {
        if let figureColotomic {
            let slot = ((beat - introBeats) % cycleBeats + cycleBeats) % cycleBeats
            for instrument in figureColotomic[slot] ?? [] {
                switch instrument {
                case .gong: cue?.playGong()
                case .kempur: cue?.playKempur()
                case .klentong: cue?.playKlentong()
                case .kajar: cue?.playKajar()
                }
            }
            return
        }
        if isKajar(beat: beat) { cue?.playKajar() }
        switch colotomicIndex(forBeat: beat) {
        case 0: cue?.playGong()
        case 16: cue?.playKempur()
        default: break
        }
    }

    /// Bank the pass that just ended.
    private func closeCycle(index: Int) {
        guard !cycleVoided, tally.noteCount > 0 else { return }
        let cycle = CycleScore(
            index: index,
            startMs: tally.startMs,
            noteCount: tally.noteCount,
            score: tally.score,
            onBeat: tally.onBeat,
            mistakes: tally.mistakes
        )
        cyclesByPart[partKey, default: []].append(cycle)
        lastClosedCycle = cycle
        refreshBestSoFar()
    }

    /// The live best, recomputed from the ledger for whatever half and speed is
    /// current. Called when a pass closes and whenever the ledger changes under
    /// the session — switching sides or speed parks one and picks up another,
    /// and the number in the bar has to follow.
    private func refreshBestSoFar() {
        bestSoFar = SongResult.bestWindow(in: cyclesByPart[partKey] ?? [])?.accuracy
    }

    // BATAS SUCI
    //        func ensure(_ i: Int) -> KeyRenderState { states[i] ?? KeyRenderState() }
    //
    //        // Carry over live flashes.
    //        for (key, entry) in flashes {
    //            if now <= entry.1 {
    //                var s = ensure(key); s.flash = entry.0; states[key] = s
    //            }
    //        }
    //        flashes = flashes.filter { now <= $0.value.1 }
    //
    //        switch mode {
    //        case .play:
    //            tickPlay(now: now, states: &states)
    //        case .practice:
    //            tickPractice(now: now, states: &states)
    //        }
    //
    //        renderStates = states
    //        rebuildApproachTrack()
    //        checkCompletion(now: now)
    //    }

    // R --------------------------------------------------------------------
    // R "Your turn" cue.
    // R
    // R The bilah and the score are both mapped from the same clock, so the rule
    // R is simply: whichever stroke is due, that bilah is lit. The note that has
    // R just arrived holds a solid highlight, then releases in time for the next
    // R note's ring to read (otherwise a 4→4 repeat looks like one long
    // R highlight). Nothing here waits on onset detection — that hold was what
    // R pinned the highlight to one bilah while the figure moved on.
    // R --------------------------------------------------------------------

    /// How much room a stroke has: the distance to whichever neighbour is
    /// closer, wrapping round the turn of the cycle so the first and last
    /// strokes are not treated as if they had all the time in the world.
    ///
    /// This is the one number the whole judgement rests on. It sets how near a
    /// strike has to be to count as that note, how long a note waits before it
    /// is written off, and where the boundaries between perfect, good and late
    /// fall — all three scale together, which is what stops a fast figure being
    /// graded as if it were a slow one, and what makes the tempo control widen
    /// the windows as it slows the music.
    private func strokeGap(around i: Int) -> Double {
        guard notes.count > 1 else { return min(maxWindowMs, beatMs) }
        let t = scaledTime(notes[i])
        var gap = Double.greatestFiniteMagnitude
        if i > 0 { gap = min(gap, t - scaledTime(notes[i - 1])) }
        if i + 1 < notes.count { gap = min(gap, scaledTime(notes[i + 1]) - t) }
        // R The turn of the cycle. The last stroke's next neighbour is the first
        // R stroke of the pass after it, and the first stroke's previous
        // R neighbour is the last of the pass before.
        if i == 0 || i == notes.count - 1 {
            let across = patternMs - scaledTime(notes[notes.count - 1]) + scaledTime(notes[0])
            gap = min(gap, across)
        }
        return min(maxWindowMs, max(60, gap))
    }

    /// The key of the nearest stroke still open, if one is close enough to be
    /// what the player is reaching for. Deliberately looks both ways: a stroke
    /// just gone is as likely to be the one being played as a stroke just
    /// coming, because a strike is reported after it happens.
    private func nearestOpenKey(patternTime: Double) -> Int? {
        var best: Int?
        var bestErr = Double.greatestFiniteMagnitude
        for i in notes.indices where !judged[i] {
            let err = abs(scaledTime(notes[i]) - patternTime)
            if err < bestErr { bestErr = err
                best = i
            }
        }
        guard let best, bestErr <= strokeGap(around: best) else { return nil }
        return notes[best].keyIndex
    }

    /// The note the overlay is showing as due: the latest one whose time has
    /// arrived. `notes` is sorted, so scan forward and keep the last match.
    private func currentNoteIndex(patternTime: Double) -> Int? {
        var current: Int?
        for i in notes.indices {
            guard scaledTime(notes[i]) <= patternTime else { break }
            current = i
        }
        if let current, judged[current] { return nil } // already hit or missed
        return current
    }

    private func tickUserTurnCue(patternTime: Double, beatMs: Double, states: inout [Int: KeyRenderState]) {
        let window = approachBeats * beatMs

        // R EVERY stroke inside the window, not just the next one.
        // R
        // R This used to cue one note at a time over a window equal to the GAP
        // R since the previous stroke, which made the ring's speed a property of
        // R the figure instead of of the clock. On Ubitan Nyendok the gaps
        // R alternate 500 ms and 250 ms, so the ring closed at two different
        // R rates on alternate strokes and its size stopped meaning anything —
        // R which is exactly what it is for.
        // R
        // R Cueing only the next note is what forced that. A window longer than
        // R the gap cannot start on time if the ring is not allowed to exist
        // R until the previous stroke is out of the way: it would appear already
        // R half closed and only travel the remainder. A fixed window needs
        // R every note in it.
        // R
        // R Repetition 1 is the next time round. Without it the cue went dead
        // R for the last 500 ms of every pass — the tail of a kotekan is usually
        // R rests, so there was no "next note" left to point at and the figure
        // R came round with no warning at all.
        var pending: [Int: [Double]] = [:]
        for repetition in 0 ... 1 {
            let origin = Double(repetition) * patternMs
            for i in notes.indices {
                // R Judged means struck or missed, and only ever applies to THIS
                // R pass; the same stroke one repetition ahead is still to come.
                if repetition == 0, judged[i] { continue }
                let until = scaledTime(notes[i]) + origin - patternTime
                guard until > 0, until <= window else { continue }
                pending[notes[i].keyIndex, default: []].append(1 - until / window)
            }
        }

        for (key, progresses) in pending {
            // R Nearest first — highest progress is the one closest to landing.
            // R Anything past the second is dropped rather than drawn small: see
            // R `maxApproachRings`.
            let nearest = Array(progresses.sorted(by: >).prefix(maxApproachRings))
            var s = states[key] ?? KeyRenderState()
            s.approaches = nearest
            // R The bar that fills from the bottom follows the NEAREST stroke
            // R only. There is one of it per bilah and it is a "how soon",
            // R which two strokes cannot both answer.
            s.fill = max(s.fill, nearest.first ?? 0)
            states[key] = s
        }

        // Solid highlight on the note that is due right now.
        if let current = currentNoteIndex(patternTime: patternTime) {
            let dueAt = scaledTime(notes[current])
            let gap = current + 1 < notes.count ? scaledTime(notes[current + 1]) - dueAt : beatMs
            let hold = min(max(gap * 0.55, 90), 400)
            if patternTime < dueAt + hold {
                var s = states[notes[current].keyIndex] ?? KeyRenderState()
                s.strikeNow = true
                s.fill = 1
                states[notes[current].keyIndex] = s
            }
        }
    }

    /// Your own half, played back beside you when you ask for it.
    ///
    /// This is what is left of the demo screen. Watching the figure used to mean
    /// leaving the instrument and going somewhere else to hear it; now it is a
    /// switch you flip mid-practice, the cycle never stops, and you can turn it
    /// off again the moment the shape comes back to you.
    ///
    /// It never touches judgement. The bilah still light from the clock and your
    /// strikes are still scored against it, so playing along with the guide is
    /// scored exactly like playing without it.
    private func tickGuide(patternTime: Double) {
        guard yourVoiceAudible, !notes.isEmpty else { return }
        for i in notes.indices where !guideFired[i] {
            let until = scaledTime(notes[i]) - patternTime
            if until <= 0, until > -60 {
                guideFired[i] = true
                cue?.playKeySample(index: notes[i].keyIndex, pan: yourPan)
                oweDamp(notes, i, partner: false)
            }
        }
    }

    /// The damp the waterfall draws under stroke `i` — `Note.damped`, else
    /// whether the half's next stroke moves to another bilah — owed to the
    /// audio at the end of its ring.
    private func oweDamp(_ list: [Note], _ i: Int, partner: Bool) {
        let note = list[i]
        let next = i + 1 < list.count ? list[i + 1] : list[0]
        guard note.damped ?? (next.keyIndex != note.keyIndex) else { return }
        // On the sounds' clock, as the stroke was.
        let at = soundOriginMs + scaledTime(note) + Double(note.durationMs) / tempoScale
        pendingDamps.append((at, note.keyIndex, partner))
    }

    /// Damps the bilah whose ring has run out. One far ahead of the clock
    /// was owed before a jump back (a restart): dropped, or it would stop a
    /// fresh stroke.
    private func tickDamps() {
        guard !pendingDamps.isEmpty else { return }
        let heardMs = currentTimeMs + audioLeadMs
        pendingDamps.removeAll { $0.atMs - heardMs > patternMs }
        for d in pendingDamps where d.atMs <= heardMs {
            cue?.dampKey(index: d.key, partner: d.partner)
        }
        pendingDamps.removeAll { $0.atMs <= heardMs }
    }

    /// The partner's half — sounded, never judged and never cued on the bilah:
    /// those keys are not yours to strike.
    private func tickPartner(patternTime: Double) {
        guard partnerAudible, !partnerNotes.isEmpty else { return }
        for i in partnerNotes.indices where !partnerFired[i] {
            let until = scaledTime(partnerNotes[i]) - patternTime
            if until <= 0, until > -60 {
                partnerFired[i] = true
                cue?.playKeySample(index: partnerNotes[i].keyIndex, pan: partnerPan, volume: 0.85, partner: true)
                oweDamp(partnerNotes, i, partner: true)
            }
        }
    }

    private func tickPlay(now: Double, patternTime: Double, states: inout [Int: KeyRenderState]) {
        guard judging else { return }
        // Auto-miss notes whose window has fully passed.
        for i in notes.indices where !judged[i] {
            // R Written off when the NEXT stroke is due, not at a flat 200ms.
            // R At 250ms a slot the old constant retired a note before a player
            // R who was merely a little late could reach it — and their strike
            // R then found nothing to bind to and vanished without so much as a
            // R flash. Being missed for being late is fair; being missed and
            // R ignored is not.
            if patternTime > scaledTime(notes[i]) + strokeGap(around: i) {
                judged[i] = true
                outcomes[i] = .miss
                record(.miss, at: notes[i].keyIndex, stroke: i, now: now)
            }
        }
        // Upcoming fills + strike-now, plus reference-tone one beat ahead.
        //        let beatMs = 60000.0 / Double(song.bpm) / tempoScale
        // R The fills now come from tickUserTurnCue, which is locked to the row.
        //
        //        /** BATAS*/
        //        // Metronome on the beat (§5.4).
        //        if metronomeEnabled {
        //            let beatIndex = Int(currentTimeMs / beatMs)
        //            if beatIndex != lastBeatIndex, currentTimeMs >= 0 {
        //                lastBeatIndex = beatIndex
        //                cue?.playClick()
        //            }
        //        }
    }

    // MARK: - Step (Learn)

    /// Keeps the clock on the note being waited for. Before it arrives the
    /// figure falls at tempo, so the gaps between notes still have their
    /// shape; once it is on its bilah, time stops there.
    private func holdOnStep(now: Double) {
        guard waitsForEachNote, !stepsDone, notes.indices.contains(stepIndex) else { return }
        let dueAt = introMs + scaledTime(notes[stepIndex])
        guard currentTimeMs >= dueAt else { return }
        currentTimeMs = dueAt
        startHostTime = now - dueAt / 1000
        heldKey = notes[stepIndex].keyIndex
    }

    /// Lets the held note go, as struck: it lights green on its bar, and
    /// sounds when nothing real did (`sounds` — a tap, not a sensor).
    func releaseStep(now: Double = CACurrentMediaTime(), sounds: Bool = true) {
        guard let key = heldKey else { return }
        heldKey = nil
        judged[stepIndex] = true
        flash(at: key, result: .perfect, now: now)
        if sounds { cue?.playKeySample(index: key, pan: yourPan) }
        stepIndex += 1
        if stepIndex >= notes.count { stepsDone = true }
    }

    // MARK: - Strike handling (from AudioEngineController, main queue)

    func registerStrike(keyIndex: Int, hostTime: Double, confidence: Double) {
        if waitsForEachNote {
            // Only while held, and only the bar it is held on: a stroke on
            // another bar shows red there and the wait goes on.
            guard let heldKey, !isFinished else { return }
            if keyIndex == heldKey {
                releaseStep(now: hostTime, sounds: false)
            } else {
                flash(at: keyIndex, result: .miss, now: hostTime)
            }
            return
        }
        guard judging, !isFinished, phase.isUserPlaying else { return }

        // R The eye and the ear both report now, so one strike can arrive twice.
        // R Dropping the second matters more than it sounds: the note it belongs
        // R to is already judged, so the duplicate goes looking for the nearest
        // R OPEN note and binds to the NEXT one — scoring a stroke the player has
        // R not made yet, and taking the real one's place when it comes.
        // R
        // R Absolute difference, because the two do not agree on when: vision
        // R fires as the mallet arrives over the bar, and audio reconstructs
        // R backwards to the attack, so the later report can carry the earlier
        // R timestamp.
        if let previous = lastStrikeAt[keyIndex],
           abs(hostTime - previous) < refractorySeconds { return }
        lastStrikeAt[keyIndex] = hostTime

        registerPlayStrike(keyIndex: keyIndex, hostTime: hostTime)
    }

    /// How close two reports of one bilah have to be to count as one strike.
    ///
    /// Half a slot, so it scales with the tempo control: the fastest anybody can
    /// legitimately repeat a bar is once a slot, and half of that leaves room
    /// for the eye and the ear to disagree about when without ever swallowing a
    /// real second stroke. At 1x that is 125ms; at 1.5x, 83.
    private var refractorySeconds: Double {
        beatMs * 0.5 / 1000
    }

    /// How much wider than notated the timing grades are. 1.0 is the figure as
    /// written; above that, the same stroke earns a better grade.
    ///
    /// Fixed at `standardLeniency` since the Judging settings went; it was
    /// set from `AppState.judgementLeniency`. It does
    /// NOT widen the window a stroke has to land in to count at all — that stays
    /// the note's own spacing, because a stroke closer to the next note than to
    /// this one is not a generous reading of this one, it is the wrong note.
    var leniency: Double = PlayEngine.standardLeniency
    static let standardLeniency = 1.25

    private func registerPlayStrike(keyIndex: Int, hostTime: Double) {
        let atMs = (hostTime - startHostTime) * 1000 - patternOriginMs
        // R Prefer a note on the BAR ACTUALLY STRUCK, and among those the
        // R EARLIEST still open. Nearest-unjudged-of-any-note was the rule, and
        // R it is what made two consecutive strokes on one bilah disappear.
        // R
        // R Two notes on the same key at 1000 and 1250. A stroke 130ms late for
        // R the first is 120ms EARLY for the second, so nearest bound it to the
        // R second — which went green. The first then auto-missed on its own
        // R deadline, flashing red at a moment the player had already left, and
        // R their real second stroke arrived to find nothing open and was
        // R discarded in silence. One note graded, one missed unseen, one stroke
        // R thrown away. Reported as "notes vanish without going green", which is
        // R exactly what it looks like from the stand.
        // R
        // R Neither half of the rule works alone. Key-preference cannot separate
        // R two notes that are the SAME key; earliest-first alone breaks the
        // R skipped-note case, binding a stroke on the bar now due to the bar
        // R just abandoned. Together they handle both, and the any-key fallback
        // R below is what keeps a genuine wrong-bar stroke reportable as one.
        // R
        // R The window is still that note's own spacing, so a dense figure stays
        // R tight and a sparse one forgiving.
        var target: Int?
        for i in notes.indices where !judged[i] && notes[i].keyIndex == keyIndex {
            guard abs(scaledTime(notes[i]) - atMs) <= strokeGap(around: i) else { continue }
            // R `notes` is sorted by time, so the first in range IS the earliest.
            target = i
            break
        }

        // R The any-key fallback, and the whole of what `scoresWrongBar` gates.
        // R Note what it does when it fires: it binds a stroke to a note on a
        // R DIFFERENT bilah and marks that note judged. That is the right reading
        // R when the ear triggered — a sound happened, and it was the wrong bar —
        // R and the wrong one when the camera is triggering itself, where the
        // R sighting may be a mallet in transit over a bar it never struck.
        if target == nil, scoresWrongBar {
            var bestErr = Double.greatestFiniteMagnitude
            for i in notes.indices where !judged[i] {
                let err = abs(scaledTime(notes[i]) - atMs)
                if err < bestErr { bestErr = err
                    target = i
                }
            }
            if let t = target, bestErr > strokeGap(around: t) { target = nil }
        }
        guard let i = target else {
            // R The stroke that used to disappear. It is not a miss — no note is
            // R docked and nothing is tallied — but the player made it, so it is
            // R counted either way, and announced only when asked for.
            discardedStrikes += 1
            if callsUnmatchedStrokes { call(.unmatched, at: keyIndex, now: hostTime) }
            return
        }

        judged[i] = true
        let err = scaledTime(notes[i]) - atMs
        if notes[i].keyIndex == keyIndex {
            let result = JudgementResult.from(
                timingErrorMs: err,
                strokeGapMs: strokeGap(around: i),
                leniency: leniency
            )
            outcomes[i] = result
            record(result, at: keyIndex, stroke: i, now: hostTime, timingErrorMs: err)
        } else {
            // Correct timing, wrong key: no verdict on the bar (see `record`).
            outcomes[i] = .wrongKey
            record(.wrongKey, at: keyIndex, stroke: i, now: hostTime, timingErrorMs: err)
        }
    }

    // MARK: - The river (§13.5)

    /// Builds one frame of the score: the figure laid out across one PAGE, and
    /// the colotomic pulse that falls inside it.
    ///
    /// Nothing here moves. Positions are `time / pageMs`, fixed for as long as
    /// the page is showing, so the shape on screen is the shape you are learning
    /// — `playhead` is the only value that changes, and NotesRiver sweeps a line
    /// with it. On everything that fits in one colotomic cycle the page IS the
    /// pattern and this is what it always was; on a longer melody the shape is
    /// replaced at the gong. See `scorePage`.
    ///
    /// The pulse markers ARE rebuilt every frame, and have to be: the colotomic
    /// cycle is 32 beats while a figure may be 8, 16 or 32 slots long, so a
    /// short figure goes round several times per gong and the gong lands on a
    /// different pass each time. Placing them from the absolute beat index is
    /// what keeps that honest — on Ubitan Nyendok the gong dot correctly shows
    /// up on one pass in four rather than on every one.
    private func rebuildTrack(patternTime: Double, beatMs: Double) {
        guard patternMs > 0 else { trackMarkers = []
            cycleNotes = []
            return
        }

        // R Everything below is measured from the ORIGIN OF THE PAGE, not of the
        // R pattern. On a single-page figure the two are the same value.
        let pageStartMs = Double(scorePage) * pageMs
        let pageOriginMs = patternOriginMs + pageStartMs

        var marks: [TrackMarker] = []
        let firstBeat = Int((pageOriginMs / beatMs).rounded(.down))
        let lastBeat = Int(((pageOriginMs + pageMs) / beatMs).rounded(.up))
        if lastBeat >= firstBeat {
            for b in firstBeat ... lastBeat {
                let x = (Double(b) * beatMs - pageOriginMs) / pageMs
                guard x >= 0, x < 1 else { continue }
                marks.append(TrackMarker(id: b * 10 + 1, kind: isKajar(beat: b) ? .kajar : .beat, xFraction: x))
                switch colotomicIndex(forBeat: b) {
                case 0: marks.append(TrackMarker(id: b * 10 + 2, kind: .gong, xFraction: x))
                case 16: marks.append(TrackMarker(id: b * 10 + 2, kind: .kempur, xFraction: x))
                default: break
                }
            }
        }
        trackMarkers = marks

        // The figure appears once the gong has established the cycle.
        guard phase != .countIn else { cycleNotes = []
            return
        }

        /// The stroke, not its ring: a note lasts until it is damped now
        /// (`Kotekan.makeSong`), which across a rest is several slots, and
        /// the river draws where each bilah is struck.
        func width(_ note: Note) -> Double {
            min(0.25, min(Double(note.durationMs) / tempoScale, beatMs * 0.9) / pageMs)
        }

        /// Where a note sits on this page, or nil if it belongs to another one.
        func x(_ note: Note) -> Double? {
            let t = scaledTime(note) - pageStartMs
            guard t >= 0, t < pageMs else { return nil }
            return t / pageMs
        }

        let yourHits = Set(notes.map(\.id))

        let current = currentNoteIndex(patternTime: patternTime)
        // R Which of your strokes the other half doubles. Keyed on the note's own
        // R id, which is already "key-time", so this is the exact coincidence and
        // R not a near one.
        let partnerHits = Set(partnerNotes.map(\.id))

        var out: [CycleNote] = []
        out.reserveCapacity(notes.count + partnerNotes.count)

        for i in notes.indices {
            guard let x = x(notes[i]) else { continue }
            out.append(CycleNote(
                id: "y-\(notes[i].id)",
                keyIndex: notes[i].keyIndex,
                voice: .yours,
                x: x,
                width: width(notes[i]),
                outcome: outcomes[i],
                isCurrent: i == current,
                isUnison: partnerHits.contains(notes[i].id)
            ))
        }
        for i in partnerNotes.indices {
            // R The doubled ones are already drawn, split, by the loop above.
            guard !yourHits.contains(partnerNotes[i].id) else { continue }
            guard let x = x(partnerNotes[i]) else { continue }
            out.append(CycleNote(
                id: "p-\(partnerNotes[i].id)",
                keyIndex: partnerNotes[i].keyIndex,
                voice: .partner,
                x: x,
                width: width(partnerNotes[i])
            ))
        }
        cycleNotes = out
    }

    // MARK: - Helpers

    private func record(
        _ result: JudgementResult,
        at key: Int,
        stroke: Int,
        now: Double,
        timingErrorMs: Double = 0,
        storeResult: Bool = true
    ) {
        let judgement = NoteJudgement(keyIndex: key, stroke: stroke, result: result, timingErrorMs: timingErrorMs)
        if storeResult {
            judgementsByPart[partKey, default: []].append(judgement)
            // R `isHit`, not `onBeat`: the total counts how much of this gangsa
            // R you have actually played, and a stroke that found the right bar
            // R late is playing. Accuracy already docks it — see `score`.
            if result.isHit { landedNotes += 1 }
            // R The pass in progress, tallied as it goes. Banked at the turn of
            // R the cycle by `closeCycle` — see there for why only whole passes
            // R reach the graph.
            tally.noteCount += 1
            tally.score += result.score
            if result.onBeat { tally.onBeat += 1 }
            if result == .miss || result == .wrongKey { tally.mistakes += 1 }
        }
        lastJudgement = judgement
        call(FloaterLabel.from(result, timingErrorMs: timingErrorMs), at: key, now: now)

        // R A hit glows green in its lane on the waterfall and a missed note
        // R glows red over the bar it was due on (`WaterfallCanvas`). The
        // R camera overlay still lights HITS only (`KeyRenderState.hit`):
        // R painting red onto a real bilah in the feed hid the bar you were
        // R trying to read. The falling notes used to turn green or grey
        // R instead, but the eye is at the bar at the moment of the stroke,
        // R not on the block that has already landed. Recolouring the drawn
        // R bar itself was tried too, and hid the damp cue — see there.
        // R
        // R A wrong bar gets no verdict colour: it briefly went red too, and
        // R a red bar under the mallet read as "that bar is broken" rather
        // R than "the note was elsewhere". The sensor's struck look is all it
        // R gets; the floater carries the rest.
        // R
        // R No beep for a hit or a miss any more (880 and 180 Hz tones): the
        // R real bilah already answers every stroke, and a tone on top of each
        // R one was a tit-tit over the music players asked to be rid of.
        if result != .wrongKey { flash(at: key, result: result, now: now) }
    }

    private func call(_ label: FloaterLabel, at key: Int, now: Double) {
        guard callsStrokes else { return }
        floaterSeq += 1
        floaters.append(Floater(id: floaterSeq, keyIndex: key, label: label, bornAt: now))
        // R A ceiling, because a detector misbehaving is exactly when these
        // R arrive fastest and exactly when the overlay must stay legible.
        if floaters.count > 6 { floaters.removeFirst(floaters.count - 6) }
    }

    private func flash(at key: Int, result: JudgementResult, now: Double) {
        flashes[key] = (now + flashDuration, result)
    }
}
