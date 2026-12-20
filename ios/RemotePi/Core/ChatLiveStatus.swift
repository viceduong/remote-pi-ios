import Foundation
import Combine

/// Smoothed output-tokens/second estimator fed from pi's cumulative
/// `message_update.usage`. Pure value type (timestamps are injected) so it is
/// unit-testable and never touches the clock on its own.
///
/// pi's usage is CUMULATIVE, so the rate is the output-token delta between two
/// usage frames over the wall-clock gap between them, smoothed with an EMA.
/// Frames closer together than `minInterval` are accumulated (the baseline is
/// not advanced) rather than dividing a tiny delta by a tiny interval. A
/// drop in the counter means a new turn / reset: the meter reseeds and emits
/// nothing until the next real sample.
struct TokenRateMeter {
    /// EMA weight on the newest sample (0…1): higher = more responsive.
    private let alpha: Double
    /// Minimum wall-clock gap between samples that actually update the rate.
    private let minInterval: TimeInterval

    private var lastOutput: Int?
    private var lastTime: Date?
    private var ema: Double?
    /// True once this meter has produced at least one rate since the last
    /// reset — lets a caller prefer one meter over another.
    private(set) var hasEmitted = false

    /// Defaults favour a calm readout: samples span ≥0.4s (providers flush
    /// usage in bursts) and each moves the average only 30% of the way.
    init(alpha: Double = 0.3, minInterval: TimeInterval = 0.4) {
        self.alpha = alpha
        self.minInterval = minInterval
    }

    /// Per-turn reset (new turn started or went idle).
    mutating func reset() {
        lastOutput = nil
        lastTime = nil
        ema = nil
        hasEmitted = false
    }

    /// Feed a cumulative output-token count observed at `now`. Returns the
    /// smoothed rate in tokens/sec once there is enough data, else nil.
    @discardableResult
    mutating func record(outputTokens: Int, at now: Date) -> Double? {
        guard let prevOut = lastOutput, let prevTime = lastTime else {
            lastOutput = outputTokens
            lastTime = now
            return ema
        }
        let delta = outputTokens - prevOut
        if delta < 0 {
            // Cumulative counter went backwards → new turn: reseed cleanly.
            lastOutput = outputTokens
            lastTime = now
            ema = nil
            return nil
        }
        let dt = now.timeIntervalSince(prevTime)
        // Too soon, or no new tokens yet: keep accumulating against the same
        // baseline so the next sample spans a meaningful interval.
        guard dt >= minInterval, delta > 0 else { return ema }
        lastOutput = outputTokens
        lastTime = now
        let instant = Double(delta) / dt
        ema = ema.map { alpha * instant + (1 - alpha) * $0 } ?? instant
        hasEmitted = true
        return ema
    }
}

/// Small, high-frequency status object observed ONLY by the status banner,
/// stats strip and toolbar control — so per-token status/usage changes never
/// invalidate the chat screen or the transcript.
///
/// Every published value is equality-gated: assigning an unchanged value
/// emits nothing.
@MainActor
final class ChatLiveStatus: ObservableObject {
    @Published private(set) var isBusy = false
    @Published private(set) var workingText: String?
    @Published private(set) var stats: SessionStats?
    @Published private(set) var hasUsage = false
    /// Contract v2 `agent_status.owner == "tui"` (host terminal owns it).
    @Published private(set) var hostOwned = false
    /// Kind of the displayed activity (banner icon); nil = spinner only.
    @Published private(set) var activityKind: AgentActivity.Kind?
    /// Tool name of the displayed `toolcall`/`tool` activity (contract §7),
    /// e.g. "bash" — drives the §16 "Background" button.
    @Published private(set) var activityTool: String?
    /// Local time the displayed activity started (elapsed counter origin).
    /// Changes only on kind/tool transitions — not every second.
    @Published private(set) var activitySince: Date?
    /// Live output throughput (whole tokens/sec), shown in the stats strip
    /// only while the model streams output (`isStreamingOutput`) and nonzero. Updated from usage frames, not from
    /// SwiftUI re-renders, and equality-gated on the displayed integer so the
    /// strip re-renders only when the number actually changes.
    @Published private(set) var tokensPerSecond: Int?

    /// Latest cumulative provider usage. Deliberately NOT published — nothing
    /// renders the per-token value, only its presence (`hasUsage`).
    private(set) var liveUsage: SessionUsage?
    private(set) var state = AgentStatusState()
    // Two independent meters so the two cumulative series never collide: a
    // provider that streams `usage.output` (small) and the char estimate
    // (output length / 4, large) would otherwise feed one meter alternating
    // up/down, read as a counter reset every frame, and emit nothing — which
    // is exactly what a reasoning model that sends usage DURING thinking did.
    private var usageMeter = TokenRateMeter()
    private var charMeter = TokenRateMeter()

