package com.mewsify.app.smartmix

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.roundToLong
import kotlin.math.sin
import kotlin.math.tanh

internal class SmartMixEngine(
    context: Context,
    private val events: (Map<String, Any?>) -> Unit,
) {
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val workerThread = HandlerThread("MewsifySmartMix").apply { start() }
    private val worker = Handler(workerThread.looper)
    private val preparationThread = HandlerThread("MewsifySmartMixPrepare").apply { start() }
    private val preparationWorker = Handler(preparationThread.looper)

    private var primary: DecoderDeck? = null
    private var incoming: DecoderDeck? = null
    private var primaryConverter: StreamingPcm16Converter? = null
    private var incomingConverter: StreamingPcm16Converter? = null
    private var primaryTempo: PitchPreservingTempoProcessor? = null
    private var incomingTempo: PitchPreservingTempoProcessor? = null
    private val transitionPlanner = TransitionPlanner()
    private var audioTrack: AudioTrack? = null
    private var outputFormat: DeckFormat? = null
    private val primarySamples = ShortArray(CHUNK_FRAMES * MAX_CHANNELS)
    private val incomingSamples = ShortArray(CHUNK_FRAMES * MAX_CHANNELS)
    private val mixedSamples = ShortArray(CHUNK_FRAMES * MAX_CHANNELS)
    private val mixedFloat = FloatArray(CHUNK_FRAMES * MAX_CHANNELS)
    private var state = "idle"
    private var playing = false
    @Volatile private var disposed = false
    private var outputFrames = 0L
    private var positionBaseFrames = 0L
    private var audiblePositionBaseFrames = 0L
    private var playbackHeadWrapFrames = 0L
    private var lastRawPlaybackHead = 0L
    private var draining = false
    private var drainTargetFrame = 0L
    private var audibleQueueIndex: Int? = null
    private var audibleDurationUs = 0L
    private var pendingAudiblePromotion: PendingAudiblePromotion? = null
    private var transition: Transition? = null
    private var primaryAppliedGainDb = 0.0
    private var incomingAppliedGainDb = 0.0
    private var limiterGain = 1.0
    private var fallbackReason: String? = null
    private var lastError: String? = null
    private var focusState = "none"
    private var resumeAfterFocusGain = false
    private var ducked = false
    private var focusRequest: AudioFocusRequest? = null
    private var lastStatusAt = 0L
    private var deckEpoch = 0L
    @Volatile private var incomingPreparationGeneration = 0L
    private var preparationInFlight = false
    private var preparingQueueIndex: Int? = null

    private data class Transition(
        val startOutputFrame: Long,
        val durationFrames: Long,
        val incomingOffsetMs: Long,
        val requestedIncomingOffsetMs: Long,
        val targetIncomingGainDb: Double,
        val mode: TransitionMode,
        val confidence: Double,
        val tempoRatio: Double,
        val keyCompatibility: KeyCompatibility,
        val reason: String,
    )

    private data class PendingAudiblePromotion(
        val handoffOutputFrame: Long,
        val newPositionBaseFrames: Long,
        val queueIndex: Int,
        val durationUs: Long,
    )

    private data class PreparedIncoming(
        val deck: DecoderDeck,
        val converter: StreamingPcm16Converter?,
    )

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        worker.post { handleFocusChange(change) }
    }

    private val pump = object : Runnable {
        override fun run() {
            if (disposed) return
            if (playing) pumpAudio()
            emitStatusIfDue()
            worker.postDelayed(this, if (playing) 1L else STATUS_INTERVAL_MS)
        }
    }

    init {
        worker.post(pump)
    }
    fun preparePair(
        primaryUrl: String,
        primaryIndex: Int,
        secondaryUrl: String?,
        secondaryIndex: Int?,
        completion: Completion,
    ) = command(completion) {
        invalidateIncomingPreparation()
        deckEpoch++
        playing = false
        abandonFocus()
        releaseDecks()
        releaseAudioTrack()
        transition = null
        outputFrames = 0L
        positionBaseFrames = 0L
        audiblePositionBaseFrames = 0L
        resetPlaybackHeadTracking()
        draining = false
        drainTargetFrame = 0L
        pendingAudiblePromotion = null
        primaryAppliedGainDb = 0.0
        incomingAppliedGainDb = 0.0
        limiterGain = 1.0
        fallbackReason = null
        lastError = null
        state = "preparing"

        val preparedPrimary = DecoderDeck(primaryUrl, primaryIndex)
        try {
            preparedPrimary.prepare()
            primary = preparedPrimary
            outputFormat = preparedPrimary.format ?: error("Primary format unavailable")
            createAudioTrack(outputFormat!!)
            audibleQueueIndex = preparedPrimary.queueIndex
            audibleDurationUs = preparedPrimary.durationUs
            state = "ready"
        } catch (failure: Throwable) {
            preparedPrimary.release()
            state = "error"
            throw failure
        }

        if (!secondaryUrl.isNullOrBlank()) {
            tryPrepareIncoming(secondaryUrl, secondaryIndex ?: primaryIndex + 1)
        }
        diagnostics()
    }

    /**
     * Prepares only the incoming deck away from the mixer thread. Decoder and
     * network setup can take seconds; AudioTrack pumping must never wait for it.
     * Final ownership changes are serialized back onto [worker].
     */
    fun prepareNext(url: String, queueIndex: Int, completion: Completion) {
        if (disposed || !workerThread.isAlive || !preparationThread.isAlive) {
            completion(Result.failure(IllegalStateException("Smart Mix engine is disposed")))
            return
        }
        worker.post {
            val targetFormat = outputFormat
            if (disposed || primary == null || targetFormat == null) {
                completeOnMain(
                    completion,
                    Result.failure(IllegalStateException("Prepare a primary deck first")),
                )
                return@post
            }

            val generation = ++incomingPreparationGeneration
            val expectedDeckEpoch = deckEpoch
            preparationInFlight = true
            preparingQueueIndex = queueIndex
            emitStatusIfDue(force = true)

            preparationWorker.post preparation@{
                if (disposed || generation != incomingPreparationGeneration) {
                    completeOnMain(
                        completion,
                        Result.success(mapOf("prepared" to false, "superseded" to true)),
                    )
                    return@preparation
                }

                val candidate = DecoderDeck(url, queueIndex)
                val prepared = runCatching {
                    candidate.prepare()
                    val sourceFormat = candidate.format ?: error("Incoming format unavailable")
                    val converter = if (
                        sourceFormat.sampleRate != targetFormat.sampleRate ||
                        sourceFormat.channelCount != targetFormat.channelCount
                    ) {
                        StreamingPcm16Converter(candidate, sourceFormat, targetFormat)
                    } else {
                        null
                    }
                    PreparedIncoming(candidate, converter)
                }

                val posted = worker.post commit@{
                    if (disposed || generation != incomingPreparationGeneration ||
                        expectedDeckEpoch != deckEpoch
                    ) {
                        candidate.release()
                        completeOnMain(
                            completion,
                            Result.success(mapOf("prepared" to false, "superseded" to true)),
                        )
                        return@commit
                    }

                    preparationInFlight = false
                    preparingQueueIndex = null
                    prepared.fold(
                        onSuccess = { replacement ->
                            incoming?.release()
                            incoming = replacement.deck
                            incomingConverter = replacement.converter
                            incomingTempo = null
                            transition = null
                            incomingAppliedGainDb = 0.0
                            fallbackReason = null
                            completeOnMain(completion, Result.success(diagnostics()))
                        },
                        onFailure = { failure ->
                            candidate.release()
                            val message = failure.message ?: failure.javaClass.simpleName
                            fallbackReason = "Incoming deck unavailable: $message"
                            lastError = message
                            surfaceError(
                                "incoming_prepare_failed",
                                fallbackReason!!,
                                recoverable = true,
                            )
                            completeOnMain(completion, Result.failure(failure))
                        },
                    )
                    emitStatusIfDue(force = true)
                }
                if (!posted) {
                    candidate.release()
                    completeOnMain(
                        completion,
                        Result.failure(IllegalStateException("Smart Mix engine is disposed")),
                    )
                }
            }
        }
    }

    private fun invalidateIncomingPreparation() {
        incomingPreparationGeneration++
        preparationInFlight = false
        preparingQueueIndex = null
    }

    private fun completeOnMain(completion: Completion, result: Result<Map<String, Any?>>) {
        mainHandler.post { completion(result) }
    }

    /** Synchronous incoming preparation is used only before initial playback starts. */
    private fun tryPrepareIncoming(url: String, queueIndex: Int) {
        val candidate = DecoderDeck(url, queueIndex)
        try {
            candidate.prepare()
            val sourceFormat = candidate.format ?: error("Incoming format unavailable")
            val targetFormat = outputFormat ?: error("Output format unavailable")
            incoming = candidate
            incomingConverter = if (
                sourceFormat.sampleRate != targetFormat.sampleRate ||
                sourceFormat.channelCount != targetFormat.channelCount
            ) {
                StreamingPcm16Converter(candidate, sourceFormat, targetFormat)
            } else {
                null
            }
            incomingTempo = null
            fallbackReason = null
        } catch (failure: Throwable) {
            candidate.release()
            incoming = null
            incomingConverter = null
            incomingTempo = null
            transition = null
            fallbackReason = "Incoming deck unavailable: ${failure.message ?: failure.javaClass.simpleName}"
            surfaceError("incoming_prepare_failed", fallbackReason!!, recoverable = true)
        }
    }

    fun play(completion: Completion) = command(completion) {
        check(primary != null && audioTrack != null) { "Nothing is prepared" }
        if (requestFocus()) {
            audioTrack?.play()
            playing = true
            state = if (transition == null) "playing" else "transitioning"
        } else {
            state = "paused"
            error("Audio focus was denied")
        }
        diagnostics()
    }

    fun pause(completion: Completion) = command(completion) {
        pauseInternal(abandon = true)
        diagnostics()
    }

    fun seek(positionMs: Long, completion: Completion) = command(completion) {
        val deck = primary ?: error("Nothing is prepared")
        val wasPlaying = playing
        audioTrack?.pause()
        audioTrack?.flush()
        val actualPositionUs = deck.seekTo(positionMs.coerceAtLeast(0L) * 1_000L)
        primaryConverter?.reset()
        primaryTempo = null
        transition = null
        pendingAudiblePromotion = null
        incomingAppliedGainDb = 0.0
        limiterGain = 1.0
        incoming?.let { runCatching { it.seekTo(0L) } }
        incomingConverter?.reset()
        incomingTempo = null
        val sampleRate = outputFormat?.sampleRate ?: 1
        positionBaseFrames = actualPositionUs * sampleRate / 1_000_000L
        audiblePositionBaseFrames = positionBaseFrames
        outputFrames = 0L
        resetPlaybackHeadTracking()
        draining = false
        drainTargetFrame = 0L
        if (wasPlaying) audioTrack?.play()
        state = if (wasPlaying) "playing" else "paused"
        diagnostics()
    }
    fun setTransition(durationMs: Long, incomingOffsetMs: Long, completion: Completion) =
        command(completion) {
            check(durationMs > 0L) { "durationMs must be greater than zero" }
            val next = incoming ?: error("No incoming deck is prepared")
            val sampleRate = outputFormat?.sampleRate ?: error("Output format unavailable")
            val renderPositionMs = ((positionBaseFrames + outputFrames).coerceAtLeast(0L) *
                1_000L / sampleRate)
            val outgoingDurationMs = (primary?.durationUs ?: 0L) / 1_000L
            check(outgoingDurationMs > renderPositionMs) {
                "Outgoing duration is unavailable or already exhausted"
            }
            val plan = transitionPlanner.plan(
                TransitionPlanningRequest(
                    outgoingDurationMs = outgoingDurationMs,
                    outgoingPositionMs = renderPositionMs,
                    requestedDurationMs = durationMs,
                    explicitIncomingOffsetMs = incomingOffsetMs.coerceAtLeast(0L),
                    resourceHealthy = audioTrackUnderruns() == 0,
                    outgoingSignal = primary?.analysis,
                    incomingSignal = next.analysis,
                    outgoingRhythm = primary?.rhythm,
                    incomingRhythm = next.rhythm,
                    cueOut = primary?.cueOut,
                    outgoingKey = primary?.key,
                    incomingKey = next.key,
                )
            )
            next.positionForPlayback(plan.incomingOffsetMs * 1_000L)
            incomingConverter?.reset()
            incomingTempo = if (
                plan.mode == TransitionMode.MUSICAL &&
                abs(plan.tempoRatio - 1.0) >= MIN_TEMPO_DELTA
            ) {
                createTempoProcessor(next, incomingConverter, plan.tempoRatio)
            } else {
                null
            }
            incomingAppliedGainDb = 0.0
            val targetGainDb = calculateIncomingGainDb(primary?.analysis, next.analysis)
            val durationFrames = if (plan.mode == TransitionMode.HARD_CUT) {
                1L
            } else {
                (plan.durationMs * sampleRate / 1_000L).coerceAtLeast(1L)
            }
            val framesUntilStart = ((plan.outgoingStartMs - renderPositionMs)
                .coerceAtLeast(0L) * sampleRate / 1_000L)
            transition = Transition(
                startOutputFrame = outputFrames + framesUntilStart,
                durationFrames = durationFrames,
                incomingOffsetMs = plan.incomingOffsetMs,
                requestedIncomingOffsetMs = incomingOffsetMs.coerceAtLeast(0L),
                targetIncomingGainDb = targetGainDb,
                mode = plan.mode,
                confidence = plan.confidence,
                tempoRatio = plan.tempoRatio,
                keyCompatibility = plan.keyCompatibility,
                reason = plan.reason,
            )
            state = if (playing) "transitioning" else "ready"
            diagnostics()
        }

    fun cancelTransition(completion: Completion) = command(completion) {
        transition = null
        incomingAppliedGainDb = 0.0
        incoming?.let { runCatching { it.seekTo(0L) } }
        incomingConverter?.reset()
        incomingTempo = null
        state = if (playing) "playing" else if (primary == null) "idle" else "paused"
        diagnostics()
    }

    fun stop(completion: Completion) = command(completion) {
        playing = false
        resumeAfterFocusGain = false
        abandonFocus()
        audioTrack?.pause()
        audioTrack?.flush()
        primary?.seekTo(0L)
        primaryConverter?.reset()
        primaryTempo = null
        incoming?.let { runCatching { it.seekTo(0L) } }
        incomingConverter?.reset()
        incomingTempo = null
        transition = null
        pendingAudiblePromotion = null
        incomingAppliedGainDb = 0.0
        limiterGain = 1.0
        outputFrames = 0L
        positionBaseFrames = 0L
        audiblePositionBaseFrames = 0L
        resetPlaybackHeadTracking()
        draining = false
        drainTargetFrame = 0L
        audibleQueueIndex = primary?.queueIndex
        audibleDurationUs = primary?.durationUs ?: 0L
        state = if (primary == null) "idle" else "stopped"
        diagnostics()
    }

    fun getDiagnostics(completion: Completion) = command(completion) { diagnostics() }

    fun dispose(completion: Completion? = null) {
        if (!workerThread.isAlive) {
            completion?.invoke(Result.success(mapOf("disposed" to true)))
            return
        }
        worker.post {
            if (!disposed) {
                disposed = true
                invalidateIncomingPreparation()
                playing = false
                worker.removeCallbacksAndMessages(null)
                abandonFocus()
                releaseDecks()
                releaseAudioTrack()
                state = "disposed"
            }
            mainHandler.post {
                completion?.invoke(Result.success(mapOf("disposed" to true)))
            }
            preparationThread.quitSafely()
            workerThread.quitSafely()
        }
    }

    private fun command(completion: Completion, operation: () -> Map<String, Any?>) {
        if (disposed || !workerThread.isAlive) {
            completion(Result.failure(IllegalStateException("Smart Mix engine is disposed")))
            return
        }
        worker.post {
            try {
                val value = operation()
                emitStatusIfDue()
                mainHandler.post { completion(Result.success(value)) }
            } catch (failure: Throwable) {
                lastError = failure.message ?: failure.javaClass.simpleName
                surfaceError("command_failed", lastError!!, recoverable = primary != null)
                emitStatusIfDue()
                mainHandler.post { completion(Result.failure(failure)) }
            }
        }
    }

    private fun pauseInternal(abandon: Boolean) {
        playing = false
        audioTrack?.pause()
        state = if (primary == null) "idle" else "paused"
        if (abandon) {
            resumeAfterFocusGain = false
            abandonFocus()
        }
    }
    private fun pumpAudio() {
        try {
            updateAudiblePromotion()
            if (draining) {
                if (playbackHeadFrames() >= drainTargetFrame) completeDrain()
                return
            }
            val deck = primary ?: return
            val format = outputFormat ?: return
            val currentTransition = transition
            val next = incoming

            if (currentTransition == null || next == null) {
                val primaryFrames = readOutputFrames(
                    deck, primaryConverter, primaryTempo, primarySamples, CHUNK_FRAMES,
                )
                if (primaryFrames == 0) {
                    if (outputEnded(deck, primaryConverter, primaryTempo)) finishPlayback()
                    return
                }
                writeProcessedPrimary(primarySamples, primaryFrames, format.channelCount)
                return
            }

            if (outputFrames < currentTransition.startOutputFrame) {
                val framesUntilTransition = currentTransition.startOutputFrame - outputFrames
                val requested = minOf(CHUNK_FRAMES.toLong(), framesUntilTransition).toInt()
                val primaryFrames = readOutputFrames(
                    deck, primaryConverter, primaryTempo, primarySamples, requested,
                )
                if (primaryFrames > 0) {
                    writeProcessedPrimary(primarySamples, primaryFrames, format.channelCount)
                } else if (outputEnded(deck, primaryConverter, primaryTempo)) {
                    transition = currentTransition.copy(startOutputFrame = outputFrames)
                }
                return
            }

            val remaining = currentTransition.startOutputFrame +
                currentTransition.durationFrames - outputFrames
            if (remaining <= 0L) {
                completeTransition(currentTransition)
                return
            }
            val requested = minOf(CHUNK_FRAMES.toLong(), remaining).toInt()
            val incomingFrames = readOutputFrames(
                next, incomingConverter, incomingTempo, incomingSamples, requested,
            )
            if (incomingFrames == 0) {
                if (outputEnded(next, incomingConverter, incomingTempo)) {
                    fallbackReason = "Incoming deck ended before transition completed"
                    transition = null
                    incoming?.release()
                    incoming = null
                    incomingConverter = null
                    incomingTempo = null
                    incomingAppliedGainDb = 0.0
                    state = "playing"
                    surfaceError("incoming_ended", fallbackReason!!, recoverable = true)
                    val primaryFrames = readOutputFrames(
                        deck, primaryConverter, primaryTempo, primarySamples, requested,
                    )
                    if (primaryFrames > 0) {
                        writeProcessedPrimary(primarySamples, primaryFrames, format.channelCount)
                    }
                }
                return
            }

            val primaryFrames = readOutputFrames(
                deck, primaryConverter, primaryTempo, primarySamples, incomingFrames,
            )
            val primaryLinear = dbToLinear(primaryAppliedGainDb)
            var frame = 0
            while (frame < incomingFrames) {
                val progress = ((outputFrames + frame - currentTransition.startOutputFrame)
                    .toDouble() / currentTransition.durationFrames).coerceIn(0.0, 1.0)
                val primaryFade = cos(progress * PI / 2.0)
                val incomingFade = sin(progress * PI / 2.0)
                val smoothProgress = progress * progress * (3.0 - 2.0 * progress)
                val incomingGainDb = currentTransition.targetIncomingGainDb * smoothProgress
                val incomingLinear = dbToLinear(incomingGainDb)
                incomingAppliedGainDb = incomingGainDb
                var channel = 0
                while (channel < format.channelCount) {
                    val index = frame * format.channelCount + channel
                    val a = if (frame < primaryFrames) primarySamples[index] / 32768.0 else 0.0
                    val b = incomingSamples[index] / 32768.0
                    mixedFloat[index] = (a * primaryLinear * primaryFade +
                        b * incomingLinear * incomingFade).toFloat()
                    channel++
                }
                limitFrame(frame, format.channelCount)
                frame++
            }
            writeFrames(mixedSamples, incomingFrames, format.channelCount)
            if (outputFrames - currentTransition.startOutputFrame >=
                currentTransition.durationFrames
            ) {
                completeTransition(currentTransition)
            }
        } catch (failure: Throwable) {
            val message = failure.message ?: failure.javaClass.simpleName
            lastError = message
            if (transition != null && primary != null) {
                fallbackReason = "Incoming decode failed: $message"
                incoming?.release()
                incoming = null
                incomingConverter = null
                incomingTempo = null
                incomingAppliedGainDb = 0.0
                transition = null
                state = "playing"
                surfaceError("incoming_decode_failed", fallbackReason!!, recoverable = true)
            } else {
                playing = false
                audioTrack?.pause()
                state = "error"
                surfaceError("playback_failed", message, recoverable = false)
            }
        }
    }

    private fun readOutputFrames(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
        tempo: PitchPreservingTempoProcessor?,
        destination: ShortArray,
        requestedFrames: Int,
    ): Int {
        if (requestedFrames <= 0) return 0
        if (tempo != null) return tempo.readFrames(destination, requestedFrames)
        return readNormalizedFrames(deck, converter, destination, requestedFrames)
    }

    private fun readNormalizedFrames(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
        destination: ShortArray,
        requestedFrames: Int,
    ): Int {
        if (converter != null) return converter.readFrames(destination, requestedFrames)
        deck.fill(requestedFrames * 2)
        return deck.readFrames(destination, requestedFrames)
    }

    private fun normalizedOutputEnded(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
    ): Boolean = converter?.ended ?: deck.ended

    private fun normalizedBufferedFrames(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
    ): Int {
        if (converter != null) return converter.bufferedOutputFrames
        val sourceRate = deck.format?.sampleRate ?: return 0
        val targetRate = outputFormat?.sampleRate ?: return 0
        return (deck.bufferedFrames.toLong() * targetRate / sourceRate)
            .coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }

    private fun createTempoProcessor(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
        ratio: Double,
    ): PitchPreservingTempoProcessor {
        val format = outputFormat ?: error("Output format unavailable")
        return PitchPreservingTempoProcessor(
            sampleRate = format.sampleRate,
            channelCount = format.channelCount,
            initialTempoRatio = ratio,
            readSourceFrames = { destination, requested ->
                readNormalizedFrames(deck, converter, destination, requested)
            },
            resetSource = { Unit },
            isSourceEnded = { normalizedOutputEnded(deck, converter) },
            sourceBufferedFrames = { normalizedBufferedFrames(deck, converter) },
        )
    }

    private fun outputEnded(
        deck: DecoderDeck,
        converter: StreamingPcm16Converter?,
        tempo: PitchPreservingTempoProcessor?,
    ): Boolean = tempo?.ended ?: normalizedOutputEnded(deck, converter)

    private fun calculateIncomingGainDb(
        primaryAnalysis: SignalAnalysis?,
        incomingAnalysis: SignalAnalysis,
    ): Double {
        if (primaryAnalysis?.reliable != true || !incomingAnalysis.reliable) return 0.0
        val primaryLoudness = primaryAnalysis.loudnessLufs ?: return 0.0
        val incomingLoudness = incomingAnalysis.loudnessLufs ?: return 0.0
        val incomingPeak = incomingAnalysis.truePeakDbfs ?: return 0.0
        val desired = (primaryLoudness + primaryAppliedGainDb - incomingLoudness)
            .coerceIn(MIN_COMPENSATION_DB, MAX_COMPENSATION_DB)
        if (desired <= 0.0) return desired
        val availableHeadroom = (TRUE_PEAK_CEILING_DBFS - incomingPeak).coerceAtLeast(0.0)
        return minOf(desired, availableHeadroom)
    }

    private fun writeProcessedPrimary(samples: ShortArray, frames: Int, channels: Int) {
        val gain = dbToLinear(primaryAppliedGainDb)
        var frame = 0
        while (frame < frames) {
            var channel = 0
            while (channel < channels) {
                val index = frame * channels + channel
                mixedFloat[index] = (samples[index] / 32768.0 * gain).toFloat()
                channel++
            }
            limitFrame(frame, channels)
            frame++
        }
        writeFrames(mixedSamples, frames, channels)
    }

    private fun limitFrame(frame: Int, channels: Int) {
        val offset = frame * channels
        var peak = 0.0
        var channel = 0
        while (channel < channels) {
            peak = maxOf(peak, abs(mixedFloat[offset + channel].toDouble()))
            channel++
        }
        val target = if (peak > LIMITER_THRESHOLD) LIMITER_THRESHOLD / peak else 1.0
        limiterGain = if (target < limiterGain) {
            target
        } else {
            val sampleRate = (outputFormat?.sampleRate ?: 48_000).toDouble()
            limiterGain + (target - limiterGain) / (sampleRate * LIMITER_RELEASE_SECONDS)
        }
        channel = 0
        while (channel < channels) {
            val value = mixedFloat[offset + channel] * limiterGain
            val magnitude = abs(value.toDouble())
            val shaped = if (magnitude <= SOFT_CLIP_START) {
                value.toDouble()
            } else {
                val compressed = SOFT_CLIP_START + (1.0 - SOFT_CLIP_START) *
                    tanh((magnitude - SOFT_CLIP_START) / (1.0 - SOFT_CLIP_START))
                if (value < 0.0f) -compressed else compressed
            }
            mixedSamples[offset + channel] = (shaped * 32767.0).roundToInt()
                .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            channel++
        }
    }

    private fun dbToLinear(db: Double): Double = 10.0.pow(db / 20.0)

    private fun writeFrames(samples: ShortArray, frames: Int, channels: Int) {
        val track = audioTrack ?: return
        val totalSamples = frames * channels
        var offset = 0
        var zeroWrites = 0
        while (offset < totalSamples && playing) {
            val written = track.write(samples, offset, totalSamples - offset, AudioTrack.WRITE_BLOCKING)
            if (written < 0) error("AudioTrack write failed: $written")
            if (written == 0) {
                zeroWrites++
                if (zeroWrites >= MAX_ZERO_WRITES) {
                    error("AudioTrack made no progress while writing PCM")
                }
                Thread.yield()
                continue
            }
            zeroWrites = 0
            offset += written
            outputFrames += written / channels
        }
        updateAudiblePromotion()
    }

    private fun completeTransition(completed: Transition) {
        val oldPrimary = primary
        val promoted = incoming ?: return
        invalidateIncomingPreparation()
        deckEpoch++
        primary = promoted
        primaryConverter = incomingConverter
        primaryTempo = incomingTempo
        primaryTempo?.rampToUnityAfterPromotion()
        primaryAppliedGainDb = completed.targetIncomingGainDb
        incomingAppliedGainDb = 0.0
        incoming = null
        incomingConverter = null
        incomingTempo = null
        transition = null
        oldPrimary?.release()
        val sampleRate = outputFormat?.sampleRate ?: 0
        val offsetFrames = completed.incomingOffsetMs * sampleRate / 1_000L
        val sourceAdvanceFrames = (completed.durationFrames * completed.tempoRatio)
            .roundToLong()
        val handoffFrame = completed.startOutputFrame + completed.durationFrames
        val newPositionBase = offsetFrames + sourceAdvanceFrames - handoffFrame
        positionBaseFrames = newPositionBase
        pendingAudiblePromotion = PendingAudiblePromotion(
            handoffOutputFrame = handoffFrame,
            newPositionBaseFrames = newPositionBase,
            queueIndex = promoted.queueIndex,
            durationUs = promoted.durationUs,
        )
        state = if (playing) "playing" else "paused"
        fallbackReason = null
        updateAudiblePromotion()
    }

    private fun finishPlayback() {
        if (draining) return
        draining = true
        drainTargetFrame = outputFrames
        state = "draining"
        if (playbackHeadFrames() >= drainTargetFrame) completeDrain()
    }

    private fun completeDrain() {
        draining = false
        playing = false
        audioTrack?.pause()
        abandonFocus()
        state = "completed"
    }

    private fun resetPlaybackHeadTracking() {
        playbackHeadWrapFrames = 0L
        lastRawPlaybackHead = 0L
    }

    private fun playbackHeadFrames(): Long {
        val raw = (audioTrack?.playbackHeadPosition?.toLong() ?: 0L) and UINT32_MASK
        if (raw < lastRawPlaybackHead && lastRawPlaybackHead - raw > PLAYBACK_HEAD_WRAP_THRESHOLD) {
            playbackHeadWrapFrames += UINT32_RANGE
        }
        lastRawPlaybackHead = raw
        return playbackHeadWrapFrames + raw
    }

    private fun updateAudiblePromotion() {
        val pending = pendingAudiblePromotion ?: return
        if (playbackHeadFrames() < pending.handoffOutputFrame) return
        audiblePositionBaseFrames = pending.newPositionBaseFrames
        audibleQueueIndex = pending.queueIndex
        audibleDurationUs = pending.durationUs
        pendingAudiblePromotion = null
        val event = diagnostics().toMutableMap()
        event["event"] = "transitionComplete"
        event["activeQueueIndex"] = pending.queueIndex
        surfaceEvent(event)
    }

    private fun createAudioTrack(format: DeckFormat) {
        val channelMask = when (format.channelCount) {
            1 -> AudioFormat.CHANNEL_OUT_MONO
            2 -> AudioFormat.CHANNEL_OUT_STEREO
            else -> error("Unsupported channel count ${format.channelCount}")
        }
        val minimum = AudioTrack.getMinBufferSize(format.sampleRate, channelMask, format.pcmEncoding)
        require(minimum > 0) { "AudioTrack does not support $format" }
        val audioFormat = AudioFormat.Builder()
            .setEncoding(format.pcmEncoding)
            .setSampleRate(format.sampleRate)
            .setChannelMask(channelMask)
            .build()
        val attributes = playbackAttributes()
        val track = AudioTrack(
            attributes,
            audioFormat,
            maxOf(minimum * 2, format.sampleRate * format.channelCount * 2 / 4),
            AudioTrack.MODE_STREAM,
            AudioManager.AUDIO_SESSION_ID_GENERATE,
        )
        if (track.state != AudioTrack.STATE_INITIALIZED) {
            track.release()
            error("AudioTrack initialization failed")
        }
        audioTrack = track
        resetPlaybackHeadTracking()
    }

    private fun playbackAttributes(): AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    private fun requestFocus(): Boolean {
        val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = focusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(playbackAttributes())
                .setOnAudioFocusChangeListener(focusListener, worker)
                .setWillPauseWhenDucked(false)
                .build()
                .also { focusRequest = it }
            audioManager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                focusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN,
            )
        }
        focusState = if (granted == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) "gained" else "denied"
        return granted == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun abandonFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(focusListener)
        }
        focusState = "none"
        setDucked(false)
    }

    private fun handleFocusChange(change: Int) {
        when (change) {
            AudioManager.AUDIOFOCUS_GAIN -> {
                focusState = "gained"
                setDucked(false)
                if (resumeAfterFocusGain && primary != null) {
                    resumeAfterFocusGain = false
                    audioTrack?.play()
                    playing = true
                    state = if (transition == null) "playing" else "transitioning"
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                focusState = "ducked"
                setDucked(true)
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                focusState = "lostTransient"
                resumeAfterFocusGain = playing
                playing = false
                audioTrack?.pause()
                state = "paused"
            }
            AudioManager.AUDIOFOCUS_LOSS -> {
                focusState = "lost"
                resumeAfterFocusGain = false
                playing = false
                audioTrack?.pause()
                state = "paused"
            }
        }
        emitStatusIfDue()
    }

    private fun setDucked(shouldDuck: Boolean) {
        ducked = shouldDuck
        audioTrack?.setVolume(if (shouldDuck) DUCK_VOLUME else 1.0f)
    }
    private fun diagnostics(): Map<String, Any?> {
        val format = outputFormat
        val currentTransition = transition
        val progress = if (currentTransition == null) {
            0.0
        } else {
            ((outputFrames - currentTransition.startOutputFrame).toDouble() /
                currentTransition.durationFrames.toDouble()).coerceIn(0.0, 1.0)
        }
        val underruns = audioTrackUnderruns()
        val primarySource = primary?.format
        val incomingSource = incoming?.format
        val primaryAnalysis = primary?.analysis
        val incomingAnalysis = incoming?.analysis
        val primaryRhythm = primary?.rhythm
        val incomingRhythm = incoming?.rhythm
        val primaryKey = primary?.key
        val incomingKey = incoming?.key
        val primaryCueOut = primary?.cueOut
        return linkedMapOf(
            "event" to "status",
            "state" to state,
            "playing" to playing,
            "positionMs" to currentPositionMs(),
            "durationMs" to (audibleDurationUs / 1_000L),
            "activeQueueIndex" to audibleQueueIndex,
            "transitionProgress" to progress,
            "sampleRate" to format?.sampleRate,
            "channelCount" to format?.channelCount,
            "outputSampleRate" to format?.sampleRate,
            "outputChannelCount" to format?.channelCount,
            "primarySourceSampleRate" to primarySource?.sampleRate,
            "primarySourceChannelCount" to primarySource?.channelCount,
            "primaryConversionActive" to (primaryConverter?.active == true),
            "incomingSourceSampleRate" to incomingSource?.sampleRate,
            "incomingSourceChannelCount" to incomingSource?.channelCount,
            "incomingConversionActive" to (incomingConverter?.active == true),
            "conversionActive" to
                (primaryConverter?.active == true || incomingConverter?.active == true),
            "primaryLoudnessLufs" to primaryAnalysis?.loudnessLufs,
            "primaryTruePeakDbfs" to primaryAnalysis?.truePeakDbfs,
            "primaryCueInMs" to primaryAnalysis?.cueInMs,
            "primaryAnalysisConfidence" to (primaryAnalysis?.confidence ?: 0.0),
            "primaryCueConfidence" to (primaryAnalysis?.cueConfidence ?: 0.0),
            "primaryAnalysisReliable" to (primaryAnalysis?.reliable == true),
            "primaryAnalyzedMs" to (primaryAnalysis?.analyzedMs ?: 0L),
            "primaryBpm" to primaryRhythm?.bpm,
            "primaryBeatPeriodMs" to primaryRhythm?.beatPeriodMs,
            "primaryFirstBeatMs" to primaryRhythm?.firstBeatMs,
            "primaryRhythmConfidence" to (primaryRhythm?.confidence ?: 0.0),
            "primaryRhythmReliable" to (primaryRhythm?.reliable == true),
            "primaryRhythmAnalyzedMs" to (primaryRhythm?.analyzedMs ?: 0L),
            "primaryCueOutMs" to primaryCueOut?.cueOutMs,
            "primaryCueOutConfidence" to (primaryCueOut?.confidence ?: 0.0),
            "primaryCueOutReliable" to (primaryCueOut?.reliable == true),
            "primaryTrailingSilenceMs" to (primaryCueOut?.trailingSilenceMs ?: 0L),
            "primaryFadeDetected" to (primaryCueOut?.fadeDetected == true),
            "primaryKeyName" to primaryKey?.keyName,
            "primaryKeyConfidence" to (primaryKey?.confidence ?: 0.0),
            "primaryKeyReliable" to (primaryKey?.reliable == true),
            "incomingLoudnessLufs" to incomingAnalysis?.loudnessLufs,
            "incomingTruePeakDbfs" to incomingAnalysis?.truePeakDbfs,
            "incomingCueInMs" to incomingAnalysis?.cueInMs,
            "incomingAnalysisConfidence" to (incomingAnalysis?.confidence ?: 0.0),
            "incomingCueConfidence" to (incomingAnalysis?.cueConfidence ?: 0.0),
            "incomingAnalysisReliable" to (incomingAnalysis?.reliable == true),
            "incomingAnalyzedMs" to (incomingAnalysis?.analyzedMs ?: 0L),
            "incomingBpm" to incomingRhythm?.bpm,
            "incomingBeatPeriodMs" to incomingRhythm?.beatPeriodMs,
            "incomingFirstBeatMs" to incomingRhythm?.firstBeatMs,
            "incomingRhythmConfidence" to (incomingRhythm?.confidence ?: 0.0),
            "incomingRhythmReliable" to (incomingRhythm?.reliable == true),
            "incomingRhythmAnalyzedMs" to (incomingRhythm?.analyzedMs ?: 0L),
            "incomingKeyName" to incomingKey?.keyName,
            "incomingKeyConfidence" to (incomingKey?.confidence ?: 0.0),
            "incomingKeyReliable" to (incomingKey?.reliable == true),
            "primaryAppliedGainDb" to primaryAppliedGainDb,
            "incomingAppliedGainDb" to incomingAppliedGainDb,
            "appliedGainDb" to if (currentTransition == null) {
                primaryAppliedGainDb
            } else {
                incomingAppliedGainDb
            },
            "targetIncomingGainDb" to currentTransition?.targetIncomingGainDb,
            "requestedIncomingOffsetMs" to currentTransition?.requestedIncomingOffsetMs,
            "effectiveIncomingOffsetMs" to currentTransition?.incomingOffsetMs,
            "transitionMode" to currentTransition?.mode?.name?.lowercase(),
            "transitionConfidence" to (currentTransition?.confidence ?: 0.0),
            "transitionReason" to currentTransition?.reason,
            "tempoRatio" to (currentTransition?.tempoRatio ?: primaryTempo?.tempoRatio ?: 1.0),
            "tempoProcessingActive" to (primaryTempo != null || incomingTempo != null),
            "keyCompatibility" to currentTransition?.keyCompatibility?.name?.lowercase(),
            "bufferedFrames" to bufferedOutputFrames(),
            "audioTrackUnderruns" to underruns,
            "preparationInFlight" to preparationInFlight,
            "preparingQueueIndex" to preparingQueueIndex,
            "focusState" to focusState,
            "fallbackReason" to fallbackReason,
            "lastError" to lastError,
        )
    }

    private fun bufferedOutputFrames(): Int {
        val deck = primary ?: return 0
        return primaryTempo?.bufferedFrames
            ?: normalizedBufferedFrames(deck, primaryConverter)
    }

    private fun audioTrackUnderruns(): Int = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        audioTrack?.underrunCount ?: 0
    } else {
        0
    }

    private fun currentPositionMs(): Long {
        val sampleRate = outputFormat?.sampleRate ?: return 0L
        updateAudiblePromotion()
        return ((audiblePositionBaseFrames + playbackHeadFrames()).coerceAtLeast(0L) *
            1_000L / sampleRate)
    }

    private fun emitStatusIfDue(force: Boolean = false) {
        val now = android.os.SystemClock.elapsedRealtime()
        if (!force && now - lastStatusAt < STATUS_INTERVAL_MS) return
        lastStatusAt = now
        surfaceEvent(diagnostics())
    }

    private fun surfaceError(code: String, message: String, recoverable: Boolean) {
        val event = diagnostics().toMutableMap()
        event["event"] = "error"
        event["code"] = code
        event["message"] = message
        event["recoverable"] = recoverable
        surfaceEvent(event)
    }

    private fun surfaceEvent(event: Map<String, Any?>) {
        mainHandler.post { events(event) }
    }

    private fun releaseDecks() {
        primary?.release()
        incoming?.release()
        primary = null
        incoming = null
        primaryConverter = null
        incomingConverter = null
        primaryTempo = null
        incomingTempo = null
        primaryAppliedGainDb = 0.0
        incomingAppliedGainDb = 0.0
        limiterGain = 1.0
        outputFormat = null
    }

    private fun releaseAudioTrack() {
        val track = audioTrack
        audioTrack = null
        runCatching { track?.pause() }
        runCatching { track?.flush() }
        runCatching { track?.release() }
    }

    companion object {
        private const val CHUNK_FRAMES = 1_024
        private const val MAX_CHANNELS = 2
        private const val STATUS_INTERVAL_MS = 250L
        private const val DUCK_VOLUME = 0.2f
        private const val MIN_COMPENSATION_DB = -6.0
        private const val MAX_COMPENSATION_DB = 6.0
        private const val TRUE_PEAK_CEILING_DBFS = -1.0
        private const val MIN_TEMPO_DELTA = 0.001
        private const val LIMITER_THRESHOLD = 0.97
        private const val LIMITER_RELEASE_SECONDS = 0.1
        private const val SOFT_CLIP_START = 0.92
        private const val MAX_ZERO_WRITES = 4
        private const val UINT32_MASK = 0xFFFF_FFFFL
        private const val UINT32_RANGE = 0x1_0000_0000L
        private const val PLAYBACK_HEAD_WRAP_THRESHOLD = 0x8000_0000L
    }
}

internal typealias Completion = (Result<Map<String, Any?>>) -> Unit
