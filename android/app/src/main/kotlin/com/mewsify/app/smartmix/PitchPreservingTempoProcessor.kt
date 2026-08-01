package com.mewsify.app.smartmix

import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.roundToLong
import kotlin.math.sqrt

/**
 * Bounded streaming WSOLA-style tempo processor for already normalized PCM16.
 *
 * The source callbacks are captured once at construction and must use the same
 * sample rate and channel count as this processor. A tempo ratio is source
 * frames consumed per output frame: 1.03 is three percent faster. Processing
 * is limited to mono or stereo and 0.97..1.03; pitch is retained by selecting
 * and overlap-adding waveform-similar source windows rather than resampling.
 * No method allocates in its audio loop.
 */
internal class PitchPreservingTempoProcessor(
    val sampleRate: Int,
    val channelCount: Int,
    initialTempoRatio: Double,
    private val readSourceFrames: (destination: ShortArray, requestedFrames: Int) -> Int,
    private val resetSource: () -> Unit,
    private val isSourceEnded: () -> Boolean,
    private val sourceBufferedFrames: () -> Int,
) {
    private val windowFrames: Int
    private val hopFrames: Int
    private val searchFrames: Int
    private val searchStep: Int

    private val inputRing = ShortArray(INPUT_RING_FRAMES * channelCount)
    private val outputRing = ShortArray(OUTPUT_RING_FRAMES * channelCount)
    private val sourceScratch = ShortArray(SOURCE_BLOCK_FRAMES * channelCount)
    private val previousOverlap: ShortArray

    private var inputHead = 0
    private var inputSize = 0
    private var firstInputFrame = 0L
    private var totalSourceFramesRead = 0L
    private var outputHead = 0
    private var outputSize = 0

    private var started = false
    private var processingEnded = false
    private var previousWindowStart = 0L
    private var expectedWindowStart = 0.0

    private var configuredRatio = clampRatio(initialTempoRatio)
    private var currentRatio = configuredRatio
    private var rampFramesRemaining = 0L
    private var rampStepPerFrame = 0.0

    /** True only after source tail processing and draining all generated PCM. */
    val ended: Boolean
        get() = processingEnded && outputSize == 0

    /** Estimated immediately readable output frames, including source buffering. */
    val bufferedFrames: Int
        get() {
            val sourceFrames = inputSize.toLong() + sourceBufferedFrames().coerceAtLeast(0)
            val estimated = (sourceFrames / currentRatio.coerceAtLeast(MIN_TEMPO_RATIO)).toLong()
            return (outputSize.toLong() + estimated).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        }

    /** Number of frames accepted from [readSourceFrames], including look-ahead. */
    val sourceFramesConsumed: Long
        get() = totalSourceFramesRead

    /** Ratio currently used by newly generated output. */
    val tempoRatio: Double
        get() = currentRatio

    init {
        require(sampleRate in MIN_SAMPLE_RATE..MAX_SAMPLE_RATE)
        require(channelCount in 1..2)
        val nominalWindow = max(MIN_WINDOW_FRAMES, sampleRate * WINDOW_MS / 1_000)
        hopFrames = max(1, nominalWindow / 2)
        windowFrames = hopFrames * 2
        searchFrames = max(1, sampleRate * SEARCH_MS / 1_000)
        searchStep = max(1, sampleRate / SEARCH_STEPS_PER_SECOND)
        require(windowFrames + searchFrames * 2 < INPUT_RING_FRAMES)
        require(windowFrames + searchFrames < OUTPUT_RING_FRAMES)
        previousOverlap = ShortArray(hopFrames * channelCount)
    }

    /** Changes the bounded ratio for subsequently generated windows. */
    fun setTempoRatio(ratio: Double) {
        configuredRatio = clampRatio(ratio)
        currentRatio = configuredRatio
        rampFramesRemaining = 0L
        rampStepPerFrame = 0.0
    }

    /**
     * Smoothly returns to 1.0 after the incoming deck is promoted to primary.
     * Existing buffered PCM drains first; each later synthesis hop advances the
     * ramp. A non-positive duration switches to unity immediately.
     */
    fun rampToUnityAfterPromotion(durationMs: Long = DEFAULT_UNITY_RAMP_MS) {
        val frames = durationMs.coerceAtLeast(0L) * sampleRate / 1_000L
        configuredRatio = 1.0
        if (frames <= 0L) {
            currentRatio = 1.0
            rampFramesRemaining = 0L
            rampStepPerFrame = 0.0
        } else {
            rampFramesRemaining = frames
            rampStepPerFrame = (1.0 - currentRatio) / frames
        }
    }

    /** Resets both source and processor state without replacing callbacks. */
    fun reset() {
        resetSource()
        inputHead = 0
        inputSize = 0
        firstInputFrame = 0L
        totalSourceFramesRead = 0L
        outputHead = 0
        outputSize = 0
        started = false
        processingEnded = false
        previousWindowStart = 0L
        expectedWindowStart = 0.0
        currentRatio = configuredRatio
        rampFramesRemaining = 0L
        rampStepPerFrame = 0.0
    }

    /**
     * Writes up to [requestedFrames] interleaved PCM16 frames and returns the
     * frame count. Zero means the non-ended source has not supplied enough
     * look-ahead yet, or that [ended] is true.
     */
    fun readFrames(destination: ShortArray, requestedFrames: Int): Int {
        require(requestedFrames >= 0)
        require(destination.size >= requestedFrames * channelCount)
        var produced = 0
        while (produced < requestedFrames) {
            if (outputSize == 0 && !generate()) break
            val copied = drainOutput(destination, produced, requestedFrames - produced)
            if (copied == 0) break
            produced += copied
        }
        return produced
    }

    private fun generate(): Boolean {
        if (processingEnded) return false
        if (!started) return generateInitialWindow()

        val expected = expectedWindowStart.roundToLong()
        val minimumCandidate = max(
            previousWindowStart + 1L,
            expected - searchFrames,
        )
        discardInputBefore(minimumCandidate.coerceAtLeast(0L))
        val requiredExclusive = expected + searchFrames + windowFrames + 1L
        ensureAvailable(requiredExclusive)

        val maximumCandidate = totalSourceFramesRead - windowFrames
        if (maximumCandidate < minimumCandidate) {
            return if (isSourceEnded()) flushTail() else false
        }
        val upper = min(maximumCandidate, expected + searchFrames)
        var best = searchBestCandidate(minimumCandidate, upper)
        val refineFrom = max(minimumCandidate, best - searchStep + 1L)
        val refineTo = min(upper, best + searchStep - 1L)
        var bestScore = correlation(best)
        var candidate = refineFrom
        while (candidate <= refineTo) {
            val score = correlation(candidate)
            if (score > bestScore) {
                bestScore = score
                best = candidate
            }
            candidate++
        }

        appendOverlap(best)
        copyInputToOverlap(best + hopFrames)
        previousWindowStart = best
        advanceRatioRamp(hopFrames)
        expectedWindowStart = best + hopFrames * currentRatio
        discardInputBefore(best + hopFrames)
        return outputSize > 0
    }

    private fun generateInitialWindow(): Boolean {
        ensureAvailable(windowFrames.toLong())
        if (totalSourceFramesRead == 0L) {
            if (isSourceEnded()) processingEnded = true
            return false
        }
        if (totalSourceFramesRead < windowFrames) {
            return if (isSourceEnded()) {
                appendInputFrames(0L, totalSourceFramesRead.toInt())
                processingEnded = true
                outputSize > 0
            } else {
                false
            }
        }

        appendInputFrames(0L, hopFrames)
        copyInputToOverlap(hopFrames.toLong())
        started = true
        previousWindowStart = 0L
        advanceRatioRamp(hopFrames)
        expectedWindowStart = hopFrames * currentRatio
        return true
    }

    private fun searchBestCandidate(from: Long, to: Long): Long {
        var best = from
        var bestScore = Double.NEGATIVE_INFINITY
        var candidate = from
        while (candidate <= to) {
            val score = correlation(candidate)
            if (score > bestScore) {
                bestScore = score
                best = candidate
            }
            candidate += searchStep
        }
        if (best != to) {
            val score = correlation(to)
            if (score > bestScore) best = to
        }
        return best
    }

    private fun correlation(candidateStart: Long): Double {
        var dot = 0.0
        var previousEnergy = 0.0
        var candidateEnergy = 0.0
        var frame = 0
        while (frame < hopFrames) {
            var channel = 0
            while (channel < channelCount) {
                val previous = previousOverlap[frame * channelCount + channel].toDouble()
                val candidate = inputSample(candidateStart + frame, channel).toDouble()
                dot += previous * candidate
                previousEnergy += previous * previous
                candidateEnergy += candidate * candidate
                channel++
            }
            frame += CORRELATION_FRAME_STEP
        }
        val denominator = sqrt(previousEnergy * candidateEnergy)
        return if (denominator > MIN_CORRELATION_ENERGY) dot / denominator else -1.0
    }

    private fun appendOverlap(candidateStart: Long) {
        check(outputSize + hopFrames <= OUTPUT_RING_FRAMES)
        var frame = 0
        while (frame < hopFrames) {
            val alpha = (frame + 1.0) / (hopFrames + 1.0)
            var channel = 0
            while (channel < channelCount) {
                val old = previousOverlap[frame * channelCount + channel].toInt()
                val next = inputSample(candidateStart + frame, channel).toInt()
                val mixed = (old + (next - old) * alpha).roundToInt()
                    .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
                appendOutputSample(frame, channel, mixed)
                channel++
            }
            frame++
        }
        outputSize += hopFrames
    }

    private fun copyInputToOverlap(startFrame: Long) {
        var frame = 0
        while (frame < hopFrames) {
            var channel = 0
            while (channel < channelCount) {
                previousOverlap[frame * channelCount + channel] =
                    inputSample(startFrame + frame, channel)
                channel++
            }
            frame++
        }
    }

    private fun flushTail(): Boolean {
        check(outputSize == 0)
        appendOverlapWithoutBlend(previousOverlap, hopFrames)
        val tailStart = previousWindowStart + windowFrames
        val remaining = (totalSourceFramesRead - tailStart).coerceAtLeast(0L)
            .coerceAtMost((OUTPUT_RING_FRAMES - outputSize).toLong()).toInt()
        if (remaining > 0) appendInputFrames(tailStart, remaining)
        processingEnded = true
        return outputSize > 0
    }

    private fun appendOverlapWithoutBlend(samples: ShortArray, frames: Int) {
        check(outputSize + frames <= OUTPUT_RING_FRAMES)
        var frame = 0
        while (frame < frames) {
            var channel = 0
            while (channel < channelCount) {
                appendOutputSample(frame, channel, samples[frame * channelCount + channel])
                channel++
            }
            frame++
        }
        outputSize += frames
    }

    private fun appendInputFrames(startFrame: Long, frames: Int) {
        check(outputSize + frames <= OUTPUT_RING_FRAMES)
        var frame = 0
        while (frame < frames) {
            var channel = 0
            while (channel < channelCount) {
                appendOutputSample(frame, channel, inputSample(startFrame + frame, channel))
                channel++
            }
            frame++
        }
        outputSize += frames
    }

    private fun appendOutputSample(relativeFrame: Int, channel: Int, sample: Short) {
        val frame = (outputHead + outputSize + relativeFrame) % OUTPUT_RING_FRAMES
        outputRing[frame * channelCount + channel] = sample
    }

    private fun drainOutput(
        destination: ShortArray,
        destinationFrame: Int,
        requestedFrames: Int,
    ): Int {
        val frames = min(requestedFrames, outputSize)
        var frame = 0
        while (frame < frames) {
            val sourceFrame = (outputHead + frame) % OUTPUT_RING_FRAMES
            var channel = 0
            while (channel < channelCount) {
                destination[(destinationFrame + frame) * channelCount + channel] =
                    outputRing[sourceFrame * channelCount + channel]
                channel++
            }
            frame++
        }
        outputHead = (outputHead + frames) % OUTPUT_RING_FRAMES
        outputSize -= frames
        if (outputSize == 0) outputHead = 0
        return frames
    }

    private fun ensureAvailable(requiredExclusive: Long) {
        while (totalSourceFramesRead < requiredExclusive && !isSourceEnded()) {
            val room = INPUT_RING_FRAMES - inputSize
            if (room <= 0) return
            val requested = min(SOURCE_BLOCK_FRAMES, room)
            val read = readSourceFrames(sourceScratch, requested)
            require(read in 0..requested) {
                "Source returned $read frames for a $requested-frame request"
            }
            if (read == 0) return
            appendInput(sourceScratch, read)
        }
    }

    private fun appendInput(source: ShortArray, frames: Int) {
        var frame = 0
        while (frame < frames) {
            val targetFrame = (inputHead + inputSize + frame) % INPUT_RING_FRAMES
            var channel = 0
            while (channel < channelCount) {
                inputRing[targetFrame * channelCount + channel] =
                    source[frame * channelCount + channel]
                channel++
            }
            frame++
        }
        inputSize += frames
        totalSourceFramesRead += frames
    }

    private fun discardInputBefore(frameIndex: Long) {
        val discard = min(
            (frameIndex - firstInputFrame).coerceAtLeast(0L),
            inputSize.toLong(),
        ).toInt()
        if (discard <= 0) return
        inputHead = (inputHead + discard) % INPUT_RING_FRAMES
        inputSize -= discard
        firstInputFrame += discard
        if (inputSize == 0) inputHead = 0
    }

    private fun inputSample(frameIndex: Long, channel: Int): Short {
        val relative = frameIndex - firstInputFrame
        check(relative in 0 until inputSize.toLong()) {
            "Source frame $frameIndex is outside the retained WSOLA window"
        }
        val frame = (inputHead + relative.toInt()) % INPUT_RING_FRAMES
        return inputRing[frame * channelCount + channel]
    }

    private fun advanceRatioRamp(generatedFrames: Int) {
        if (rampFramesRemaining <= 0L) return
        val advanced = min(rampFramesRemaining, generatedFrames.toLong())
        currentRatio = (currentRatio + rampStepPerFrame * advanced)
            .coerceIn(MIN_TEMPO_RATIO, MAX_TEMPO_RATIO)
        rampFramesRemaining -= advanced
        if (rampFramesRemaining == 0L) {
            currentRatio = 1.0
            rampStepPerFrame = 0.0
        }
    }

    private fun clampRatio(ratio: Double): Double {
        require(ratio.isFinite()) { "Tempo ratio must be finite" }
        return ratio.coerceIn(MIN_TEMPO_RATIO, MAX_TEMPO_RATIO)
    }

    companion object {
        const val MIN_TEMPO_RATIO = 0.97
        const val MAX_TEMPO_RATIO = 1.03

        private const val WINDOW_MS = 40
        private const val SEARCH_MS = 8
        private const val MIN_WINDOW_FRAMES = 64
        private const val DEFAULT_UNITY_RAMP_MS = 2_000L
        private const val MIN_SAMPLE_RATE = 8_000
        private const val MAX_SAMPLE_RATE = 192_000
        private const val SEARCH_STEPS_PER_SECOND = 4_000
        private const val CORRELATION_FRAME_STEP = 2
        private const val MIN_CORRELATION_ENERGY = 1.0
        private const val INPUT_RING_FRAMES = 32_768
        private const val OUTPUT_RING_FRAMES = 16_384
        private const val SOURCE_BLOCK_FRAMES = 1_024
    }
}
