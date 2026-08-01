package com.mewsify.app.smartmix

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Stateful PCM16 sample-rate/channel normalizer for one decoder stream.
 *
 * A fixed-size ring and a windowed-sinc polyphase bank keep memory bounded. The
 * rational phase accumulator determines output frame count without cumulative
 * floating-point drift. A 32-tap Blackman-windowed low-pass is intentionally a
 * quality/CPU compromise: it is suitable for music and suppresses aliases when
 * downsampling, but is not an offline mastering-grade resampler.
 */
internal class StreamingPcm16Converter(
    private val deck: DecoderDeck,
    val sourceFormat: DeckFormat,
    val outputFormat: DeckFormat,
) {
    private val sourceChannels = sourceFormat.channelCount
    private val outputChannels = outputFormat.channelCount
    private val ring = ShortArray(RING_FRAMES * sourceChannels)
    private val decodeScratch = ShortArray(DECODE_BLOCK_FRAMES * sourceChannels)
    private val coefficients = buildCoefficientBank()

    private var ringHead = 0
    private var ringFrames = 0
    private var firstRingFrame = 0L
    private var sourceFramesRead = 0L
    private var phaseNumerator = 0L

    val active: Boolean
        get() = sourceFormat.sampleRate != outputFormat.sampleRate ||
            sourceChannels != outputChannels

    val ended: Boolean
        get() {
            if (!deck.ended) return false
            val center = phaseNumerator / outputFormat.sampleRate.toLong()
            return center >= sourceFramesRead
        }

    val bufferedOutputFrames: Int
        get() {
            val sourceBuffered = ringFrames.toLong() + deck.bufferedFrames.toLong()
            return (sourceBuffered * outputFormat.sampleRate / sourceFormat.sampleRate)
                .coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        }

    init {
        require(sourceFormat.sampleRate > 0 && outputFormat.sampleRate > 0)
        require(sourceChannels in 1..2 && outputChannels in 1..2)
    }

    fun reset() {
        ringHead = 0
        ringFrames = 0
        firstRingFrame = 0L
        sourceFramesRead = 0L
        phaseNumerator = 0L
    }

    /** Returns every requested frame when source look-ahead is available. */
    fun readFrames(destination: ShortArray, requestedFrames: Int): Int {
        require(requestedFrames >= 0)
        require(destination.size >= requestedFrames * outputChannels)
        if (sourceFormat.sampleRate == outputFormat.sampleRate) {
            return readChannelConverted(destination, requestedFrames)
        }
        var produced = 0
        while (produced < requestedFrames) {
            val center = phaseNumerator / outputFormat.sampleRate.toLong()
            val firstNeeded = center - LEFT_TAPS
            discardBefore(firstNeeded.coerceAtLeast(0L))
            val lastNeeded = center + RIGHT_TAPS
            if (!ensureAvailable(lastNeeded)) break
            if (deck.ended && center >= sourceFramesRead) break

            val remainder = phaseNumerator % outputFormat.sampleRate.toLong()
            val phase = ((remainder * PHASE_COUNT) / outputFormat.sampleRate)
                .toInt().coerceIn(0, PHASE_COUNT - 1)
            val destinationIndex = produced * outputChannels
            if (sourceChannels == 1) {
                val mono = filteredSample(center, phase, 0)
                destination[destinationIndex] = mono
                if (outputChannels == 2) destination[destinationIndex + 1] = mono
            } else if (outputChannels == 1) {
                val left = filteredValue(center, phase, 0)
                val right = filteredValue(center, phase, 1)
                destination[destinationIndex] = pcm16((left + right) * 0.5)
            } else {
                destination[destinationIndex] = filteredSample(center, phase, 0)
                destination[destinationIndex + 1] = filteredSample(center, phase, 1)
            }
            phaseNumerator += sourceFormat.sampleRate.toLong()
            produced++
        }
        return produced
    }

    private fun readChannelConverted(destination: ShortArray, requestedFrames: Int): Int {
        deck.fill(requestedFrames * 2)
        val frames = deck.readFrames(decodeScratch, requestedFrames)
        var frame = 0
        while (frame < frames) {
            val sourceIndex = frame * sourceChannels
            val destinationIndex = frame * outputChannels
            if (sourceChannels == 1) {
                val mono = decodeScratch[sourceIndex]
                destination[destinationIndex] = mono
                if (outputChannels == 2) destination[destinationIndex + 1] = mono
            } else {
                val left = decodeScratch[sourceIndex]
                val right = decodeScratch[sourceIndex + 1]
                if (outputChannels == 1) {
                    destination[destinationIndex] = ((left.toInt() + right.toInt()) / 2).toShort()
                } else {
                    destination[destinationIndex] = left
                    destination[destinationIndex + 1] = right
                }
            }
            frame++
        }
        return frames
    }

    private fun ensureAvailable(requiredFrame: Long): Boolean {
        while (sourceFramesRead <= requiredFrame && !deck.ended) {
            val room = RING_FRAMES - ringFrames
            if (room == 0) return false
            deck.fill(minOf(DECODE_BLOCK_FRAMES, room))
            val available = minOf(deck.bufferedFrames, room, DECODE_BLOCK_FRAMES)
            if (available == 0) return deck.ended
            val read = deck.readFrames(decodeScratch, available)
            if (read == 0) return deck.ended
            append(decodeScratch, read)
        }
        return sourceFramesRead > requiredFrame || deck.ended
    }

    private fun append(source: ShortArray, frames: Int) {
        var frame = 0
        while (frame < frames) {
            val tail = (ringHead + ringFrames) % RING_FRAMES
            val sourceOffset = frame * sourceChannels
            val targetOffset = tail * sourceChannels
            var channel = 0
            while (channel < sourceChannels) {
                ring[targetOffset + channel] = source[sourceOffset + channel]
                channel++
            }
            ringFrames++
            sourceFramesRead++
            frame++
        }
    }

    private fun discardBefore(frameIndex: Long) {
        val discard = minOf(
            (frameIndex - firstRingFrame).coerceAtLeast(0L),
            ringFrames.toLong(),
        ).toInt()
        if (discard == 0) return
        ringHead = (ringHead + discard) % RING_FRAMES
        ringFrames -= discard
        firstRingFrame += discard
        if (ringFrames == 0) ringHead = 0
    }

    private fun filteredSample(center: Long, phase: Int, channel: Int): Short =
        pcm16(filteredValue(center, phase, channel))

    private fun filteredValue(center: Long, phase: Int, channel: Int): Double {
        var sum = 0.0
        val coefficientOffset = phase * TAPS
        var tap = 0
        var sourceFrame = center - LEFT_TAPS
        while (tap < TAPS) {
            sum += sampleAt(sourceFrame, channel) * coefficients[coefficientOffset + tap]
            sourceFrame++
            tap++
        }
        return sum
    }

    private fun sampleAt(frameIndex: Long, channel: Int): Double {
        if (frameIndex < 0L || frameIndex >= sourceFramesRead) return 0.0
        val relative = frameIndex - firstRingFrame
        if (relative < 0L || relative >= ringFrames) return 0.0
        val frame = (ringHead + relative.toInt()) % RING_FRAMES
        return ring[frame * sourceChannels + channel].toDouble()
    }

    private fun pcm16(value: Double): Short = value.roundToInt()
        .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()

    private fun buildCoefficientBank(): DoubleArray {
        val bank = DoubleArray(PHASE_COUNT * TAPS)
        val rateRatio = outputFormat.sampleRate.toDouble() / sourceFormat.sampleRate
        val cutoff = minOf(1.0, rateRatio) * CUTOFF_HEADROOM
        var phase = 0
        while (phase < PHASE_COUNT) {
            val fraction = phase.toDouble() / PHASE_COUNT
            var sum = 0.0
            var tap = 0
            while (tap < TAPS) {
                val distance = tap - LEFT_TAPS - fraction
                val x = cutoff * distance
                val sinc = if (x == 0.0) 1.0 else sin(PI * x) / (PI * x)
                val window = BLACKMAN_A0 - BLACKMAN_A1 * cos(2.0 * PI * tap / (TAPS - 1)) +
                    BLACKMAN_A2 * cos(4.0 * PI * tap / (TAPS - 1))
                val coefficient = cutoff * sinc * window
                bank[phase * TAPS + tap] = coefficient
                sum += coefficient
                tap++
            }
            tap = 0
            while (tap < TAPS) {
                bank[phase * TAPS + tap] /= sum
                tap++
            }
            phase++
        }
        return bank
    }

    companion object {
        private const val TAPS = 32
        private const val LEFT_TAPS = 15
        private const val RIGHT_TAPS = 16
        private const val PHASE_COUNT = 1_024
        private const val RING_FRAMES = 4_096
        private const val DECODE_BLOCK_FRAMES = 1_024
        private const val CUTOFF_HEADROOM = 0.94
        private const val BLACKMAN_A0 = 0.42
        private const val BLACKMAN_A1 = 0.5
        private const val BLACKMAN_A2 = 0.08
    }
}