    /// Fires on every busy → idle transition (used to refresh stats).
    var onBecameIdle: (@MainActor () -> Void)?

    func apply(_ event: AgentStatusState.Event) {
        let wasBusy = state.isBusy
        state.apply(event)
        // Reset the meters only on a busy edge (new turn / turn finished). A
        // reasoning turn chops its output into many short thinking bursts
        // separated by tool runs; resetting on every streaming on/off edge
        // reseeded the meter before a burst ever spanned the minimum interval,
        // so it never emitted a rate (nemochonk: 300+ thinking deltas, 20+
        // tool calls, zero t/s). The meter is cumulative + EMA-smoothed, so a
        // gap during a tool run is absorbed by the next sample rather than
        // dividing by the whole tool duration.
        if wasBusy != state.isBusy {
            usageMeter.reset()
            charMeter.reset()
            setTokensPerSecond(nil)
        }
        publish()
        if wasBusy && !state.isBusy { onBecameIdle?() }
    }

    /// The model is producing tokens right now (thinking, writing text or
    /// streaming tool-call arguments) — the only time tok/s is meaningful.
    /// A confirmed busy turn is required: the optimistic "Waiting…" state
    /// never shows a rate.
    var isStreamingOutput: Bool {
        guard state.busy else { return false }
        switch state.displayActivity?.kind {
        case .thinking?, .writing?, .toolcall?:
            return true
        case .waiting?, .tool?, .compacting?, .retrying?, .question?, nil:
            return false
        }
    }

    /// Clear an optimistic "Waiting…" nobody confirmed. Returns true if it fired.
    @discardableResult
    func expireOptimistic(olderThan seconds: TimeInterval) -> Bool {
        let wasBusy = state.isBusy
        guard state.expireOptimistic(olderThan: seconds) else { return false }
        publish()
        if wasBusy && !state.isBusy { onBecameIdle?() }
        return true
    }

    /// `now` is injectable for tests; production callers use the default.
    func setUsage(_ usage: SessionUsage, at now: Date = Date()) {
        liveUsage = usage
        if !hasUsage { hasUsage = true }
        // Only track throughput while output is streaming; an idle usage
        // frame (e.g. the final total) or one during a tool run must not
        // revive the readout.
        guard isStreamingOutput else { return }
        // Provider usage is the more accurate source; when it produces a rate
        // it wins over the char estimate.
        if let rate = usageMeter.record(outputTokens: usage.output, at: now) {
            setTokensPerSecond(Int(rate.rounded()))
        }
    }

    /// Estimate throughput from the streamed output length (text + thinking).
    /// ~4 chars/token. The CALLER only invokes this from a text/thinking delta
    /// event, which is itself proof the model is producing output right now —
    /// so this does NOT gate on `isStreamingOutput`. That flag is derived from
    /// the separate, laggy agent_status, which for some providers sits at
    /// "waiting" through an entire thinking burst (nemochonk); gating on it
    /// dropped every delta and the rate never showed. Only a confirmed busy
    /// turn is required. The usage meter still wins if it has a reading.
    func recordStreamedChars(_ cumulativeChars: Int, at now: Date = Date()) {
        guard state.busy else { return }
        if let rate = charMeter.record(outputTokens: cumulativeChars / 4, at: now),
           !usageMeter.hasEmitted {
            setTokensPerSecond(Int(rate.rounded()))
        }
    }

    /// Equality-gated; only a positive rate is shown.
    private func setTokensPerSecond(_ value: Int?) {
        let shown = (value ?? 0) > 0 ? value : nil
        if tokensPerSecond != shown { tokensPerSecond = shown }
    }

    func setStats(_ value: SessionStats?) {
        if stats != value { stats = value }
    }

    private func publish() {
        if isBusy != state.isBusy { isBusy = state.isBusy }
        let text = state.workingText
        if workingText != text { workingText = text }
        let owned = state.owner == "tui"
        if hostOwned != owned { hostOwned = owned }
        let kind = state.displayActivity?.kind
        if activityKind != kind { activityKind = kind }
        let tool = state.displayActivity?.tool
        if activityTool != tool { activityTool = tool }
        if activitySince != state.activitySince { activitySince = state.activitySince }
    }
}
