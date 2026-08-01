package com.mewsify.app.smartmix

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import java.nio.ByteOrder

internal data class DeckFormat(
    val sampleRate: Int,
    val channelCount: Int,
    val pcmEncoding: Int,
)

internal class DecoderDeck(
    val url: String,
    val queueIndex: Int,
) {
    private val extractor = MediaExtractor()
    private var codec: MediaCodec? = null
    private val pcm = ShortPcmQueue()
    private var inputEnded = false
    private var outputEnded = false
    private var analyzer: PcmSignalAnalyzer? = null
    private var rhythmAnalyzer: PcmRhythmAnalyzer? = null
    private var chromaAnalyzer: PcmChromaAnalyzer? = null
    private var cueOutAnalysis = UNAVAILABLE_CUE_OUT
    private val outputInfo = MediaCodec.BufferInfo()
    private var decodeScratch = ShortArray(INITIAL_DECODE_SAMPLES)
    private var analysisPrepared = false
    private var analysisFinalized = false
    private var analysisTargetFrames = Long.MAX_VALUE
    private var analysisFramesDecoded = 0L
    private var playbackFramesRead = 0L
    private var pendingSeekUs: Long? = null

    var format: DeckFormat? = null
        private set
    var durationUs: Long = 0L
        private set

    val bufferedFrames: Int
        get() = pcm.sizeSamples / (format?.channelCount ?: 1)
    val ended: Boolean
        get() = outputEnded && pcm.sizeSamples == 0
    val analysis: SignalAnalysis
        get() = analyzer?.snapshot(analysisPrepared) ?: UNAVAILABLE_ANALYSIS
    val rhythm: RhythmAnalysis
        get() = rhythmAnalyzer?.snapshot() ?: UNAVAILABLE_RHYTHM
    val key: KeyAnalysis
        get() = chromaAnalyzer?.snapshot() ?: UNAVAILABLE_KEY
    val cueOut: CueOutAnalysis
        get() = cueOutAnalysis
    val playbackPositionUs: Long
        get() = playbackFramesRead * 1_000_000L / (format?.sampleRate ?: 1)

    fun prepare() {
        try {
            extractor.setDataSource(url, mapOf("User-Agent" to "Mewsify/1.0"))
            val track = (0 until extractor.trackCount).firstOrNull { index ->
                extractor.getTrackFormat(index).getString(MediaFormat.KEY_MIME)
                    ?.startsWith("audio/") == true
            } ?: error("No audio track in media")
            extractor.selectTrack(track)
            val sourceFormat = extractor.getTrackFormat(track)
            val mime = sourceFormat.getString(MediaFormat.KEY_MIME)
                ?: error("Audio track has no MIME type")
            durationUs = sourceFormat.longOrDefault(MediaFormat.KEY_DURATION, 0L)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                sourceFormat.setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            }
            codec = MediaCodec.createDecoderByType(mime).also {
                it.configure(sourceFormat, null, null, 0)
                it.start()
            }
            prime()
            prebufferAnalysis()
            cueOutAnalysis = PcmCueOutAnalyzer.analyze(url, durationUs)
        } catch (failure: Throwable) {
            release()
            throw failure
        }
    }

    private fun prime() {
        repeat(200) {
            decodeStep(10_000L)
            if (format != null && (pcm.sizeSamples > 0 || outputEnded)) return
        }
        error("Decoder did not produce an output format")
    }

    /** Decodes a bounded prefix while retaining every frame in the playback queue. */
    private fun prebufferAnalysis() {
        val deckFormat = format ?: return
        val durationFrames = if (durationUs > 0L) {
            durationUs * deckFormat.sampleRate / 1_000_000L
        } else {
            Long.MAX_VALUE
        }
        val targetFrames = minOf(
            deckFormat.sampleRate.toLong() * ANALYSIS_PREBUFFER_SECONDS,
            durationFrames,
        ).coerceAtLeast(1L)
        analysisTargetFrames = targetFrames
        val deadline = android.os.SystemClock.elapsedRealtime() + ANALYSIS_PREBUFFER_TIMEOUT_MS
        var idlePasses = 0
        while (!outputEnded && bufferedFrames.toLong() < targetFrames &&
            android.os.SystemClock.elapsedRealtime() < deadline
        ) {
            if (decodeStep(10_000L)) idlePasses = 0 else idlePasses++
            if (idlePasses >= MAX_PREBUFFER_IDLE_PASSES) break
        }
        analysisPrepared = outputEnded || bufferedFrames.toLong() >= targetFrames
        finalizePreparationAnalysisIfReady()
    }

    private fun finalizePreparationAnalysisIfReady() {
        if (!analysisPrepared || analysisFinalized) return
        if (outputEnded) analyzer?.finish()
        rhythmAnalyzer?.finishPreparation(complete = true)
        chromaAnalyzer?.finishPreparation(complete = true)
        analysisFinalized = true
    }

    fun fill(targetFrames: Int) {
        val channels = format?.channelCount ?: 1
        var idlePasses = 0
        while (!outputEnded && pcm.sizeSamples / channels < targetFrames && idlePasses < 8) {
            if (decodeStep(0L)) idlePasses = 0 else idlePasses++
        }
    }

    private fun decodeStep(timeoutUs: Long): Boolean {
        val decoder = codec ?: return false
        var progressed = false
        if (!inputEnded) {
            val inputIndex = decoder.dequeueInputBuffer(timeoutUs)
            if (inputIndex >= 0) {
                val input = decoder.getInputBuffer(inputIndex) ?: error("Missing codec input buffer")
                val size = extractor.readSampleData(input, 0)
                if (size < 0) {
                    decoder.queueInputBuffer(
                        inputIndex, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    )
                    inputEnded = true
                } else {
                    decoder.queueInputBuffer(inputIndex, 0, size, extractor.sampleTime, 0)
                    extractor.advance()
                }
                progressed = true
            }
        }

        val info = outputInfo
        when (val outputIndex = decoder.dequeueOutputBuffer(info, timeoutUs)) {
            MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                acceptOutputFormat(decoder.outputFormat)
                progressed = true
            }
            MediaCodec.INFO_TRY_AGAIN_LATER -> Unit
            else -> if (outputIndex >= 0) {
                val output = decoder.getOutputBuffer(outputIndex)
                if (info.size > 0 && output != null) {
                    if (format == null) acceptOutputFormat(decoder.outputFormat)
                    val deckFormat = format ?: error("Decoded format unavailable")
                    val bytesPerFrame = deckFormat.channelCount * 2
                    var byteOffset = info.offset
                    var byteSize = info.size - (info.size % bytesPerFrame)
                    val seekTarget = pendingSeekUs
                    if (seekTarget != null && byteSize > 0) {
                        val frameCount = byteSize / bytesPerFrame
                        val bufferEndUs = info.presentationTimeUs +
                            frameCount.toLong() * 1_000_000L / deckFormat.sampleRate
                        if (bufferEndUs <= seekTarget) {
                            byteSize = 0
                        } else {
                            val deltaUs = (seekTarget - info.presentationTimeUs).coerceAtLeast(0L)
                            val skipFrames = minOf(
                                frameCount.toLong(),
                                (deltaUs * deckFormat.sampleRate + 999_999L) / 1_000_000L,
                            ).toInt()
                            byteOffset += skipFrames * bytesPerFrame
                            byteSize -= skipFrames * bytesPerFrame
                            pendingSeekUs = null
                        }
                    }
                    if (byteSize > 0) {
                        val copy = output.duplicate().order(ByteOrder.LITTLE_ENDIAN)
                        copy.position(byteOffset)
                        copy.limit(byteOffset + byteSize)
                        val sampleCount = byteSize / 2
                        if (decodeScratch.size < sampleCount) {
                            decodeScratch = ShortArray(nextPowerOfTwo(sampleCount))
                        }
                        copy.asShortBuffer().get(decodeScratch, 0, sampleCount)
                        analyzer?.process(decodeScratch, sampleCount)
                        rhythmAnalyzer?.process(decodeScratch, sampleCount)
                        chromaAnalyzer?.process(decodeScratch, sampleCount)
                        val decodedFrames = sampleCount / deckFormat.channelCount
                        analysisFramesDecoded += decodedFrames
                        if (analysisFramesDecoded >= analysisTargetFrames) {
                            analysisPrepared = true
                            finalizePreparationAnalysisIfReady()
                        }
                        pcm.write(decodeScratch, sampleCount)
                    }
                }
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                    outputEnded = true
                    pendingSeekUs = null
                    analysisPrepared = true
                    finalizePreparationAnalysisIfReady()
                }
                decoder.releaseOutputBuffer(outputIndex, false)
                progressed = true
            }
        }
        return progressed
    }

    private fun acceptOutputFormat(mediaFormat: MediaFormat) {
        val sampleRate = mediaFormat.intOrDefault(MediaFormat.KEY_SAMPLE_RATE, 0)
        val channels = mediaFormat.intOrDefault(MediaFormat.KEY_CHANNEL_COUNT, 0)
        val encoding = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            mediaFormat.intOrDefault(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
        } else {
            AudioFormat.ENCODING_PCM_16BIT
        }
        require(sampleRate > 0 && channels in 1..2) {
            "Unsupported decoded format: sampleRate=$sampleRate channels=$channels"
        }
        require(encoding == AudioFormat.ENCODING_PCM_16BIT) {
            "Unsupported PCM encoding $encoding; PCM16 is required"
        }
        val discovered = DeckFormat(sampleRate, channels, encoding)
        val previous = format
        require(previous == null || previous == discovered) {
            "Decoded format changed from $previous to $discovered"
        }
        format = discovered
        if (analyzer == null) analyzer = PcmSignalAnalyzer(sampleRate, channels)
        if (rhythmAnalyzer == null) rhythmAnalyzer = PcmRhythmAnalyzer(sampleRate, channels)
        if (chromaAnalyzer == null) chromaAnalyzer = PcmChromaAnalyzer(sampleRate, channels)
    }

    private fun nextPowerOfTwo(value: Int): Int {
        var capacity = INITIAL_DECODE_SAMPLES
        while (capacity < value) capacity *= 2
        return capacity
    }

    fun readFrames(destination: ShortArray, frameCount: Int): Int {
        val channels = format?.channelCount ?: return 0
        val frames = pcm.read(destination, frameCount * channels) / channels
        playbackFramesRead += frames
        return frames
    }

    /** Uses retained prepare-time PCM when possible instead of decoding the prefix again. */
    fun positionForPlayback(positionUs: Long) {
        val deckFormat = format ?: return
        val requestedFrame = positionUs.coerceAtLeast(0L) * deckFormat.sampleRate / 1_000_000L
        if (requestedFrame == 0L && playbackFramesRead == 0L) return
        if (playbackFramesRead == 0L && requestedFrame <= bufferedFrames.toLong()) {
            pcm.discard((requestedFrame * deckFormat.channelCount).toInt())
            playbackFramesRead = requestedFrame
            return
        }
        seekTo(positionUs)
    }

    fun seekTo(positionUs: Long): Long {
        val decoder = codec ?: return playbackPositionUs
        val safePositionUs = positionUs.coerceIn(0L, durationUs.takeIf { it > 0L } ?: Long.MAX_VALUE)
        extractor.seekTo(safePositionUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        decoder.flush()
        pcm.clear()
        inputEnded = false
        outputEnded = false
        pendingSeekUs = safePositionUs
        playbackFramesRead = 0L
        prime()
        playbackFramesRead = safePositionUs * (format?.sampleRate ?: 0) / 1_000_000L
        return playbackPositionUs
    }

    fun release() {
        pcm.clear()
        runCatching { codec?.stop() }
        runCatching { codec?.release() }
        codec = null
        runCatching { extractor.release() }
    }

    private fun MediaFormat.intOrDefault(key: String, default: Int): Int =
        if (containsKey(key)) getInteger(key) else default

    private fun MediaFormat.longOrDefault(key: String, default: Long): Long =
        if (containsKey(key)) getLong(key) else default

    companion object {
        private const val ANALYSIS_PREBUFFER_SECONDS = 9L
        private const val ANALYSIS_PREBUFFER_TIMEOUT_MS = 3_000L
        private const val MAX_PREBUFFER_IDLE_PASSES = 100
        private const val INITIAL_DECODE_SAMPLES = 16_384
        private val UNAVAILABLE_ANALYSIS = SignalAnalysis(
            loudnessLufs = null,
            truePeakDbfs = null,
            cueInMs = 0L,
            confidence = 0.0,
            cueConfidence = 0.0,
            reliable = false,
            analyzedMs = 0L,
        )
        private val UNAVAILABLE_RHYTHM = RhythmAnalysis(
            bpm = null,
            beatPeriodMs = null,
            firstBeatMs = null,
            confidence = 0.0,
            reliable = false,
            analyzedMs = 0L,
        )
        private val UNAVAILABLE_KEY = KeyAnalysis(
            pitchClass = null,
            mode = null,
            keyName = null,
            confidence = 0.0,
            reliable = false,
            analyzedMs = 0L,
        )
        private val UNAVAILABLE_CUE_OUT = CueOutAnalysis(
            cueOutMs = null,
            confidence = 0.0,
            reliable = false,
            trailingSilenceMs = 0L,
            fadeDetected = false,
            analyzedMs = 0L,
        )
    }
}
private class ShortPcmQueue(initialCapacity: Int = 16_384) {
    private var values = ShortArray(initialCapacity)
    private var head = 0
    var sizeSamples: Int = 0
        private set

