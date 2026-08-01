package com.mewsify.app.smartmix

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.nio.ByteOrder
import java.util.concurrent.ExecutionException
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

internal data class CueOutAnalysis(
    val cueOutMs: Long?,
    val confidence: Double,
    val reliable: Boolean,
    val trailingSilenceMs: Long,
    val fadeDetected: Boolean,
    val analyzedMs: Long,
)

internal object PcmCueOutAnalyzer {
    private const val DEADLINE_MS = 1_500L
    private const val TAIL_US = 15_000_000L
    private const val WINDOW_US = 50_000L
    private const val DEQUEUE_US = 5_000L
    private const val MIN_SILENCE_MS = 300L

    private val unavailable = CueOutAnalysis(null, 0.0, false, 0L, false, 0L)

    fun analyze(url: String, durationUs: Long): CueOutAnalysis {
        if (url.isBlank() || durationUs <= 0L) return unavailable
        val task = FutureTask { analyzeInternal(url, durationUs) }
        Thread(task, "pcm-cue-out-analyzer").apply {
            isDaemon = true
            start()
        }
        return try {
            task.get(DEADLINE_MS, TimeUnit.MILLISECONDS)
        } catch (_: TimeoutException) {
            task.cancel(true)
            unavailable
        } catch (_: InterruptedException) {
            task.cancel(true)
            Thread.currentThread().interrupt()
            unavailable
        } catch (_: ExecutionException) {
            unavailable
        }
    }

    private fun analyzeInternal(url: String, durationUs: Long): CueOutAnalysis {
        val deadlineNs = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(DEADLINE_MS)
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var codecStarted = false
        try {
            checkDeadline(deadlineNs)
            extractor.setDataSource(url, emptyMap())
            checkDeadline(deadlineNs)

            val track = (0 until extractor.trackCount).firstOrNull { index ->
                extractor.getTrackFormat(index).getString(MediaFormat.KEY_MIME)
                    ?.startsWith("audio/") == true
            } ?: return unavailable
            val inputFormat = extractor.getTrackFormat(track)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: return unavailable
            val formatDurationUs = if (inputFormat.containsKey(MediaFormat.KEY_DURATION)) {
                inputFormat.getLong(MediaFormat.KEY_DURATION)
            } else {
                durationUs
            }
            if (formatDurationUs <= 0L) return unavailable

            val effectiveDurationUs = min(durationUs, formatDurationUs)
            if (effectiveDurationUs <= 0L) return unavailable
            val intendedStartUs = max(0L, effectiveDurationUs - TAIL_US)
            extractor.selectTrack(track)
            extractor.seekTo(intendedStartUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(inputFormat, null, null, 0)
            codec.start()
            codecStarted = true

            val accumulator = PcmAccumulator(intendedStartUs, effectiveDurationUs)
            val info = MediaCodec.BufferInfo()
            var inputEos = false
            var outputEos = false
            var pcmFormat: PcmFormat? = null

            while (!outputEos) {
                checkDeadline(deadlineNs)
                if (!inputEos) {
                    val inputIndex = codec.dequeueInputBuffer(DEQUEUE_US)
                    if (inputIndex >= 0) {
                        val inputBuffer = codec.getInputBuffer(inputIndex)
                            ?: throw IllegalStateException("Decoder input buffer unavailable")
                        val size = extractor.readSampleData(inputBuffer, 0)
                        if (size < 0) {
                            codec.queueInputBuffer(
                                inputIndex,
                                0,
                                0,
                                effectiveDurationUs,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputEos = true
                        } else {
                            val sampleTimeUs = extractor.sampleTime
                            codec.queueInputBuffer(inputIndex, 0, size, sampleTimeUs, 0)
                            extractor.advance()
                        }
                    }
                }

                when (val outputIndex = codec.dequeueOutputBuffer(info, DEQUEUE_US)) {
                    MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        pcmFormat = readPcmFormat(codec.outputFormat)
                            ?: return unavailable
                    }
                    MediaCodec.INFO_TRY_AGAIN_LATER -> Unit
                    else -> if (outputIndex >= 0) {
                        try {
                            if (info.size > 0) {
                                val format = pcmFormat ?: return unavailable
                                val output = codec.getOutputBuffer(outputIndex)
                                    ?: return unavailable
                                accumulator.add(output, info, format)
                            }
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                                outputEos = true
                            }
                        } finally {
                            codec.releaseOutputBuffer(outputIndex, false)
                        }
                    }
                }
            }
            return accumulator.finish(reachedEos = outputEos)
        } catch (_: Exception) {
            return unavailable
        } finally {
            if (codec != null) {
                if (codecStarted) runCatching { codec.stop() }
                runCatching { codec.release() }
            }
            runCatching { extractor.release() }
        }
    }

