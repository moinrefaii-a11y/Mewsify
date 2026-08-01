package com.mewsify.app.smartmix

import kotlin.math.floor
import kotlin.math.roundToLong

/** The ordered transition strategies used by [TransitionPlanner]. */
internal enum class TransitionMode {
    MUSICAL,
    CUE_LOUDNESS,
    BASIC_CROSSFADE,
    HARD_CUT,
}

/** Harmonic relationship reported with every plan. */
internal enum class KeyCompatibility {
    COMPATIBLE,
    INCOMPATIBLE,
    UNKNOWN,
}

/**
 * Inputs to [TransitionPlanner.plan]. All positions are milliseconds in their
 * respective decoded source timelines, not output-clock positions.
 */
internal data class TransitionPlanningRequest(
    val outgoingDurationMs: Long,
    val outgoingPositionMs: Long,
    val requestedDurationMs: Long,
    val explicitIncomingOffsetMs: Long = 0L,
    val resourceHealthy: Boolean = true,
    val outgoingSignal: SignalAnalysis? = null,
    val incomingSignal: SignalAnalysis? = null,
    val outgoingRhythm: RhythmAnalysis? = null,
    val incomingRhythm: RhythmAnalysis? = null,
    val cueOut: CueOutAnalysis? = null,
    val outgoingKey: KeyAnalysis? = null,
    val incomingKey: KeyAnalysis? = null,
)
/**
 * A complete transition decision. [outgoingStartMs] is deliberately
 * source-aware so callers can convert it to their own output clock.
 * [tempoRatio] is incoming source frames per rendered frame.
 */
internal data class TransitionPlan(
    val mode: TransitionMode,
    val outgoingStartMs: Long,
    val durationMs: Long,
    val incomingOffsetMs: Long,
    val tempoRatio: Double,
    val keyCompatibility: KeyCompatibility,
    val confidence: Double,
    val reason: String,
)

/**
 * Produces one deterministic plan using a strict fallback ladder:
 * musical -> reliable cue/loudness -> basic crossfade -> hard cut.
 *
 * Musical planning requires independently reliable, high-confidence rhythm
 * analyses and a tempo delta no greater than three percent. A confident key
 * conflict rejects musical mode. An explicit positive incoming offset is never
 * replaced or rounded; instead the outgoing phase is aligned to that offset.
 */
internal class TransitionPlanner {
    fun plan(request: TransitionPlanningRequest): TransitionPlan {
        val duration = request.outgoingDurationMs.coerceAtLeast(0L)
        val position = request.outgoingPositionMs.coerceIn(0L, duration)
        val incomingOffset = resolveIncomingOffset(request)
        val keyCompatibility = compareKeys(request.outgoingKey, request.incomingKey)
        if (request.requestedDurationMs <= HARD_CUT_REQUEST_MS) {
            return TransitionPlan(
                mode = TransitionMode.HARD_CUT,
                outgoingStartMs = conservativeEnd(request.cueOut, duration, position),
                durationMs = 0L,
                incomingOffsetMs = incomingOffset,
                tempoRatio = 1.0,
                keyCompatibility = keyCompatibility,
                confidence = 1.0,
                reason = "Crossfade is disabled; use the native hard-cut path",
            )
        }

        musicalPlan(request, duration, position, incomingOffset, keyCompatibility)?.let {
            return it
        }
        cueLoudnessPlan(request, duration, position, incomingOffset, keyCompatibility)?.let {
            return it
        }
        basicPlan(
            duration,
            position,
            request.requestedDurationMs,
            incomingOffset,
            keyCompatibility,
        )?.let { return it }
        return TransitionPlan(
            mode = TransitionMode.HARD_CUT,
            outgoingStartMs = conservativeEnd(request.cueOut, duration, position),
            durationMs = 0L,
            incomingOffsetMs = incomingOffset,
            tempoRatio = 1.0,
            keyCompatibility = keyCompatibility,
            confidence = 0.25,
            reason = "No safe overlap remains; cut at the outgoing source boundary",
        )
    }