    fun write(source: ShortArray, sampleCount: Int = source.size) {
        val count = sampleCount.coerceIn(0, source.size)
        ensureCapacity(sizeSamples + count)
        var tail = (head + sizeSamples) % values.size
        var index = 0
        while (index < count) {
            values[tail] = source[index]
            tail = (tail + 1) % values.size
            index++
        }
        sizeSamples += count
    }

    fun read(destination: ShortArray, requestedSamples: Int): Int {
        val count = minOf(requestedSamples, sizeSamples, destination.size)
        for (index in 0 until count) {
            destination[index] = values[head]
            head = (head + 1) % values.size
        }
        sizeSamples -= count
        if (sizeSamples == 0) head = 0
        return count
    }

    fun discard(requestedSamples: Int): Int {
        val count = minOf(requestedSamples.coerceAtLeast(0), sizeSamples)
        head = (head + count) % values.size
        sizeSamples -= count
        if (sizeSamples == 0) head = 0
        return count
    }

    fun clear() {
        head = 0
        sizeSamples = 0
    }

    private fun ensureCapacity(required: Int) {
        if (required <= values.size) return
        var capacity = values.size
        while (capacity < required) capacity *= 2
        val replacement = ShortArray(capacity)
        for (index in 0 until sizeSamples) {
            replacement[index] = values[(head + index) % values.size]
        }
        values = replacement
        head = 0
    }
}
