package com.mewsify.app.smartmix

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sqrt

internal data class KeyAnalysis(
    val pitchClass: Int?,
    val mode: String?,
    val keyName: String?,
    val confidence: Double,
    val reliable: Boolean,
    val analyzedMs: Long,
)

/**
 * Bounded preparation-time key analysis for interleaved signed PCM16.
 *
 * The first nine seconds are mixed to mono and anti-aliased to at most 8 kHz.
 * A fixed Goertzel bank covers C2 through B6 and folds block power into chroma.
 * Finalization applies level/noise and tonal gates before profile matching.
 */
internal class PcmChromaAnalyzer(
    private val sampleRate: Int,
    private val channels: Int,
) {
    private val analysisRate = min(sampleRate, TARGET_RATE_HZ)
    private val maxSourceFrames = sampleRate.toLong() * MAX_ANALYSIS_SECONDS
    private val maxAnalysisSamples = analysisRate * MAX_ANALYSIS_SECONDS
    private val window = DoubleArray(BLOCK_SIZE)
    private val coefficients = DoubleArray(MAX_FILTERS)
    private val filterPitchClasses = IntArray(MAX_FILTERS)
    private val filterWeights = DoubleArray(MAX_FILTERS)
    private val goertzelPrevious = DoubleArray(MAX_FILTERS)
    private val goertzelPrevious2 = DoubleArray(MAX_FILTERS)
    private val blockChroma = DoubleArray(MAX_BLOCKS * PITCH_CLASSES)
    private val blockRms = DoubleArray(MAX_BLOCKS)
    private val sortedRms = DoubleArray(MAX_BLOCKS)
    private val combinedChroma = DoubleArray(PITCH_CLASSES)

    private val lowPassCoefficient =
        1.0 - exp(-2.0 * PI * LOW_PASS_FRACTION * analysisRate / sampleRate)
    private val filterCount: Int

    private var sourceFramesSeen = 0L
    private var analysisSamples = 0
    private var resamplePhase = 0
    private var resampleSum = 0.0
    private var resampleCount = 0
    private var lowPassState1 = 0.0
    private var lowPassState2 = 0.0
    private var lowPassState3 = 0.0
    private var blockPosition = 0
    private var blockEnergy = 0.0
    private var blockCount = 0
    private var finalized = false
    private var result = unavailable(0L)

    init {
        require(sampleRate > 0) { "sampleRate must be positive" }
        require(channels > 0) { "channels must be positive" }

        var index = 0
        while (index < BLOCK_SIZE) {
            window[index] = 0.5 - 0.5 * cos(2.0 * PI * index / (BLOCK_SIZE - 1))
            index++
        }

        var count = 0
        var midi = LOWEST_MIDI
        val highestFrequency = analysisRate * MAX_FREQUENCY_FRACTION
        while (midi <= HIGHEST_MIDI && count < MAX_FILTERS) {
            val frequency = A4_HZ * 2.0.pow((midi - A4_MIDI) / 12.0)
            if (frequency <= highestFrequency) {
                coefficients[count] = 2.0 * cos(2.0 * PI * frequency / analysisRate)
                filterPitchClasses[count] = midi % PITCH_CLASSES
                filterWeights[count] = 1.0 / sqrt(1.0 + (midi - LOWEST_MIDI) / 24.0)
                count++
            }
            midi++
        }
        filterCount = count
    }

    fun process(samples: ShortArray, sampleCount: Int) {
        if (finalized || sampleCount <= 0 || sourceFramesSeen >= maxSourceFrames ||
            analysisSamples >= maxAnalysisSamples
        ) {
            return
        }
        val availableSamples = min(sampleCount, samples.size)
        val availableFrames = availableSamples / channels
        val remainingFrames = min(
            availableFrames.toLong(),
            maxSourceFrames - sourceFramesSeen,
        ).toInt()
        var frame = 0
        while (frame < remainingFrames && analysisSamples < maxAnalysisSamples) {
            val offset = frame * channels
            var channel = 0
            var mono = 0.0
            while (channel < channels) {
                mono += samples[offset + channel] / PCM_SCALE
                channel++
            }
            mono /= channels
            acceptSourceSample(mono)
            sourceFramesSeen++
            frame++
        }
    }

    fun finishPreparation(complete: Boolean) {
        if (finalized || !complete) return
        result = analyze()
        finalized = true
    }

    fun snapshot(): KeyAnalysis = result

    private fun acceptSourceSample(sample: Double) {
        if (analysisRate == sampleRate) {
            acceptAnalysisSample(sample)
            return
        }

        lowPassState1 += lowPassCoefficient * (sample - lowPassState1)
        lowPassState2 += lowPassCoefficient * (lowPassState1 - lowPassState2)
        lowPassState3 += lowPassCoefficient * (lowPassState2 - lowPassState3)
        resampleSum += lowPassState3
        resampleCount++
        resamplePhase += analysisRate
        if (resamplePhase >= sampleRate) {
            val averaged = resampleSum / resampleCount
            acceptAnalysisSample(averaged)
            resamplePhase -= sampleRate
            resampleSum = 0.0
            resampleCount = 0
        }
    }

    private fun acceptAnalysisSample(sample: Double) {
        if (analysisSamples >= maxAnalysisSamples) return
        val weighted = sample * window[blockPosition]
        var filter = 0
        while (filter < filterCount) {
            val current = weighted + coefficients[filter] * goertzelPrevious[filter] -
                goertzelPrevious2[filter]
            goertzelPrevious2[filter] = goertzelPrevious[filter]
            goertzelPrevious[filter] = current
            filter++
        }
        blockEnergy += sample * sample
        blockPosition++
        analysisSamples++
        if (blockPosition == BLOCK_SIZE) finishBlock()
    }

    private fun finishBlock() {
        if (blockCount >= MAX_BLOCKS) {
            resetGoertzel()
            return
        }
        val chromaOffset = blockCount * PITCH_CLASSES
        var totalPower = 0.0
        var filter = 0
        while (filter < filterCount) {
            val previous = goertzelPrevious[filter]
            val previous2 = goertzelPrevious2[filter]
            val power = max(
                0.0,
                previous * previous + previous2 * previous2 -
                    coefficients[filter] * previous * previous2,
            ) * filterWeights[filter]
            blockChroma[chromaOffset + filterPitchClasses[filter]] += power
            totalPower += power
            filter++
        }
        if (totalPower > MIN_SPECTRAL_POWER) {
            var pitch = 0
            while (pitch < PITCH_CLASSES) {
                blockChroma[chromaOffset + pitch] /= totalPower
                pitch++
            }
        }
        blockRms[blockCount] = sqrt(blockEnergy / BLOCK_SIZE)
        blockCount++
        resetGoertzel()
    }

    private fun resetGoertzel() {
        var filter = 0
        while (filter < filterCount) {
            goertzelPrevious[filter] = 0.0
            goertzelPrevious2[filter] = 0.0
            filter++
        }
        blockPosition = 0
        blockEnergy = 0.0
    }

    private fun analyze(): KeyAnalysis {
        val analyzedMs = analyzedMs()
        if (blockCount < MIN_BLOCKS || filterCount < MIN_FILTERS) {
            return unavailable(analyzedMs)
        }

        var index = 0
        while (index < blockCount) {
            sortedRms[index] = blockRms[index]
            index++
        }
        insertionSort(sortedRms, blockCount)
        val quiet = sortedRms[(blockCount - 1) / 5]
        val loud = sortedRms[(blockCount - 1) * 4 / 5]
        val levelGate = if (loud > quiet * NOISE_SPREAD_RATIO) {
            max(ABSOLUTE_RMS_GATE, quiet * NOISE_GATE_MULTIPLIER)
        } else {
            ABSOLUTE_RMS_GATE
        }

        var pitch = 0
        while (pitch < PITCH_CLASSES) {
            combinedChroma[pitch] = 0.0
            pitch++
        }
        var accepted = 0
        var acceptedWeight = 0.0
        index = 0
        while (index < blockCount) {
            val offset = index * PITCH_CLASSES
            val tonal = isTonalBlock(offset)
            if (blockRms[index] >= levelGate && tonal) {
                val weight = sqrt(blockRms[index] / max(levelGate, ABSOLUTE_RMS_GATE))
                    .coerceIn(MIN_BLOCK_WEIGHT, MAX_BLOCK_WEIGHT)
                pitch = 0
                while (pitch < PITCH_CLASSES) {
                    combinedChroma[pitch] += blockChroma[offset + pitch] * weight
                    pitch++
                }
                acceptedWeight += weight
                accepted++
            }
            index++
        }
        if (accepted < MIN_ACCEPTED_BLOCKS || acceptedWeight <= 0.0) {
            return unavailable(analyzedMs)
        }

        pitch = 0
        while (pitch < PITCH_CLASSES) {
            combinedChroma[pitch] /= acceptedWeight
            pitch++
        }

        var bestPitch = 0
        var bestMode = MODE_MAJOR
        var bestScore = Double.NEGATIVE_INFINITY
        var secondScore = Double.NEGATIVE_INFINITY
        var tonic = 0
        while (tonic < PITCH_CLASSES) {
            val majorScore = profileCorrelation(combinedChroma, tonic, MAJOR_PROFILE)
            if (majorScore > bestScore) {
                secondScore = bestScore
                bestScore = majorScore
                bestPitch = tonic
                bestMode = MODE_MAJOR
            } else if (majorScore > secondScore) {
                secondScore = majorScore
            }
            val minorScore = profileCorrelation(combinedChroma, tonic, MINOR_PROFILE)
            if (minorScore > bestScore) {
                secondScore = bestScore
                bestScore = minorScore
                bestPitch = tonic
                bestMode = MODE_MINOR
            } else if (minorScore > secondScore) {
                secondScore = minorScore
            }
            tonic++
        }

        val prominence = max(0.0, bestScore - secondScore)
        val scoreConfidence = ((bestScore - MIN_USEFUL_CORRELATION) /
            (1.0 - MIN_USEFUL_CORRELATION)).coerceIn(0.0, 1.0)
        val prominenceConfidence = (prominence / FULL_PROMINENCE).coerceIn(0.0, 1.0)
        val evidenceConfidence = (accepted.toDouble() / TARGET_ACCEPTED_BLOCKS)
            .coerceIn(0.0, 1.0)
        val confidence = (
            SCORE_CONFIDENCE_WEIGHT * scoreConfidence +
                PROMINENCE_CONFIDENCE_WEIGHT * prominenceConfidence +
                EVIDENCE_CONFIDENCE_WEIGHT * evidenceConfidence
            ).coerceIn(0.0, 1.0)
        val reliable = bestScore >= MIN_PROFILE_CORRELATION &&
            prominence >= MIN_PROFILE_PROMINENCE && confidence >= MIN_CONFIDENCE
        if (!reliable) return unavailable(analyzedMs)

        val modeName = if (bestMode == MODE_MAJOR) "major" else "minor"
        return KeyAnalysis(
            pitchClass = bestPitch,
            mode = modeName,
            keyName = "${PITCH_NAMES[bestPitch]} $modeName",
            confidence = confidence,
            reliable = true,
            analyzedMs = analyzedMs,
        )
    }

    private fun isTonalBlock(offset: Int): Boolean {
        var strongest = 0.0
        var strongest2 = 0.0
        var strongest3 = 0.0
        var pitch = 0
        while (pitch < PITCH_CLASSES) {
            val value = blockChroma[offset + pitch]
            if (value > strongest) {
                strongest3 = strongest2
                strongest2 = strongest
                strongest = value
            } else if (value > strongest2) {
                strongest3 = strongest2
                strongest2 = value
            } else if (value > strongest3) {
                strongest3 = value
            }
            pitch++
        }
        return strongest >= MIN_CHROMA_PEAK &&
            strongest + strongest2 + strongest3 >= MIN_TOP_THREE_SHARE
    }

    private fun profileCorrelation(
        chroma: DoubleArray,
        tonic: Int,
        profile: DoubleArray,
    ): Double {
        var chromaMean = 0.0
        var profileMean = 0.0
        var index = 0
        while (index < PITCH_CLASSES) {
            chromaMean += chroma[index]
            profileMean += profile[index]
            index++
        }
        chromaMean /= PITCH_CLASSES
        profileMean /= PITCH_CLASSES

        var numerator = 0.0
        var chromaEnergy = 0.0
        var profileEnergy = 0.0
        index = 0
        while (index < PITCH_CLASSES) {
            val chromaValue = chroma[index] - chromaMean
            val profileValue = profile[(index - tonic + PITCH_CLASSES) % PITCH_CLASSES] -
                profileMean
            numerator += chromaValue * profileValue
            chromaEnergy += chromaValue * chromaValue
            profileEnergy += profileValue * profileValue
            index++
        }
        val denominator = sqrt(chromaEnergy * profileEnergy)
        return if (denominator > MIN_CORRELATION_ENERGY) numerator / denominator else -1.0
    }

    private fun insertionSort(values: DoubleArray, size: Int) {
        var index = 1
        while (index < size) {
            val value = values[index]
            var insertion = index - 1
            while (insertion >= 0 && values[insertion] > value) {
                values[insertion + 1] = values[insertion]
                insertion--
            }
            values[insertion + 1] = value
            index++
        }
    }

    private fun analyzedMs(): Long = sourceFramesSeen * 1_000L / sampleRate

    companion object {
        private const val TARGET_RATE_HZ = 8_000
        private const val MAX_ANALYSIS_SECONDS = 9
        private const val BLOCK_SIZE = 4_096
        private const val PITCH_CLASSES = 12
        private const val LOWEST_MIDI = 36
        private const val HIGHEST_MIDI = 95
        private const val MAX_FILTERS = HIGHEST_MIDI - LOWEST_MIDI + 1
        private const val MAX_BLOCKS =
            (TARGET_RATE_HZ * MAX_ANALYSIS_SECONDS + BLOCK_SIZE - 1) / BLOCK_SIZE
        private const val A4_MIDI = 69
        private const val A4_HZ = 440.0
        private const val MAX_FREQUENCY_FRACTION = 0.45
        private const val LOW_PASS_FRACTION = 0.38
        private const val PCM_SCALE = 32768.0
        private const val MIN_SPECTRAL_POWER = 1.0e-18
        private const val MIN_CORRELATION_ENERGY = 1.0e-18
        private const val ABSOLUTE_RMS_GATE = 0.0025
        private const val NOISE_GATE_MULTIPLIER = 1.8
        private const val NOISE_SPREAD_RATIO = 2.5
        private const val MIN_CHROMA_PEAK = 0.105
        private const val MIN_TOP_THREE_SHARE = 0.30
        private const val MIN_BLOCK_WEIGHT = 0.5
        private const val MAX_BLOCK_WEIGHT = 2.0
        private const val MIN_BLOCKS = 8
        private const val MIN_ACCEPTED_BLOCKS = 6
        private const val MIN_FILTERS = 36
        private const val TARGET_ACCEPTED_BLOCKS = 14.0
        private const val MIN_USEFUL_CORRELATION = 0.20
        private const val MIN_PROFILE_CORRELATION = 0.48
        private const val MIN_PROFILE_PROMINENCE = 0.025
        private const val FULL_PROMINENCE = 0.18
        private const val MIN_CONFIDENCE = 0.42
        private const val SCORE_CONFIDENCE_WEIGHT = 0.62
        private const val PROMINENCE_CONFIDENCE_WEIGHT = 0.25
        private const val EVIDENCE_CONFIDENCE_WEIGHT = 0.13
        private const val MODE_MAJOR = 0
        private const val MODE_MINOR = 1

        private val PITCH_NAMES = arrayOf(
            "C", "C#", "D", "D#", "E", "F",
            "F#", "G", "G#", "A", "A#", "B",
        )
        private val MAJOR_PROFILE = doubleArrayOf(
            6.35, 2.23, 3.48, 2.33, 4.38, 4.09,
            2.52, 5.19, 2.39, 3.66, 2.29, 2.88,
        )
        private val MINOR_PROFILE = doubleArrayOf(
            6.33, 2.68, 3.52, 5.38, 2.60, 3.53,
            2.54, 4.75, 3.98, 2.69, 3.34, 3.17,
        )

        private fun unavailable(analyzedMs: Long) = KeyAnalysis(
            pitchClass = null,
            mode = null,
            keyName = null,
            confidence = 0.0,
            reliable = false,
            analyzedMs = analyzedMs,
        )
    }
}