    private fun checkDeadline(deadlineNs: Long) {
        if (Thread.currentThread().isInterrupted || System.nanoTime() >= deadlineNs) {
            throw InterruptedException("Cue-out analysis deadline exceeded")
        }
    }

    private fun readPcmFormat(format: MediaFormat): PcmFormat? {
        if (!format.containsKey(MediaFormat.KEY_SAMPLE_RATE) ||
            !format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)
        ) return null
        val sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        val channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        val encoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
            format.getInteger(MediaFormat.KEY_PCM_ENCODING)
        } else {
            AudioFormat.ENCODING_PCM_16BIT
        }
        if (sampleRate <= 0 || channels !in 1..2 ||
            encoding != AudioFormat.ENCODING_PCM_16BIT
        ) return null
        return PcmFormat(sampleRate, channels)
    }

    private data class PcmFormat(val sampleRate: Int, val channels: Int)

    private class PcmAccumulator(
        private val startUs: Long,
        private val durationUs: Long,
    ) {
        private val windows = HashMap<Int, Window>()
        private var firstFrameUs = Long.MAX_VALUE
        private var lastFrameEndUs = Long.MIN_VALUE
        private var sampleRate = 0
        private var channels = 0

        fun add(buffer: java.nio.ByteBuffer, info: MediaCodec.BufferInfo, format: PcmFormat) {
            if (sampleRate != 0 && (sampleRate != format.sampleRate || channels != format.channels)) {
                throw IllegalArgumentException("PCM format changed during analysis")
            }
            sampleRate = format.sampleRate
            channels = format.channels
            val bytesPerFrame = channels * 2
            val frameCount = info.size / bytesPerFrame
            if (frameCount <= 0) return

            val pcm = buffer.duplicate().order(ByteOrder.LITTLE_ENDIAN)
            val dataStart = info.offset
            val dataEnd = info.offset + frameCount * bytesPerFrame
            if (dataStart < 0 || dataEnd > pcm.capacity()) {
                throw IllegalArgumentException("Invalid decoder output range")
            }
            pcm.position(dataStart)
            pcm.limit(dataEnd)

            for (frame in 0 until frameCount) {
                val frameUs = info.presentationTimeUs +
                    frame.toLong() * 1_000_000L / sampleRate
                if (frameUs < startUs) {
                    pcm.position(pcm.position() + bytesPerFrame)
                    continue
                }
                if (frameUs >= durationUs) break
                val bucket = ((frameUs - startUs) / WINDOW_US).toInt()
                val window = windows.getOrPut(bucket) { Window(bucket) }
                repeat(channels) {
                    val value = pcm.short.toInt()
                    window.sumSquares += value.toDouble() * value.toDouble()
                    window.peak = max(window.peak, abs(value))
                    window.samples++
                }
                firstFrameUs = min(firstFrameUs, frameUs)
                lastFrameEndUs = max(
                    lastFrameEndUs,
                    frameUs + 1_000_000L / sampleRate,
                )
            }
        }

        fun finish(reachedEos: Boolean): CueOutAnalysis {
            if (!reachedEos || sampleRate <= 0 || windows.isEmpty() ||
                firstFrameUs == Long.MAX_VALUE || lastFrameEndUs == Long.MIN_VALUE
            ) return unavailable

            val analyzedMs = max(0L, (lastFrameEndUs - firstFrameUs) / 1_000L)
            val expectedMs = max(1L, (durationUs - startUs) / 1_000L)
            val completeTail = lastFrameEndUs >= durationUs - 250_000L
            val enoughAudio = analyzedMs >= min(1_000L, expectedMs)
            if (!completeTail || !enoughAudio) {
                return CueOutAnalysis(null, 0.0, false, 0L, false, analyzedMs)
            }

            val ordered = windows.values.sortedBy { it.index }
            val minSamples = max(1, sampleRate * channels / 100)
            var firstSilentPosition = ordered.size
            for (position in ordered.indices.reversed()) {
                val window = ordered[position]
                if (window.samples < minSamples || !window.isAbsoluteSilence()) break
                if (position < ordered.lastIndex &&
                    ordered[position + 1].index != window.index + 1
                ) break
                firstSilentPosition = position
            }

            val silenceStartUs = if (firstSilentPosition < ordered.size) {
                startUs + ordered[firstSilentPosition].index * WINDOW_US
            } else {
                durationUs
            }
            val trailingSilenceMs = if (firstSilentPosition < ordered.size) {
                max(0L, (durationUs - silenceStartUs) / 1_000L)
            } else {
                0L
            }
            val beforeSilence = ordered.subList(0, firstSilentPosition)
            val referenceRms = percentile(
                beforeSilence.takeLast(200).map { it.rms }.filter { it > 0.0 },
                0.70,
            )
            val silentRms = if (firstSilentPosition < ordered.size) {
                ordered.subList(firstSilentPosition, ordered.size)
                    .map { it.rms }
                    .average()
            } else {
                0.0
            }
            val relativeEvidence = referenceRms >= 0.01 &&
                (silentRms == 0.0 || silentRms <= referenceRms * 0.08)
            val hasCue = trailingSilenceMs >= MIN_SILENCE_MS && relativeEvidence
            val fadeDetected = detectFade(beforeSilence, referenceRms)
            val coverage = (analyzedMs.toDouble() / expectedMs).coerceIn(0.0, 1.0)
            val confidence = when {
                hasCue -> {
                    val contrast = if (silentRms <= 0.0) 1.0 else {
                        (log10(referenceRms / silentRms) / 2.0).coerceIn(0.0, 1.0)
                    }
                    (0.55 + 0.20 * coverage + 0.15 * contrast +
                        min(0.10, trailingSilenceMs / 10_000.0)).coerceIn(0.0, 1.0)
                }
                trailingSilenceMs > 0L -> 0.55 * coverage
                else -> 0.80 * coverage
            }
            return CueOutAnalysis(
                cueOutMs = if (hasCue) silenceStartUs / 1_000L else null,
                confidence = confidence,
                reliable = true,
                trailingSilenceMs = trailingSilenceMs,
                fadeDetected = fadeDetected,
                analyzedMs = analyzedMs,
            )
        }

        private fun detectFade(beforeSilence: List<Window>, referenceRms: Double): Boolean {
            if (beforeSilence.size < 20 || referenceRms < 0.01) return false
            val tail = beforeSilence.takeLast(min(40, beforeSilence.size))
            if (tail.zipWithNext().any { (a, b) -> b.index != a.index + 1 }) return false
            val edgeSize = min(5, tail.size / 4)
            val opening = tail.take(edgeSize).map { it.rms }.average()
            val closing = tail.takeLast(edgeSize).map { it.rms }.average()
            if (opening <= 0.0 || closing <= 0.0) return false
            val dropDb = 20.0 * log10(opening / closing)
            val descending = tail.zipWithNext().count { (a, b) ->
                b.db <= a.db + 1.5
            }.toDouble() / (tail.size - 1)
            return dropDb >= 12.0 && descending >= 0.70 && closing <= referenceRms * 0.30
        }

        private fun percentile(values: List<Double>, fraction: Double): Double {
            if (values.isEmpty()) return 0.0
            val sorted = values.sorted()
            val index = ((sorted.size - 1) * fraction).toInt()
            return sorted[index]
        }
    }

    private class Window(val index: Int) {
        var sumSquares = 0.0
        var peak = 0
        var samples = 0

        val rms: Double
            get() = if (samples == 0) 0.0 else sqrt(sumSquares / samples) / 32_768.0

        val db: Double
            get() = if (rms <= 0.0) -120.0 else 20.0 * log10(rms)

        fun isAbsoluteSilence(): Boolean {
            val normalizedPeak = peak / 32_768.0
            return rms <= 0.0015 && normalizedPeak <= 0.004
        }
    }
}