    private fun musicalPlan(
        request: TransitionPlanningRequest,
        duration: Long,
        position: Long,
        incomingOffset: Long,
        keyCompatibility: KeyCompatibility,
    ): TransitionPlan? {
        val outgoing = request.outgoingRhythm ?: return null
        val incoming = request.incomingRhythm ?: return null
        val outgoingBpm = outgoing.bpm ?: return null
        val incomingBpm = incoming.bpm ?: return null
        val outgoingPeriod = outgoing.beatPeriodMs ?: return null
        val incomingPeriod = incoming.beatPeriodMs ?: return null
        val outgoingFirst = outgoing.firstBeatMs ?: return null
        val incomingFirst = incoming.firstBeatMs ?: return null
        if (!request.resourceHealthy || !outgoing.reliable || !incoming.reliable ||
            outgoing.confidence < HIGH_RHYTHM_CONFIDENCE ||
            incoming.confidence < HIGH_RHYTHM_CONFIDENCE ||
            outgoingPeriod <= 0.0 || incomingPeriod <= 0.0
        ) {
            return null
        }

        val rawTempoRatio = outgoingBpm / incomingBpm
        if (!rawTempoRatio.isFinite() || rawTempoRatio !in MIN_TEMPO_RATIO..MAX_TEMPO_RATIO) {
            return null
        }
        if (keyCompatibility == KeyCompatibility.INCOMPATIBLE) return null

        val end = conservativeEnd(request.cueOut, duration, position)
        val available = end - position
        var beatCount = minOf(
            MAX_TRANSITION_BEATS,
            floor(request.requestedDurationMs / outgoingPeriod).toInt(),
        )
        while (beatCount >= MIN_TRANSITION_BEATS &&
            (beatCount * outgoingPeriod).roundToLong() > available
        ) {
            beatCount--
        }
        if (beatCount < MIN_TRANSITION_BEATS) return null

        val plannedDuration = (beatCount * outgoingPeriod).roundToLong().coerceAtLeast(1L)
        val latestStart = end - plannedDuration
        val incomingPhase = positiveFraction((incomingOffset - incomingFirst) / incomingPeriod)
        val alignedStart = alignedAtOrBefore(
            latestStart.toDouble(),
            outgoingFirst.toDouble(),
            outgoingPeriod,
            incomingPhase,
        ).roundToLong()
        if (alignedStart < position) return null

        val rhythmConfidence = minOf(outgoing.confidence, incoming.confidence)
        val confidence = when (keyCompatibility) {
            KeyCompatibility.COMPATIBLE -> minOf(1.0, rhythmConfidence + 0.08)
            KeyCompatibility.UNKNOWN -> rhythmConfidence * 0.92
            KeyCompatibility.INCOMPATIBLE -> 0.0
        }
        val offsetReason = if (request.explicitIncomingOffsetMs > 0L) {
            "explicit incoming offset preserved"
        } else {
            "automatic cue-in selected"
        }
        return TransitionPlan(
            mode = TransitionMode.MUSICAL,
            outgoingStartMs = alignedStart,
            durationMs = plannedDuration,
            incomingOffsetMs = incomingOffset,
            tempoRatio = rawTempoRatio.coerceIn(MIN_TEMPO_RATIO, MAX_TEMPO_RATIO),
            keyCompatibility = keyCompatibility,
            confidence = confidence.coerceIn(0.0, 1.0),
            reason = "$beatCount-beat phase-aligned transition; $offsetReason",
        )
    }

    private fun cueLoudnessPlan(
        request: TransitionPlanningRequest,
        duration: Long,
        position: Long,
        incomingOffset: Long,
        keyCompatibility: KeyCompatibility,
    ): TransitionPlan? {
        val cueOut = request.cueOut ?: return null
        val outgoingSignal = request.outgoingSignal ?: return null
        val incomingSignal = request.incomingSignal ?: return null
        if (!isReliableCueOut(cueOut, duration, position) ||
            !outgoingSignal.reliable || !incomingSignal.reliable
        ) {
            return null
        }
        val end = cueOut.cueOutMs ?: return null
        val available = end - position
        if (available < MIN_CUE_CROSSFADE_MS) return null
        val crossfade = minOf(request.requestedDurationMs, DEFAULT_CUE_CROSSFADE_MS, available)
        val confidence = minOf(
            cueOut.confidence,
            outgoingSignal.confidence,
            incomingSignal.confidence,
        ).coerceIn(0.0, 1.0)
        return TransitionPlan(
            mode = TransitionMode.CUE_LOUDNESS,
            outgoingStartMs = end - crossfade,
            durationMs = crossfade,
            incomingOffsetMs = incomingOffset,
            tempoRatio = 1.0,
            keyCompatibility = keyCompatibility,
            confidence = confidence,
            reason = "Reliable cue-out and loudness analyses define a conservative overlap",
        )
    }

