package com.mewsify.app.smartmix

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

internal data class SignalAnalysis(
    val loudnessLufs: Double?,
    val truePeakDbfs: Double?,
    val cueInMs: Long,
    val confidence: Double,
    val cueConfidence: Double,
    val reliable: Boolean,
    val analyzedMs: Long,
)

/**
 * Bounded streaming PCM analysis. Loudness uses K-style filtering and
 * absolute/relative block gates; true peak uses four-point 4x interpolation.
 */
internal class PcmSignalAnalyzer(
    private val sampleRate: Int,
    private val channels: Int,
) {
    private val shelf = Array(channels) {
        Biquad.highShelf(sampleRate.toDouble(), 1_500.0, 4.0)
    }
    private val highPass = Array(channels) {
        Biquad.highPass(sampleRate.toDouble(), 60.0, 0.5)
    }
    private val peakHistory = Array(channels) { DoubleArray(4) }
    private val peakHistorySize = IntArray(channels)
    private val blockCounts = IntArray(LOUDNESS_BINS)
    private val blockEnergy = DoubleArray(LOUDNESS_BINS)

    private val loudnessBlockFrames = max(1, sampleRate * LOUDNESS_BLOCK_MS / 1_000)
    private val cueWindowFrames = max(1, sampleRate * CUE_WINDOW_MS / 1_000)
    private val maxAnalysisFrames = sampleRate.toLong() * MAX_ANALYSIS_SECONDS
    private val maxCueFrames = sampleRate.toLong() * MAX_CUE_MS / 1_000L
    private val sustainedCueFrames = sampleRate.toLong() * SUSTAINED_ACTIVITY_MS / 1_000L
    private val cuePrerollFrames = sampleRate.toLong() * CUE_PREROLL_MS / 1_000L

    private var analyzedFrames = 0L
    private var loudnessFrames = 0
    private var loudnessEnergy = 0.0
    private var acceptedBlocks = 0
    private var peakLinear = 0.0

    private var cueFrames = 0
    private var cueEnergy = 0.0
    private var cuePeak = 0.0
    private var cueCandidateStart = -1L
    private var cueActiveFrames = 0L
    private var cueDetectedFrame = -1L
    private var cueConfidenceValue = 0.0
    private var leadingLevelDb = -120.0
    private var cueEvaluationFinished = false
    private var streamEnded = false

    fun process(samples: ShortArray, sampleCount: Int) {
        if (analyzedFrames >= maxAnalysisFrames || sampleCount <= 0) return
        val frameCount = min(sampleCount / channels, (maxAnalysisFrames - analyzedFrames).toInt())
        var frame = 0
        while (frame < frameCount) {
            var rawFrameEnergy = 0.0
            var rawFramePeak = 0.0
            var weightedFrameEnergy = 0.0
            var channel = 0
            while (channel < channels) {
                val value = samples[frame * channels + channel] / 32768.0
                val magnitude = abs(value)
                rawFramePeak = max(rawFramePeak, magnitude)
                rawFrameEnergy += value * value
                updateTruePeak(channel, value)
                val weighted = highPass[channel].process(shelf[channel].process(value))
                weightedFrameEnergy += weighted * weighted
                channel++
            }
            rawFrameEnergy /= channels
            loudnessEnergy += weightedFrameEnergy
            loudnessFrames++
            if (loudnessFrames >= loudnessBlockFrames) finishLoudnessBlock()

            if (!cueEvaluationFinished) {
                cueEnergy += rawFrameEnergy
                cuePeak = max(cuePeak, rawFramePeak)
                cueFrames++
                if (cueFrames >= cueWindowFrames) finishCueWindow()
            }
            analyzedFrames++
            frame++
        }
    }

    fun finish() {
        streamEnded = true
        if (loudnessFrames >= loudnessBlockFrames / 2) finishLoudnessBlock()
        if (!cueEvaluationFinished && cueFrames > 0) finishCueWindow()
    }

    fun snapshot(preparationComplete: Boolean): SignalAnalysis {
        val loudness = integratedLoudness()
        val truePeak = if (peakLinear > 0.0) 20.0 * log10(peakLinear) else null
        val blockConfidence = (acceptedBlocks / 12.0).coerceIn(0.0, 1.0)
        val durationConfidence = (analyzedFrames.toDouble() /
            (sampleRate.toDouble() * MIN_RELIABLE_SECONDS)).coerceIn(0.0, 1.0)
        val confidence = min(blockConfidence, durationConfidence)
        val reliable = preparationComplete && loudness != null && truePeak != null &&
            confidence >= MIN_CONFIDENCE
        val cueReliable = reliable && cueConfidenceValue >= MIN_CUE_CONFIDENCE
        val cueFrame = if (cueReliable && cueDetectedFrame >= 0L) cueDetectedFrame else 0L
        return SignalAnalysis(
            loudnessLufs = if (reliable) loudness else null,
            truePeakDbfs = if (reliable) truePeak else null,
            cueInMs = cueFrame * 1_000L / sampleRate,
            confidence = if (reliable) confidence else 0.0,
            cueConfidence = if (cueReliable) cueConfidenceValue else 0.0,
            reliable = reliable,
            analyzedMs = analyzedFrames * 1_000L / sampleRate,
        )
    }

    private fun finishLoudnessBlock() {
        if (loudnessFrames == 0) return
        val meanEnergy = loudnessEnergy / loudnessFrames
        val lufs = energyToLufs(meanEnergy)
        if (lufs >= ABSOLUTE_GATE_LUFS && meanEnergy.isFinite()) {
            val bin = ((lufs - MIN_BIN_LUFS) / BIN_WIDTH_LU).toInt()
                .coerceIn(0, LOUDNESS_BINS - 1)
            blockCounts[bin]++
            blockEnergy[bin] += meanEnergy
            acceptedBlocks++
        }
        loudnessFrames = 0
        loudnessEnergy = 0.0
    }

    private fun integratedLoudness(): Double? {
        var initialCount = 0
        var initialEnergy = 0.0
        var index = 0
        while (index < LOUDNESS_BINS) {
            initialCount += blockCounts[index]
            initialEnergy += blockEnergy[index]
            index++
        }
        if (initialCount < MIN_LOUDNESS_BLOCKS || initialEnergy <= 0.0) return null
        val relativeGate = energyToLufs(initialEnergy / initialCount) - RELATIVE_GATE_LU
        var gatedCount = 0
        var gatedEnergy = 0.0
        index = 0
        while (index < LOUDNESS_BINS) {
            val binCenter = MIN_BIN_LUFS + (index + 0.5) * BIN_WIDTH_LU
            if (binCenter >= max(ABSOLUTE_GATE_LUFS, relativeGate)) {
                gatedCount += blockCounts[index]
                gatedEnergy += blockEnergy[index]
            }
            index++
        }
        if (gatedCount < MIN_LOUDNESS_BLOCKS || gatedEnergy <= 0.0) return null
        return energyToLufs(gatedEnergy / gatedCount)
    }

    private fun finishCueWindow() {
        if (cueFrames == 0 || cueEvaluationFinished) return
        val rmsDb = amplitudeToDb(sqrt(cueEnergy / cueFrames))
        val peakDb = amplitudeToDb(cuePeak)
        val windowStart = analyzedFrames - cueFrames + 1L
        val continuing = cueCandidateStart >= 0L
        val active = if (continuing) {
            rmsDb >= CUE_RELEASE_RMS_DB || peakDb >= CUE_RELEASE_PEAK_DB
        } else {
            rmsDb >= CUE_ATTACK_RMS_DB || peakDb >= CUE_ATTACK_PEAK_DB
        }

        if (active && windowStart <= maxCueFrames) {
            if (!continuing) {
                cueCandidateStart = windowStart.coerceAtLeast(0L)
                cueActiveFrames = 0L
            }
            cueActiveFrames += cueFrames
            if (cueActiveFrames >= sustainedCueFrames) confirmCue(rmsDb, peakDb)
        } else if (!active) {
            if (cueCandidateStart < 0L) leadingLevelDb = max(leadingLevelDb, max(rmsDb, peakDb - 8.0))
            cueCandidateStart = -1L
            cueActiveFrames = 0L
        }

        if (windowStart > maxCueFrames && cueDetectedFrame < 0L) {
            cueEvaluationFinished = true
            cueConfidenceValue = 0.0
        }
        cueFrames = 0
        cueEnergy = 0.0
        cuePeak = 0.0
    }

    private fun confirmCue(rmsDb: Double, peakDb: Double) {
        val candidate = cueCandidateStart.coerceAtLeast(0L)
        val minimumSilenceFrames = sampleRate.toLong() * MIN_LEADING_SILENCE_MS / 1_000L
        if (candidate <= minimumSilenceFrames) {
            cueDetectedFrame = 0L
            cueConfidenceValue = 1.0
        } else {
            cueDetectedFrame = (candidate - cuePrerollFrames).coerceAtLeast(0L)
            val activeLevel = max(rmsDb, peakDb - 8.0)
            val contrast = activeLevel - leadingLevelDb
            val contrastConfidence = ((contrast - 4.0) / 18.0).coerceIn(0.0, 1.0)
            val evidenceConfidence = (cueActiveFrames.toDouble() / sustainedCueFrames)
                .coerceIn(0.0, 1.0)
            cueConfidenceValue = min(contrastConfidence, evidenceConfidence)
        }
        cueEvaluationFinished = true
    }

    private fun updateTruePeak(channel: Int, value: Double) {
        peakLinear = max(peakLinear, abs(value))
        val history = peakHistory[channel]
        val size = peakHistorySize[channel]
        if (size < 4) {
            history[size] = value
            peakHistorySize[channel] = size + 1
            if (size < 3) return
        } else {
            history[0] = history[1]
            history[1] = history[2]
            history[2] = history[3]
            history[3] = value
        }
        var phase = 1
        while (phase < TRUE_PEAK_OVERSAMPLE) {
            val t = phase.toDouble() / TRUE_PEAK_OVERSAMPLE
            val interpolated = cubic(history[0], history[1], history[2], history[3], t)
            peakLinear = max(peakLinear, abs(interpolated))
            phase++
        }
    }

    private fun cubic(p0: Double, p1: Double, p2: Double, p3: Double, t: Double): Double {
        val a = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3
        val b = p0 - 2.5 * p1 + 2.0 * p2 - 0.5 * p3
        val c = -0.5 * p0 + 0.5 * p2
        return ((a * t + b) * t + c) * t + p1
    }

    private fun energyToLufs(energy: Double): Double =
        LOUDNESS_OFFSET + 10.0 * log10(max(energy, MIN_ENERGY))

    private fun amplitudeToDb(value: Double): Double =
        20.0 * log10(max(value, MIN_AMPLITUDE))

    private class Biquad(
        private val b0: Double,
        private val b1: Double,
        private val b2: Double,
        private val a1: Double,
        private val a2: Double,
    ) {
        private var z1 = 0.0
        private var z2 = 0.0

        fun process(input: Double): Double {
            val output = b0 * input + z1
            z1 = b1 * input - a1 * output + z2
            z2 = b2 * input - a2 * output
            return output
        }

        companion object {
            fun highPass(rate: Double, frequency: Double, q: Double): Biquad {
                val omega = 2.0 * PI * frequency / rate
                val cosine = cos(omega)
                val alpha = sin(omega) / (2.0 * q)
                val a0 = 1.0 + alpha
                return Biquad(
                    ((1.0 + cosine) / 2.0) / a0,
                    (-(1.0 + cosine)) / a0,
                    ((1.0 + cosine) / 2.0) / a0,
                    (-2.0 * cosine) / a0,
                    (1.0 - alpha) / a0,
                )
            }

            fun highShelf(rate: Double, frequency: Double, gainDb: Double): Biquad {
                val a = 10.0.pow(gainDb / 40.0)
                val omega = 2.0 * PI * frequency / rate
                val cosine = cos(omega)
                val sine = sin(omega)
                val alpha = sine / 2.0 * sqrt(2.0)
                val root = 2.0 * sqrt(a) * alpha
                val a0 = (a + 1.0) - (a - 1.0) * cosine + root
                return Biquad(
                    a * ((a + 1.0) + (a - 1.0) * cosine + root) / a0,
                    -2.0 * a * ((a - 1.0) + (a + 1.0) * cosine) / a0,
                    a * ((a + 1.0) + (a - 1.0) * cosine - root) / a0,
                    2.0 * ((a - 1.0) - (a + 1.0) * cosine) / a0,
                    ((a + 1.0) - (a - 1.0) * cosine - root) / a0,
                )
            }
        }
    }

    companion object {
        private const val LOUDNESS_BLOCK_MS = 400
        private const val LOUDNESS_OFFSET = -0.691
        private const val ABSOLUTE_GATE_LUFS = -70.0
        private const val RELATIVE_GATE_LU = 10.0
        private const val MIN_BIN_LUFS = -100.0
        private const val MAX_BIN_LUFS = 20.0
        private const val BIN_WIDTH_LU = 1.0
        private const val LOUDNESS_BINS =
            ((MAX_BIN_LUFS - MIN_BIN_LUFS) / BIN_WIDTH_LU).toInt()
        private const val MIN_LOUDNESS_BLOCKS = 3
        private const val MIN_RELIABLE_SECONDS = 2.0
        private const val MIN_CONFIDENCE = 0.25
        private const val MAX_ANALYSIS_SECONDS = 30L
        private const val TRUE_PEAK_OVERSAMPLE = 4

        private const val CUE_WINDOW_MS = 20
        private const val CUE_ATTACK_RMS_DB = -50.0
        private const val CUE_ATTACK_PEAK_DB = -42.0
        private const val CUE_RELEASE_RMS_DB = -56.0
        private const val CUE_RELEASE_PEAK_DB = -48.0
        private const val SUSTAINED_ACTIVITY_MS = 120L
        private const val MIN_LEADING_SILENCE_MS = 80L
        private const val CUE_PREROLL_MS = 20L
        private const val MAX_CUE_MS = 8_000L
        private const val MIN_CUE_CONFIDENCE = 0.55
        private const val MIN_ENERGY = 1.0e-15
        private const val MIN_AMPLITUDE = 1.0e-12
    }
}