internal fun keyCompatibility(left: KeyAnalysis, right: KeyAnalysis): Double {
    if (!left.reliable || !right.reliable) return 0.0
    val leftPitch = left.pitchClass ?: return 0.0
    val rightPitch = right.pitchClass ?: return 0.0
    val leftMode = left.mode ?: return 0.0
    val rightMode = right.mode ?: return 0.0
    if (leftPitch !in 0..11 || rightPitch !in 0..11) return 0.0
    if (leftMode != "major" && leftMode != "minor") return 0.0
    if (rightMode != "major" && rightMode != "minor") return 0.0

    val distance = (rightPitch - leftPitch + 12) % 12
    if (distance == 0 && leftMode == rightMode) return 1.0
    if (isRelativeKey(leftPitch, leftMode, rightPitch, rightMode)) return 0.92
    if (leftMode == rightMode && (distance == 5 || distance == 7)) return 0.78
    if (distance == 0) return 0.52
    if (distance == 5 || distance == 7) return 0.40

    val circleDistance = circleOfFifthsDistance(leftPitch, rightPitch)
    return if (leftMode == rightMode) {
        when (circleDistance) {
            2 -> 0.34
            3 -> 0.20
            else -> 0.08
        }
    } else {
        when (circleDistance) {
            2 -> 0.20
            else -> 0.05
        }
    }
}

private fun isRelativeKey(
    leftPitch: Int,
    leftMode: String,
    rightPitch: Int,
    rightMode: String,
): Boolean {
    if (leftMode == rightMode) return false
    val majorPitch = if (leftMode == "major") leftPitch else rightPitch
    val minorPitch = if (leftMode == "minor") leftPitch else rightPitch
    return minorPitch == (majorPitch + 9) % 12
}

private fun circleOfFifthsDistance(leftPitch: Int, rightPitch: Int): Int {
    var position = leftPitch
    var clockwise = 0
    while (position != rightPitch && clockwise < 12) {
        position = (position + 7) % 12
        clockwise++
    }
    return min(clockwise, 12 - clockwise)
}