    private fun basicPlan(
        duration: Long,
        position: Long,
        requestedDuration: Long,
        incomingOffset: Long,
        keyCompatibility: KeyCompatibility,
    ): TransitionPlan? {
        val available = duration - position
        if (available < MIN_BASIC_CROSSFADE_MS) return null
        val crossfade = minOf(requestedDuration, DEFAULT_BASIC_CROSSFADE_MS, available)
        return TransitionPlan(
            mode = TransitionMode.BASIC_CROSSFADE,
            outgoingStartMs = duration - crossfade,
            durationMs = crossfade,
            incomingOffsetMs = incomingOffset,
            tempoRatio = 1.0,
            keyCompatibility = keyCompatibility,
            confidence = 0.45,
            reason = "Analysis was insufficient for stricter modes; using a bounded crossfade",
        )
    }

    private fun resolveIncomingOffset(request: TransitionPlanningRequest): Long {
        if (request.explicitIncomingOffsetMs > 0L) {
            return request.explicitIncomingOffsetMs
        }
        val signal = request.incomingSignal ?: return 0L
        return if (signal.reliable && signal.cueConfidence >= MIN_CUE_IN_CONFIDENCE) {
            signal.cueInMs.coerceAtLeast(0L)
        } else {
            0L
        }
    }

    private fun conservativeEnd(
        cueOut: CueOutAnalysis?,
        duration: Long,
        position: Long,
    ): Long = if (cueOut != null && isReliableCueOut(cueOut, duration, position)) {
        cueOut.cueOutMs!!
    } else {
        duration
    }

    private fun isReliableCueOut(
        cueOut: CueOutAnalysis,
        duration: Long,
        position: Long,
    ): Boolean {
        val cueMs = cueOut.cueOutMs ?: return false
        return cueOut.reliable && cueOut.confidence >= MIN_CUE_OUT_CONFIDENCE &&
            cueMs in (position + MIN_CUE_LEAD_MS)..duration
    }

    private fun compareKeys(outgoing: KeyAnalysis?, incoming: KeyAnalysis?): KeyCompatibility {
        if (!isReliableKey(outgoing) || !isReliableKey(incoming)) {
            return KeyCompatibility.UNKNOWN
        }
        val score = keyCompatibility(outgoing!!, incoming!!)
        return if (score >= MIN_COMPATIBLE_KEY_SCORE) {
            KeyCompatibility.COMPATIBLE
        } else {
            KeyCompatibility.INCOMPATIBLE
        }
    }

    private fun isReliableKey(key: KeyAnalysis?): Boolean =
        key?.reliable == true && key.confidence >= MIN_KEY_CONFIDENCE &&
            key.pitchClass in 0 until PITCH_CLASSES &&
            (key.mode == "major" || key.mode == "minor")

    private fun alignedAtOrBefore(
        limit: Double,
        firstBeat: Double,
        period: Double,
        phase: Double,
    ): Double {
        val phaseOrigin = firstBeat + phase * period
        return phaseOrigin + floor((limit - phaseOrigin) / period) * period
    }

    private fun positiveFraction(value: Double): Double {
        if (!value.isFinite()) return 0.0
        return value - floor(value)
    }

    companion object {
        private const val MIN_TEMPO_RATIO = 0.97
        private const val MAX_TEMPO_RATIO = 1.03
        private const val HIGH_RHYTHM_CONFIDENCE = 0.70
        private const val MIN_CUE_IN_CONFIDENCE = 0.60
        private const val MIN_CUE_OUT_CONFIDENCE = 0.75
        private const val MIN_KEY_CONFIDENCE = 0.65
        private const val MIN_COMPATIBLE_KEY_SCORE = 0.75
        private const val MAX_TRANSITION_BEATS = 16
        private const val MIN_TRANSITION_BEATS = 4
        private const val DEFAULT_CUE_CROSSFADE_MS = 6_000L
        private const val MIN_CUE_CROSSFADE_MS = 1_500L
        private const val DEFAULT_BASIC_CROSSFADE_MS = 5_000L
        private const val MIN_BASIC_CROSSFADE_MS = 750L
        private const val MIN_CUE_LEAD_MS = 500L
        private const val HARD_CUT_REQUEST_MS = 1L
        private const val PITCH_CLASSES = 12
    }
}
