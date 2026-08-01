package com.mewsify.app.smartmix

import kotlin.math.PI
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal data class RhythmAnalysis(
    val bpm: Double?,
    val beatPeriodMs: Double?,
    val firstBeatMs: Long?,
    val confidence: Double,
    val reliable: Boolean,
    val analyzedMs: Long,
)

/**
 * Bounded preparation-time rhythm analysis.
 *
 * PCM is reduced to a 100 Hz multi-band positive spectral-flux envelope. A
 * normalized autocorrelation estimates tempo in the 60–180 BPM range, then a
 * comb score resolves common half/double-tempo ambiguity and locates beat
 * phase. The expensive pass runs once, only after retained preparation PCM is
 * complete, never from the AudioTrack pump.
 */
internal class PcmRhythmAnalyzer(
    private val sampleRate: Int,
    private val channels: Int,
) {
    private val hopFrames = max(1, sampleRate / ENVELOPE_RATE_HZ)
    private val envelope = DoubleArray(MAX_ANALYSIS_SECONDS * ENVELOPE_RATE_HZ)
    private val lowCoefficient = onePoleCoefficient(LOW_CUTOFF_HZ)
    private val highCoefficient = onePoleCoefficient(HIGH_CUTOFF_HZ)

    private var lowState = 0.0
    private var highState = 0.0
    private var windowFrames = 0
    private var lowEnergy = 0.0
    private var midEnergy = 0.0
    private var highEnergy = 0.0
    private var previousLowLog = 0.0
    private var previousMidLog = 0.0
    private var previousHighLog = 0.0
    private var envelopeSize = 0
    private var finalized = false
    private var result = unavailable(0L)

    fun process(samples: ShortArray, sampleCount: Int) {
        if (finalized || envelopeSize >= envelope.size || sampleCount <= 0) return
        val frames = sampleCount / channels
        var frame = 0
        while (frame < frames && envelopeSize < envelope.size) {
            var mono = 0.0
            var channel = 0
            while (channel < channels) {
                mono += samples[frame * channels + channel] / 32768.0
                channel++
            }
            mono /= channels
            lowState += lowCoefficient * (mono - lowState)
            highState += highCoefficient * (mono - highState)
            val low = lowState
            val high = mono - highState
            val mid = mono - low - high
            lowEnergy += low * low
            midEnergy += mid * mid
            highEnergy += high * high
            windowFrames++
            if (windowFrames >= hopFrames) finishEnvelopeWindow()
            frame++
        }
    }

    fun finishPreparation(complete: Boolean) {
        if (finalized || !complete) return
        if (windowFrames >= hopFrames / 2 && envelopeSize < envelope.size) {
            finishEnvelopeWindow()
        }
        result = analyze()
        finalized = true
    }

    fun snapshot(): RhythmAnalysis = result

    private fun finishEnvelopeWindow() {
        if (windowFrames == 0 || envelopeSize >= envelope.size) return
        val scale = ENERGY_LOG_SCALE / windowFrames
        val lowLog = ln(1.0 + lowEnergy * scale)
        val midLog = ln(1.0 + midEnergy * scale)
        val highLog = ln(1.0 + highEnergy * scale)
        val flux = POSITIVE_LOW_WEIGHT * max(0.0, lowLog - previousLowLog) +
            POSITIVE_MID_WEIGHT * max(0.0, midLog - previousMidLog) +
            POSITIVE_HIGH_WEIGHT * max(0.0, highLog - previousHighLog)
        envelope[envelopeSize++] = flux
        previousLowLog = lowLog
        previousMidLog = midLog
        previousHighLog = highLog
        windowFrames = 0
        lowEnergy = 0.0
        midEnergy = 0.0
        highEnergy = 0.0
    }
    private fun analyze(): RhythmAnalysis {
        val analyzedMs = analyzedMs()
        if (envelopeSize < MIN_ANALYSIS_SECONDS * ENVELOPE_RATE_HZ) {
            return unavailable(analyzedMs)
        }

        val onset = DoubleArray(envelopeSize)
        var rolling = 0.0
        var energy = 0.0
        var index = 0
        while (index < envelopeSize) {
            rolling += envelope[index]
            if (index >= DETREND_WINDOWS) rolling -= envelope[index - DETREND_WINDOWS]
            val average = rolling / minOf(index + 1, DETREND_WINDOWS)
            val value = max(0.0, envelope[index] - average)
            onset[index] = value
            energy += value * value
            index++
        }
        if (energy <= MIN_ONSET_ENERGY) return unavailable(analyzedMs)
        val inverseRms = sqrt(envelopeSize / energy)
        index = 0
        while (index < onset.size) {
            onset[index] *= inverseRms
            index++
        }

        val minimumLag = (ENVELOPE_RATE_HZ * 60.0 / MAX_BPM).roundToInt()
        val maximumLag = (ENVELOPE_RATE_HZ * 60.0 / MIN_BPM).roundToInt()
        val correlations = DoubleArray(maximumLag + 1)
        var lag = minimumLag
        while (lag <= maximumLag) {
            var sum = 0.0
            var leftEnergy = 0.0
            var rightEnergy = 0.0
            index = lag
            while (index < onset.size) {
                val left = onset[index]
                val right = onset[index - lag]
                sum += left * right
                leftEnergy += left * left
                rightEnergy += right * right
                index++
            }
            correlations[lag] = if (leftEnergy > 0.0 && rightEnergy > 0.0) {
                sum / sqrt(leftEnergy * rightEnergy)
            } else {
                0.0
            }
            lag++
        }

        var bestLag = minimumLag
        var bestScore = Double.NEGATIVE_INFINITY
        lag = minimumLag
        while (lag <= maximumLag) {
            val score = compositeTempoScore(correlations, lag, minimumLag, maximumLag)
            if (score > bestScore) {
                bestScore = score
                bestLag = lag
            }
            lag++
        }

        var secondScore = 0.0
        lag = minimumLag
        while (lag <= maximumLag) {
            if (kotlin.math.abs(lag - bestLag) > PEAK_EXCLUSION_WINDOWS) {
                secondScore = max(
                    secondScore,
                    compositeTempoScore(correlations, lag, minimumLag, maximumLag),
                )
            }
            lag++
        }

        val refinedLag = parabolicLag(correlations, bestLag, minimumLag, maximumLag)
        val bpm = 60.0 * ENVELOPE_RATE_HZ / refinedLag
        if (bpm !in MIN_BPM..MAX_BPM) return unavailable(analyzedMs)
        val phase = estimatePhase(onset, bestLag)
        val periodicity = correlations[bestLag].coerceIn(0.0, 1.0)
        val prominence = if (bestScore > 0.0) {
            ((bestScore - secondScore) / bestScore).coerceIn(0.0, 1.0)
        } else {
            0.0
        }
        val confidence = (
            PERIODICITY_WEIGHT * periodicity +
                PROMINENCE_WEIGHT * prominence +
                PHASE_WEIGHT * phase.confidence
            ).coerceIn(0.0, 1.0)
        val reliable = confidence >= MIN_CONFIDENCE && periodicity >= MIN_PERIODICITY
        return RhythmAnalysis(
            bpm = if (reliable) bpm else null,
            beatPeriodMs = if (reliable) refinedLag * 1_000.0 / ENVELOPE_RATE_HZ else null,
            firstBeatMs = if (reliable) phase.offset * 1_000L / ENVELOPE_RATE_HZ else null,
            confidence = if (reliable) confidence else 0.0,
            reliable = reliable,
            analyzedMs = analyzedMs,
        )
    }

    private fun compositeTempoScore(
        correlations: DoubleArray,
        lag: Int,
        minimumLag: Int,
        maximumLag: Int,
    ): Double {
        var score = correlations[lag]
        val slower = lag * 2
        if (slower <= maximumLag) score += SLOWER_HARMONIC_WEIGHT * correlations[slower]
        val faster = lag / 2
        if (faster >= minimumLag) score += FASTER_HARMONIC_WEIGHT * correlations[faster]
        return score
    }

    private fun parabolicLag(
        correlations: DoubleArray,
        lag: Int,
        minimumLag: Int,
        maximumLag: Int,
    ): Double {
        if (lag <= minimumLag || lag >= maximumLag) return lag.toDouble()
        val left = correlations[lag - 1]
        val center = correlations[lag]
        val right = correlations[lag + 1]
        val denominator = left - 2.0 * center + right
        if (kotlin.math.abs(denominator) < 1e-9) return lag.toDouble()
        return lag + (0.5 * (left - right) / denominator).coerceIn(-0.5, 0.5)
    }

    private data class PhaseEstimate(val offset: Int, val confidence: Double)

    private fun estimatePhase(onset: DoubleArray, period: Int): PhaseEstimate {
        var total = 0.0
        onset.forEach { total += it }
        if (total <= 0.0) return PhaseEstimate(0, 0.0)
        var bestOffset = 0
        var best = 0.0
        var offset = 0
        while (offset < period) {
            var score = 0.0
            var beat = offset
            while (beat < onset.size) {
                var local = onset[beat]
                if (beat > 0) local = max(local, onset[beat - 1])
                if (beat + 1 < onset.size) local = max(local, onset[beat + 1])
                score += local
                beat += period
            }
            if (score > best) {
                best = score
                bestOffset = offset
            }
            offset++
        }
        val expectedFraction = 3.0 / period
        val observedFraction = (best / total).coerceIn(0.0, 1.0)
        val lift = if (expectedFraction > 0.0) {
            ((observedFraction / expectedFraction) - 1.0) / PHASE_LIFT_RANGE
        } else {
            0.0
        }
        return PhaseEstimate(bestOffset, lift.coerceIn(0.0, 1.0))
    }
    private fun analyzedMs(): Long =
        envelopeSize.toLong() * hopFrames * 1_000L / sampleRate

    private fun onePoleCoefficient(cutoffHz: Double): Double =
        1.0 - exp(-2.0 * PI * cutoffHz / sampleRate)

    companion object {
        private const val ENVELOPE_RATE_HZ = 100
        private const val MAX_ANALYSIS_SECONDS = 9
        private const val MIN_ANALYSIS_SECONDS = 6
        private const val MIN_BPM = 60.0
        private const val MAX_BPM = 180.0
        private const val LOW_CUTOFF_HZ = 180.0
        private const val HIGH_CUTOFF_HZ = 2_500.0
        private const val ENERGY_LOG_SCALE = 2_000.0
        private const val POSITIVE_LOW_WEIGHT = 0.45
        private const val POSITIVE_MID_WEIGHT = 0.35
        private const val POSITIVE_HIGH_WEIGHT = 0.20
        private const val DETREND_WINDOWS = 50
        private const val PEAK_EXCLUSION_WINDOWS = 3
        private const val SLOWER_HARMONIC_WEIGHT = 0.32
        private const val FASTER_HARMONIC_WEIGHT = 0.16
        private const val PERIODICITY_WEIGHT = 0.58
        private const val PROMINENCE_WEIGHT = 0.22
        private const val PHASE_WEIGHT = 0.20
        private const val PHASE_LIFT_RANGE = 3.0
        private const val MIN_PERIODICITY = 0.18
        private const val MIN_CONFIDENCE = 0.42
        private const val MIN_ONSET_ENERGY = 1e-8

        private fun unavailable(analyzedMs: Long) = RhythmAnalysis(
            bpm = null,
            beatPeriodMs = null,
            firstBeatMs = null,
            confidence = 0.0,
            reliable = false,
            analyzedMs = analyzedMs,
        )
    }
}
