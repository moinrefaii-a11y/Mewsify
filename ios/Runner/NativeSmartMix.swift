import AVFoundation
import AudioToolbox
import CoreMedia
import Flutter
import Foundation

private enum SmartMixFailure: LocalizedError {
  case invalidArgument(String)
  case unavailable(String)
  case unsupported(String)
  case decoding(String)

  var errorDescription: String? {
    switch self {
    case .invalidArgument(let message), .unavailable(let message),
         .unsupported(let message), .decoding(let message):
      return message
    }
  }

  var code: String {
    switch self {
    case .invalidArgument: return "invalid_arguments"
    case .unavailable: return "engine_unavailable"
    case .unsupported: return "unsupported_source"
    case .decoding: return "decode_failed"
    }
  }
}

private struct SmartMixChunk {
  let buffer: AVAudioPCMBuffer
  let frames: AVAudioFramePosition
}

private final class SmartMixDeck {
  static let prebufferCount = 12

  let url: URL
  let queueIndex: Int
  let asset: AVURLAsset
  let track: AVAssetTrack
  let sourceSampleRate: Double
  let sourceChannelCount: AVAudioChannelCount
  let durationMs: Int64
  let format: AVAudioFormat
  let decodeQueue: DispatchQueue

  private var reader: AVAssetReader?
  private var output: AVAssetReaderTrackOutput?

  private init(
    url: URL,
    queueIndex: Int,
    asset: AVURLAsset,
    track: AVAssetTrack,
    sourceSampleRate: Double,
    sourceChannelCount: AVAudioChannelCount,
    decodeQueue: DispatchQueue
  ) throws {
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: sourceSampleRate,
      channels: sourceChannelCount,
      interleaved: false
    ) else {
      throw SmartMixFailure.unsupported("Could not create the PCM output format")
    }
    let durationSeconds = asset.duration.seconds
    guard durationSeconds.isFinite, durationSeconds > 0 else {
      throw SmartMixFailure.unsupported("The audio duration is unavailable")
    }
    self.url = url
    self.queueIndex = queueIndex
    self.asset = asset
    self.track = track
    self.sourceSampleRate = sourceSampleRate
    self.sourceChannelCount = sourceChannelCount
    self.durationMs = Int64(durationSeconds * 1_000)
    self.format = format
    self.decodeQueue = decodeQueue
  }

  static func prepare(
    urlString: String,
    queueIndex: Int,
    decodeQueue: DispatchQueue,
    completion: @escaping (Result<(SmartMixDeck, [SmartMixChunk]), Error>) -> Void
  ) {
    decodeQueue.async {
      do {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              ["https", "http", "file"].contains(scheme) else {
          throw SmartMixFailure.invalidArgument("A valid HTTP(S) or file URL is required")
        }
        let asset = AVURLAsset(url: url, options: [
          AVURLAssetPreferPreciseDurationAndTimingKey: true
        ])
        let semaphore = DispatchSemaphore(value: 0)
        asset.loadValuesAsynchronously(forKeys: ["tracks", "duration", "playable"]) {
          semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 30) == .success else {
          throw SmartMixFailure.unavailable("Timed out while loading the audio asset")
        }
        for key in ["tracks", "duration", "playable"] {
          var loadingError: NSError?
          guard asset.statusOfValue(forKey: key, error: &loadingError) == .loaded else {
            throw loadingError ?? SmartMixFailure.unavailable("Asset key \(key) did not load")
          }
        }
        guard asset.isPlayable, let track = asset.tracks(withMediaType: .audio).first else {
          throw SmartMixFailure.unsupported("The URL does not contain a playable audio track")
        }
        let source = try sourceDescription(for: track)
        guard isSupportedAAC(source.formatID) else {
          throw SmartMixFailure.unsupported(
            "Only AAC audio in an AVFoundation-readable resource is supported (format \(source.formatID))"
          )
        }
        guard (1...2).contains(Int(source.channels)) else {
          throw SmartMixFailure.unsupported("Only mono and stereo AAC are supported")
        }
        let deck = try SmartMixDeck(
          url: url,
          queueIndex: queueIndex,
          asset: asset,
          track: track,
          sourceSampleRate: source.sampleRate,
          sourceChannelCount: source.channels,
          decodeQueue: decodeQueue
        )
        deck.rebuildReader(startMs: 0) { completion($0.map { (deck, $0) }) }
      } catch {
        completion(.failure(error))
      }
    }
  }

  func reset(
    startMs: Int64,
    completion: @escaping (Result<[SmartMixChunk], Error>) -> Void
  ) {
    decodeQueue.async { self.rebuildReader(startMs: startMs, completion: completion) }
  }

  func readNext(_ completion: @escaping (Result<SmartMixChunk?, Error>) -> Void) {
    decodeQueue.async {
      do { completion(.success(try self.copyNextChunk())) }
      catch { completion(.failure(error)) }
    }
  }

  func cancel() {
    decodeQueue.async {
      self.reader?.cancelReading()
      self.reader = nil
      self.output = nil
    }
  }

  private func rebuildReader(
    startMs: Int64,
    completion: @escaping (Result<[SmartMixChunk], Error>) -> Void
  ) {
    do {
      reader?.cancelReading()
      let reader = try AVAssetReader(asset: asset)
      let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sourceSampleRate,
        AVNumberOfChannelsKey: sourceChannelCount,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
      ]
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else {
        throw SmartMixFailure.unsupported("AVAssetReader cannot decode this audio track")
      }
      reader.add(output)
      let clampedMs = min(max(0, startMs), durationMs)
      let start = CMTime(seconds: Double(clampedMs) / 1_000, preferredTimescale: 600)
      reader.timeRange = CMTimeRange(start: start, duration: asset.duration - start)
      guard reader.startReading() else {
        throw reader.error ?? SmartMixFailure.decoding("AVAssetReader could not start")
      }
      self.reader = reader
      self.output = output
      var chunks: [SmartMixChunk] = []
      for _ in 0..<Self.prebufferCount {
        guard let chunk = try copyNextChunk() else { break }
        chunks.append(chunk)
      }
      guard !chunks.isEmpty || clampedMs >= durationMs else {
        throw reader.error ?? SmartMixFailure.decoding("The audio source produced no PCM data")
      }
      completion(.success(chunks))
    } catch {
      completion(.failure(error))
    }
  }

  private func copyNextChunk() throws -> SmartMixChunk? {
    guard let reader, let output else { return nil }
    guard let sample = output.copyNextSampleBuffer() else {
      if reader.status == .failed {
        throw reader.error ?? SmartMixFailure.decoding("PCM decoding failed")
      }
      return nil
    }
    defer { CMSampleBufferInvalidate(sample) }
    let frameCount = CMSampleBufferGetNumSamples(sample)
    guard frameCount > 0, let block = CMSampleBufferGetDataBuffer(sample) else {
      return nil
    }
    guard let pcm = AVAudioPCMBuffer(
      pcmFormat: format,
      frameCapacity: AVAudioFrameCount(frameCount)
    ), let channels = pcm.floatChannelData else {
      throw SmartMixFailure.decoding("Could not allocate a PCM chunk")
    }
    let sampleCount = frameCount * Int(sourceChannelCount)
    let byteCount = sampleCount * MemoryLayout<Float>.size
    guard CMBlockBufferGetDataLength(block) >= byteCount else {
      throw SmartMixFailure.decoding("AVAssetReader returned a truncated PCM chunk")
    }
    var interleaved = [Float](repeating: 0, count: sampleCount)
    let status = interleaved.withUnsafeMutableBytes { bytes in
      CMBlockBufferCopyDataBytes(
        block,
        atOffset: 0,
        dataLength: byteCount,
        destination: bytes.baseAddress!
      )
    }
    guard status == kCMBlockBufferNoErr else {
      throw SmartMixFailure.decoding("Could not copy PCM data (\(status))")
    }
    for frame in 0..<frameCount {
      for channel in 0..<Int(sourceChannelCount) {
        channels[channel][frame] = interleaved[frame * Int(sourceChannelCount) + channel]
      }
    }
    pcm.frameLength = AVAudioFrameCount(frameCount)
    return SmartMixChunk(buffer: pcm, frames: AVAudioFramePosition(frameCount))
  }

  private static func sourceDescription(
    for track: AVAssetTrack
  ) throws -> (sampleRate: Double, channels: AVAudioChannelCount, formatID: AudioFormatID) {
    guard let rawDescription = track.formatDescriptions.first,
          let basic = CMAudioFormatDescriptionGetStreamBasicDescription(
            rawDescription as! CMAudioFormatDescription
          )?.pointee,
          basic.mSampleRate > 0,
          basic.mChannelsPerFrame > 0 else {
      throw SmartMixFailure.unsupported("The AAC stream format is unavailable")
    }
    return (basic.mSampleRate, AVAudioChannelCount(basic.mChannelsPerFrame), basic.mFormatID)
  }

  private static func isSupportedAAC(_ formatID: AudioFormatID) -> Bool {
    [
      kAudioFormatMPEG4AAC,
      kAudioFormatMPEG4AAC_HE,
      kAudioFormatMPEG4AAC_HE_V2,
      kAudioFormatMPEG4AAC_LD,
      kAudioFormatMPEG4AAC_ELD
    ].contains(formatID)
  }
}

private final class SmartMixSlot {
  let node = AVAudioPlayerNode()
  let timePitch = AVAudioUnitTimePitch()
  let decodeQueue: DispatchQueue
  var deck: SmartMixDeck?
  var scheduledBuffers = 0
  var scheduledFrames: AVAudioFramePosition = 0
  var endOfStream = false
  var failed = false
  var epoch: UInt64 = 0

  init(label: String) {
    decodeQueue = DispatchQueue(label: "com.mewsify.smartmix.prepare.\(label)", qos: .userInitiated)
    timePitch.pitch = 0
    timePitch.rate = 1
  }

  func clear() {
    epoch &+= 1
    deck?.cancel()
    deck = nil
    scheduledBuffers = 0
    scheduledFrames = 0
    endOfStream = false
    failed = false
    node.stop()
    node.reset()
    node.volume = 1
    timePitch.rate = 1
  }
}

private struct SmartMixTransition {
  var startSampleTime: AVAudioFramePosition
  let durationFrames: AVAudioFramePosition
  let requestedOffsetMs: Int64
  let effectiveOffsetMs: Int64
  let primarySlot: SmartMixSlot
  let incomingSlot: SmartMixSlot
}

final class IOSNativeSmartMixEngine {
  static let shared = IOSNativeSmartMixEngine()

  private let audioEngine = AVAudioEngine()
  private let stateQueue = DispatchQueue(label: "com.mewsify.smartmix.state", qos: .userInitiated)
  private let slotA = SmartMixSlot(label: "deck-a")
  private let slotB = SmartMixSlot(label: "deck-b")
  private var primarySlot: SmartMixSlot?
  private var incomingSlot: SmartMixSlot?
  private var transition: SmartMixTransition?
  private var generation: UInt64 = 0
  private var state = "idle"
  private var desiredPlaying = false
  private var interruptionWasPlaying = false
  private var primaryStartOffsetMs: Int64 = 0
  private var primaryClockAnchor: AVAudioFramePosition = 0
  private var fallbackReason: String?
  private var lastError: String?
  private var preparationInFlight = false
  private var preparingQueueIndex: Int?
  private var audioTrackUnderruns = 0
  private var eventSink: FlutterEventSink?
  private var statusTimer: DispatchSourceTimer?
  private var notificationTokens: [NSObjectProtocol] = []

  private init() {
    for slot in [slotA, slotB] {
      audioEngine.attach(slot.node)
      audioEngine.attach(slot.timePitch)
    }
    installNotifications()
    let timer = DispatchSource.makeTimerSource(queue: stateQueue)
    timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
    timer.setEventHandler { [weak self] in self?.tick() }
    timer.resume()
    statusTimer = timer
  }

  func setEventSink(_ sink: FlutterEventSink?) {
    stateQueue.async {
      self.eventSink = sink
      if sink != nil { self.emitStatus() }
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "preparePair": preparePair(arguments, result: result)
    case "prepareNext": prepareNext(arguments, result: result)
    case "play": command(result) { try self.playInternal(); return self.diagnostics() }
    case "pause": command(result) { self.pauseInternal(); return self.diagnostics() }
    case "seek": seek(arguments, result: result)
    case "setTransition": setTransition(arguments, result: result)
    case "cancelTransition": command(result) { self.cancelTransitionInternal(); return self.diagnostics() }
    case "stop": stop(result)
    case "dispose": command(result) { self.disposeInternal(); return ["disposed": true] }
    case "getDiagnostics": command(result) { self.diagnostics() }
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func preparePair(_ arguments: [String: Any], result: @escaping FlutterResult) {
    guard let primaryURL = string(arguments, "primaryUrl"),
          let primaryIndex = integer(arguments, "primaryIndex") else {
      finish(result, failure: SmartMixFailure.invalidArgument("primaryUrl and primaryIndex are required"))
      return
    }
    let secondaryURL = string(arguments, "secondaryUrl")
    let secondaryIndex = integer(arguments, "secondaryIndex") ?? (primaryIndex + 1)
    stateQueue.async {
      self.generation &+= 1
      let token = self.generation
      self.desiredPlaying = false
      // Tear down the previous render cycle before replacing graph formats.
      // The new graph is prepared only after AVAudioSession activation in
      // playInternal(), avoiding a stale pre-activation output route.
      self.audioEngine.stop()
      self.slotA.clear()
      self.slotB.clear()
      self.primarySlot = nil
      self.incomingSlot = nil
      self.transition = nil
      self.primaryStartOffsetMs = 0
      self.primaryClockAnchor = 0
      self.fallbackReason = nil
      self.lastError = nil
      self.preparationInFlight = true
      self.preparingQueueIndex = primaryIndex
      self.state = "preparing"
      self.emitStatus()

      var primaryOutcome: Result<(SmartMixDeck, [SmartMixChunk]), Error>?
      var secondaryOutcome: Result<(SmartMixDeck, [SmartMixChunk]), Error>?
      let finishPairIfReady = {
        guard let primary = primaryOutcome,
              secondaryURL == nil || secondaryOutcome != nil else { return }
        guard token == self.generation else {
          self.finish(result, value: ["prepared": false, "superseded": true])
          return
        }
        self.preparationInFlight = false
        self.preparingQueueIndex = nil
        switch primary {
        case .failure(let error):
          self.state = "error"
          self.lastError = error.localizedDescription
          self.surfaceError("primary_prepare_failed", error.localizedDescription, recoverable: false)
          self.finish(result, failure: error)
        case .success(let prepared):
          do {
            try self.install(prepared.0, chunks: prepared.1, in: self.slotA)
            self.primarySlot = self.slotA
            if let secondary = secondaryOutcome {
              switch secondary {
              case .success(let incoming):
                try self.install(incoming.0, chunks: incoming.1, in: self.slotB)
                self.incomingSlot = self.slotB
              case .failure(let error):
                self.fallbackReason = "Incoming deck unavailable: \(error.localizedDescription)"
                self.lastError = error.localizedDescription
                self.surfaceError("incoming_prepare_failed", self.fallbackReason!, recoverable: true)
              }
            }
            // Decode and schedule without acquiring the device audio session.
            // AVAudioSession activation, graph preparation, and engine start
            // happen in that order only when play is requested.
            self.state = "ready"
            let map = self.diagnostics()
            self.emitStatus()
            self.finish(result, value: map)
          } catch {
            self.state = "error"
            self.lastError = error.localizedDescription
            self.surfaceError("engine_prepare_failed", error.localizedDescription, recoverable: false)
            self.finish(result, failure: error)
          }
        }
      }

      SmartMixDeck.prepare(
        urlString: primaryURL,
        queueIndex: primaryIndex,
        decodeQueue: self.slotA.decodeQueue
      ) { outcome in
        self.stateQueue.async {
          primaryOutcome = outcome
          finishPairIfReady()
        }
      }
      if let secondaryURL {
        SmartMixDeck.prepare(
          urlString: secondaryURL,
          queueIndex: secondaryIndex,
          decodeQueue: self.slotB.decodeQueue
        ) { outcome in
          self.stateQueue.async {
            secondaryOutcome = outcome
            finishPairIfReady()
          }
        }
      }
    }
  }

  private func prepareNext(_ arguments: [String: Any], result: @escaping FlutterResult) {
    guard let url = string(arguments, "url"),
          let queueIndex = integer(arguments, "index") ?? integer(arguments, "queueIndex") else {
      finish(result, failure: SmartMixFailure.invalidArgument("url and index are required"))
      return
    }
    stateQueue.async {
      guard self.primarySlot != nil else {
        self.finish(result, failure: SmartMixFailure.unavailable("Prepare a primary deck first"))
        return
      }
      self.generation &+= 1
      let token = self.generation
      let slot = self.primarySlot === self.slotA ? self.slotB : self.slotA
      if slot !== self.incomingSlot { slot.clear() }
      self.preparationInFlight = true
      self.preparingQueueIndex = queueIndex
      self.emitStatus()
      SmartMixDeck.prepare(
        urlString: url,
        queueIndex: queueIndex,
        decodeQueue: slot.decodeQueue
      ) { outcome in
        self.stateQueue.async {
          guard token == self.generation else {
            if case .success(let prepared) = outcome { prepared.0.cancel() }
            self.finish(result, value: ["prepared": false, "superseded": true])
            return
          }
          self.preparationInFlight = false
          self.preparingQueueIndex = nil
          switch outcome {
          case .success(let prepared):
            do {
              self.incomingSlot?.clear()
              try self.install(prepared.0, chunks: prepared.1, in: slot)
              self.incomingSlot = slot
              self.transition = nil
              self.fallbackReason = nil
              let map = self.diagnostics()
              self.emitStatus()
              self.finish(result, value: map)
            } catch {
              self.failIncoming(error, result: result)
            }
          case .failure(let error):
            self.failIncoming(error, result: result)
          }
        }
      }
    }
  }

  private func seek(_ arguments: [String: Any], result: @escaping FlutterResult) {
    guard let positionMs = number(arguments, "positionMs")?.int64Value else {
      finish(result, failure: SmartMixFailure.invalidArgument("positionMs is required"))
      return
    }
    stateQueue.async {
      guard let slot = self.primarySlot, let deck = slot.deck else {
        self.finish(result, failure: SmartMixFailure.unavailable("Nothing is prepared"))
        return
      }
      self.generation &+= 1
      let token = self.generation
      let wasPlaying = self.desiredPlaying
      slot.node.stop()
      self.transition = nil
      self.incomingSlot?.node.stop()
      let target = min(max(0, positionMs), deck.durationMs)
      self.state = "preparing"
      self.preparationInFlight = true
      self.preparingQueueIndex = deck.queueIndex
      self.emitStatus()
      deck.reset(startMs: target) { outcome in
        self.stateQueue.async {
          guard token == self.generation, slot.deck === deck else {
            self.finish(result, value: ["prepared": false, "superseded": true])
            return
          }
          self.preparationInFlight = false
          self.preparingQueueIndex = nil
          switch outcome {
          case .failure(let error):
            self.lastError = error.localizedDescription
            self.state = "error"
            self.surfaceError("seek_failed", error.localizedDescription, recoverable: true)
            self.finish(result, failure: error)
          case .success(let chunks):
            self.resetSchedule(slot, chunks: chunks)
            self.primaryStartOffsetMs = target
            self.primaryClockAnchor = self.outputSampleTime()
            do {
              if wasPlaying { try self.playInternal() }
              else { self.state = "paused" }
              let map = self.diagnostics()
              self.emitStatus()
              self.finish(result, value: map)
            } catch {
              self.finish(result, failure: error)
            }
          }
        }
      }
    }
  }

  private func setTransition(_ arguments: [String: Any], result: @escaping FlutterResult) {
    guard let durationMs = number(arguments, "durationMs")?.int64Value, durationMs > 0 else {
      finish(result, failure: SmartMixFailure.invalidArgument("durationMs must be greater than zero"))
      return
    }
    let offsetMs = max(0, number(arguments, "incomingOffsetMs")?.int64Value ?? 0)
    stateQueue.async {
      guard let primary = self.primarySlot,
            let incoming = self.incomingSlot,
            let deck = incoming.deck else {
        self.finish(result, failure: SmartMixFailure.unavailable("No incoming deck is prepared"))
        return
      }
      self.generation &+= 1
      let token = self.generation
      incoming.node.stop()
      deck.reset(startMs: offsetMs) { outcome in
        self.stateQueue.async {
          guard token == self.generation, incoming.deck === deck else {
            self.finish(result, value: ["prepared": false, "superseded": true])
            return
          }
          switch outcome {
          case .failure(let error):
            self.failIncoming(error, result: result)
          case .success(let chunks):
            self.resetSchedule(incoming, chunks: chunks)
            let outputRate = self.outputSampleRate()
            let durationFrames = max(1, AVAudioFramePosition(Double(durationMs) * outputRate / 1_000))
            self.transition = SmartMixTransition(
              startSampleTime: self.outputSampleTime(),
              durationFrames: durationFrames,
              requestedOffsetMs: offsetMs,
              effectiveOffsetMs: offsetMs,
              primarySlot: primary,
              incomingSlot: incoming
            )
            self.armTransitionClock()
            self.state = self.desiredPlaying ? "transitioning" : "ready"
            let map = self.diagnostics()
            self.emitStatus()
            self.finish(result, value: map)
          }
        }
      }
    }
  }

  private func install(
    _ deck: SmartMixDeck,
    chunks: [SmartMixChunk],
    in slot: SmartMixSlot
  ) throws {
    slot.clear()
    slot.deck = deck
    audioEngine.disconnectNodeOutput(slot.node)
    audioEngine.disconnectNodeOutput(slot.timePitch)
    audioEngine.connect(slot.node, to: slot.timePitch, format: deck.format)
    audioEngine.connect(slot.timePitch, to: audioEngine.mainMixerNode, format: deck.format)
    resetSchedule(slot, chunks: chunks)
  }

  private func resetSchedule(_ slot: SmartMixSlot, chunks: [SmartMixChunk]) {
    slot.epoch &+= 1
    slot.node.stop()
    slot.node.reset()
    slot.scheduledBuffers = 0
    slot.scheduledFrames = 0
    slot.endOfStream = chunks.isEmpty
    slot.failed = false
    slot.node.volume = slot === incomingSlot ? 0 : 1
    let epoch = slot.epoch
    for chunk in chunks { schedule(chunk, in: slot, epoch: epoch) }
  }

  private func schedule(_ chunk: SmartMixChunk, in slot: SmartMixSlot, epoch: UInt64) {
    guard slot.epoch == epoch, slot.deck != nil else { return }
    slot.scheduledBuffers += 1
    slot.scheduledFrames += chunk.frames
    slot.node.scheduleBuffer(
      chunk.buffer,
      completionCallbackType: .dataPlayedBack
    ) { [weak self, weak slot] _ in
      guard let self, let slot else { return }
      self.stateQueue.async {
        guard slot.epoch == epoch else { return }
        slot.scheduledBuffers = max(0, slot.scheduledBuffers - 1)
        slot.scheduledFrames = max(0, slot.scheduledFrames - chunk.frames)
        if slot.endOfStream {
          if slot.scheduledBuffers == 0 { self.handleEndOfStream(slot) }
        } else {
          self.refill(slot, epoch: epoch)
        }
      }
    }
  }

  private func refill(_ slot: SmartMixSlot, epoch: UInt64) {
    guard slot.epoch == epoch, let deck = slot.deck else { return }
    deck.readNext { outcome in
      self.stateQueue.async {
        guard slot.epoch == epoch, slot.deck === deck else { return }
        switch outcome {
        case .success(let chunk):
          if let chunk { self.schedule(chunk, in: slot, epoch: epoch) }
          else {
            slot.endOfStream = true
            if slot.scheduledBuffers == 0 { self.handleEndOfStream(slot) }
          }
        case .failure(let error):
          slot.failed = true
          slot.endOfStream = true
          self.lastError = error.localizedDescription
          if slot === self.incomingSlot, self.transition != nil {
            self.fallbackReason = "Incoming decode failed: \(error.localizedDescription)"
            self.cancelTransitionInternal()
            self.surfaceError("incoming_decode_failed", self.fallbackReason!, recoverable: true)
          } else {
            self.desiredPlaying = false
            self.state = "error"
            self.surfaceError("playback_failed", error.localizedDescription, recoverable: false)
          }
        }
      }
    }
  }

  private func handleEndOfStream(_ slot: SmartMixSlot) {
    if slot === incomingSlot, transition != nil {
      fallbackReason = "Incoming deck ended before transition completed"
      cancelTransitionInternal()
      surfaceError("incoming_ended", fallbackReason!, recoverable: true)
    } else if slot === primarySlot, transition == nil {
      desiredPlaying = false
      state = "completed"
      emitStatus()
    }
  }

  private func activatePlaybackSession() throws {
    let session = AVAudioSession.sharedInstance()
    do {
      // Playback already supports AirPlay and A2DP output routes; supplying
      // play-and-record route options here can fail with paramErr (-50).
      try session.setCategory(.playback, mode: .moviePlayback)
      try session.setActive(true)
    } catch {
      throw SmartMixFailure.unavailable(
        "AVAudioSession activation failed: \(error.localizedDescription)"
      )
    }
  }

  private func ensureEngineRunning() throws {
    if !audioEngine.isRunning {
      audioEngine.prepare()
      do { try audioEngine.start() }
      catch { throw SmartMixFailure.unavailable("AVAudioEngine failed to start: \(error.localizedDescription)") }
    }
  }

  private func playInternal() throws {
    guard let primary = primarySlot, primary.deck != nil else {
      throw SmartMixFailure.unavailable("Nothing is prepared")
    }
    try activatePlaybackSession()
    try ensureEngineRunning()
    let now = outputSampleTime()
    if !desiredPlaying {
      primaryClockAnchor = now
    }
    desiredPlaying = true
    setRate(1, for: primary)
    if !primary.node.isPlaying { primary.node.play() }
    if transition != nil { armTransitionClock() }
    state = transition == nil ? "playing" : "transitioning"
  }

  private func pauseInternal() {
    guard let primary = primarySlot else {
      state = "idle"
      desiredPlaying = false
      return
    }
    if desiredPlaying {
      primaryStartOffsetMs = currentPositionMs()
      primaryClockAnchor = outputSampleTime()
    }
    desiredPlaying = false
    primary.node.pause()
    incomingSlot?.node.pause()
    state = "paused"
  }

  private func cancelTransitionInternal() {
    transition = nil
    incomingSlot?.node.pause()
    incomingSlot?.node.volume = 0
    primarySlot?.node.volume = 1
    state = desiredPlaying ? "playing" : (primarySlot == nil ? "idle" : "paused")
  }

  private func stop(_ result: @escaping FlutterResult) {
    stateQueue.async {
      self.desiredPlaying = false
      self.generation &+= 1
      let token = self.generation
      self.transition = nil
      self.primarySlot?.node.stop()
      self.incomingSlot?.node.stop()
      self.primarySlot?.node.volume = 1
      self.incomingSlot?.node.volume = 0

      guard let primarySlot = self.primarySlot, let primaryDeck = primarySlot.deck else {
        self.preparationInFlight = false
        self.preparingQueueIndex = nil
        self.primaryStartOffsetMs = 0
        self.primaryClockAnchor = self.outputSampleTime()
        self.state = "idle"
        self.emitStatus()
        self.finish(result, value: self.diagnostics())
        return
      }

      let incomingSlot = self.incomingSlot
      let incomingDeck = incomingSlot?.deck
      self.preparationInFlight = true
      self.preparingQueueIndex = primaryDeck.queueIndex
      self.state = "preparing"
      self.emitStatus()

      var primaryOutcome: Result<[SmartMixChunk], Error>?
      var incomingOutcome: Result<[SmartMixChunk], Error>?
      let finishStopIfReady = {
        guard let primary = primaryOutcome,
              incomingDeck == nil || incomingOutcome != nil else { return }
        guard token == self.generation,
              primarySlot.deck === primaryDeck,
              incomingDeck == nil || incomingSlot?.deck === incomingDeck else {
          self.finish(result, value: ["stopped": false, "superseded": true])
          return
        }
        self.preparationInFlight = false
        self.preparingQueueIndex = nil
        switch primary {
        case .failure(let error):
          self.state = "error"
          self.lastError = error.localizedDescription
          self.surfaceError("stop_reset_failed", error.localizedDescription, recoverable: true)
          self.finish(result, failure: error)
        case .success(let chunks):
          self.resetSchedule(primarySlot, chunks: chunks)
          if let incomingSlot, let incomingOutcome {
            switch incomingOutcome {
            case .success(let chunks):
              self.resetSchedule(incomingSlot, chunks: chunks)
              incomingSlot.node.volume = 0
            case .failure(let error):
              incomingSlot.clear()
              self.incomingSlot = nil
              self.fallbackReason = "Incoming deck reset failed: \(error.localizedDescription)"
              self.lastError = error.localizedDescription
              self.surfaceError("incoming_reset_failed", self.fallbackReason!, recoverable: true)
            }
          }
          self.primaryStartOffsetMs = 0
          self.primaryClockAnchor = self.outputSampleTime()
          self.state = "stopped"
          let map = self.diagnostics()
          self.emitStatus()
          self.finish(result, value: map)
        }
      }

      primaryDeck.reset(startMs: 0) { outcome in
        self.stateQueue.async {
          primaryOutcome = outcome
          finishStopIfReady()
        }
      }
      if let incomingDeck {
        incomingDeck.reset(startMs: 0) { outcome in
          self.stateQueue.async {
            incomingOutcome = outcome
            finishStopIfReady()
          }
        }
      }
    }
  }

  private func disposeInternal() {
    desiredPlaying = false
    generation &+= 1
    transition = nil
    slotA.clear()
    slotB.clear()
    primarySlot = nil
    incomingSlot = nil
    audioEngine.stop()
    preparationInFlight = false
    preparingQueueIndex = nil
    primaryStartOffsetMs = 0
    primaryClockAnchor = 0
    state = "disposed"
  }

  private func armTransitionClock() {
    guard var value = transition,
          let primaryDeck = value.primarySlot.deck else { return }
    let outputRate = outputSampleRate()
    let remainingMs = max(0, primaryDeck.durationMs - currentPositionMs())
    let remainingFrames = AVAudioFramePosition(Double(remainingMs) * outputRate / 1_000)
    let untilStart = max(0, remainingFrames - value.durationFrames)
    value.startSampleTime = outputSampleTime() + untilStart
    transition = value
    value.primarySlot.node.volume = 1
    value.incomingSlot.node.volume = 0
    if desiredPlaying {
      setRate(1, for: value.incomingSlot)
      let when = AVAudioTime(sampleTime: value.startSampleTime, atRate: outputRate)
      value.incomingSlot.node.play(at: when)
    }
  }

  private func setRate(_ requested: Float, for slot: SmartMixSlot) {
    slot.timePitch.pitch = 0
    slot.timePitch.rate = min(1.03, max(0.97, requested))
  }

  private func tick() {
    guard desiredPlaying else {
      emitStatus()
      return
    }
    if let value = transition {
      let progress = transitionProgress(value)
      value.primarySlot.node.volume = Float(cos(progress * .pi / 2))
      value.incomingSlot.node.volume = Float(sin(progress * .pi / 2))
      if progress >= 1 { completeTransition(value) }
    }
    emitStatus()
  }

  private func transitionProgress(_ value: SmartMixTransition) -> Double {
    let elapsed = outputSampleTime() - value.startSampleTime
    return min(1, max(0, Double(elapsed) / Double(max(1, value.durationFrames))))
  }

  private func completeTransition(_ completed: SmartMixTransition) {
    guard transition != nil, let promoted = completed.incomingSlot.deck else { return }
    generation &+= 1
    completed.primarySlot.clear()
    primarySlot = completed.incomingSlot
    incomingSlot = nil
    transition = nil
    completed.incomingSlot.node.volume = 1
    let elapsedMs = Int64(Double(completed.durationFrames) * 1_000 / outputSampleRate())
    primaryStartOffsetMs = completed.effectiveOffsetMs + elapsedMs
    primaryClockAnchor = outputSampleTime()
    fallbackReason = nil
    state = desiredPlaying ? "playing" : "paused"
    var event = diagnostics()
    event["event"] = "transitionComplete"
    event["activeQueueIndex"] = promoted.queueIndex
    surface(event)
  }

  private func currentPositionMs() -> Int64 {
    guard primarySlot?.deck != nil else { return 0 }
    guard desiredPlaying else { return max(0, primaryStartOffsetMs) }
    let elapsedFrames = max(0, outputSampleTime() - primaryClockAnchor)
    let elapsedMs = Int64(Double(elapsedFrames) * 1_000 / outputSampleRate())
    return max(0, primaryStartOffsetMs + elapsedMs)
  }

  private func outputSampleTime() -> AVAudioFramePosition {
    audioEngine.outputNode.lastRenderTime?.sampleTime
      ?? audioEngine.mainMixerNode.lastRenderTime?.sampleTime
      ?? 0
  }

  private func outputSampleRate() -> Double {
    let rate = audioEngine.outputNode.outputFormat(forBus: 0).sampleRate
    if rate > 0 { return rate }
    return primarySlot?.deck?.sourceSampleRate ?? 48_000
  }

  private func diagnostics() -> [String: Any] {
    let primary = primarySlot?.deck
    let incoming = incomingSlot?.deck
    let outputRate = Int(outputSampleRate().rounded())
    let outputChannels = Int(audioEngine.outputNode.outputFormat(forBus: 0).channelCount)
    let progress = transition.map(transitionProgress) ?? 0
    let buffered = Int64(primarySlot?.scheduledFrames ?? 0)
    var map: [String: Any] = [
      "event": "status",
      "state": state,
      "playing": desiredPlaying,
      "positionMs": currentPositionMs(),
      "durationMs": primary?.durationMs ?? 0,
      "transitionProgress": progress,
      "sampleRate": outputRate,
      "channelCount": outputChannels,
      "outputSampleRate": outputRate,
      "outputChannelCount": outputChannels,
      "primaryConversionActive": primary.map { Int($0.sourceSampleRate) != outputRate } ?? false,
      "incomingConversionActive": incoming.map { Int($0.sourceSampleRate) != outputRate } ?? false,
      "conversionActive": [primary, incoming].compactMap { $0 }.contains {
        Int($0.sourceSampleRate) != outputRate
      },
      "primaryCueConfidence": 0.0,
      "primaryRhythmConfidence": 0.0,
      "primaryRhythmReliable": false,
      "primaryCueOutConfidence": 0.0,
      "primaryCueOutReliable": false,
      "primaryTrailingSilenceMs": 0,
      "primaryFadeDetected": false,
      "primaryKeyConfidence": 0.0,
      "primaryKeyReliable": false,
      "incomingCueConfidence": 0.0,
      "incomingRhythmConfidence": 0.0,
      "incomingRhythmReliable": false,
      "incomingKeyConfidence": 0.0,
      "incomingKeyReliable": false,
      "primaryAppliedGainDb": 0.0,
      "incomingAppliedGainDb": 0.0,
      "transitionConfidence": transition == nil ? 0.0 : 1.0,
      "tempoRatio": 1.0,
      "tempoProcessingActive": false,
      "bufferedFrames": min(Int64(Int.max), buffered),
      "audioTrackUnderruns": audioTrackUnderruns,
      "preparationInFlight": preparationInFlight,
      "focusState": state == "interrupted" ? "interrupted" : "active",
      "recoverable": state != "error",
      "experimental": true,
      "backend": "AVFoundation/AVAssetReader",
      "boundedScheduledBuffersPerDeck": SmartMixDeck.prebufferCount
    ]
    map["activeQueueIndex"] = primary?.queueIndex ?? NSNull()
    map["preparingQueueIndex"] = preparingQueueIndex ?? NSNull()
    map["primarySourceSampleRate"] = primary.map { Int($0.sourceSampleRate.rounded()) } ?? NSNull()
    map["primarySourceChannelCount"] = primary.map { Int($0.sourceChannelCount) } ?? NSNull()
    map["incomingSourceSampleRate"] = incoming.map { Int($0.sourceSampleRate.rounded()) } ?? NSNull()
    map["incomingSourceChannelCount"] = incoming.map { Int($0.sourceChannelCount) } ?? NSNull()
    map["targetIncomingGainDb"] = transition == nil ? NSNull() : 0.0
    map["requestedIncomingOffsetMs"] = transition?.requestedOffsetMs ?? NSNull()
    map["effectiveIncomingOffsetMs"] = transition?.effectiveOffsetMs ?? NSNull()
    map["transitionMode"] = transition == nil ? NSNull() : "basic_crossfade"
    map["transitionReason"] = transition == nil
      ? NSNull()
      : "iOS baseline equal-power AVAudioEngine transition"
    map["keyCompatibility"] = NSNull()
    map["fallbackReason"] = fallbackReason ?? NSNull()
    map["lastError"] = lastError ?? NSNull()
    return map
  }

  private func command(
    _ result: @escaping FlutterResult,
    operation: @escaping () throws -> [String: Any]
  ) {
    stateQueue.async {
      do {
        let value = try operation()
        self.emitStatus()
        self.finish(result, value: value)
      } catch {
        self.lastError = error.localizedDescription
        self.surfaceError("command_failed", error.localizedDescription, recoverable: self.primarySlot != nil)
        self.finish(result, failure: error)
      }
    }
  }

  private func failIncoming(_ error: Error, result: @escaping FlutterResult) {
    fallbackReason = "Incoming deck unavailable: \(error.localizedDescription)"
    lastError = error.localizedDescription
    surfaceError("incoming_prepare_failed", fallbackReason!, recoverable: true)
    finish(result, failure: error)
  }

  private func emitStatus() {
    surface(diagnostics())
  }

  private func surfaceError(_ code: String, _ message: String, recoverable: Bool) {
    var event = diagnostics()
    event["event"] = "error"
    event["code"] = code
    event["message"] = message
    event["recoverable"] = recoverable
    surface(event)
  }

  private func surface(_ event: [String: Any]) {
    guard let sink = eventSink else { return }
    DispatchQueue.main.async { sink(event) }
  }

  private func finish(_ result: @escaping FlutterResult, value: Any) {
    DispatchQueue.main.async { result(value) }
  }

  private func finish(_ result: @escaping FlutterResult, failure: Error) {
    let smartFailure = failure as? SmartMixFailure
    DispatchQueue.main.async {
      result(FlutterError(
        code: smartFailure?.code ?? "smart_mix_error",
        message: failure.localizedDescription,
        details: nil
      ))
    }
  }

  private func string(_ map: [String: Any], _ key: String) -> String? {
    (map[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }

  private func integer(_ map: [String: Any], _ key: String) -> Int? {
    (map[key] as? NSNumber)?.intValue
  }

  private func number(_ map: [String: Any], _ key: String) -> NSNumber? {
    map[key] as? NSNumber
  }

  private func installNotifications() {
    let center = NotificationCenter.default
    notificationTokens.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      queue: nil
    ) { [weak self] note in self?.handleInterruption(note) })
    notificationTokens.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      queue: nil
    ) { [weak self] note in self?.handleRouteChange(note) })
    notificationTokens.append(center.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: audioEngine,
      queue: nil
    ) { [weak self] _ in self?.handleEngineConfigurationChange() })
  }

  private func handleInterruption(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    stateQueue.async {
      if type == .began {
        self.interruptionWasPlaying = self.desiredPlaying
        self.pauseInternal()
        self.state = "interrupted"
        var event = self.diagnostics()
        event["event"] = "interruption"
        event["interruptionType"] = "began"
        self.surface(event)
      } else {
        let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        var resumed = false
        if shouldResume && self.interruptionWasPlaying {
          do {
            try self.playInternal()
            resumed = true
          } catch {
            self.lastError = error.localizedDescription
            self.state = "error"
          }
        } else {
          self.state = self.primarySlot == nil ? "idle" : "paused"
        }
        self.interruptionWasPlaying = false
        var event = self.diagnostics()
        event["event"] = "interruption"
        event["interruptionType"] = "ended"
        event["resumed"] = resumed
        self.surface(event)
      }
    }
  }

  private func handleRouteChange(_ note: Notification) {
    let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
    let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
    stateQueue.async {
      if reason == .oldDeviceUnavailable && self.desiredPlaying {
        self.pauseInternal()
      }
      var event = self.diagnostics()
      event["event"] = "routeChanged"
      event["routeChangeReason"] = reason.rawValue
      self.surface(event)
    }
  }

  private func handleEngineConfigurationChange() {
    stateQueue.async {
      guard self.desiredPlaying, self.primarySlot != nil else { return }
      do {
        if !self.audioEngine.isRunning { try self.ensureEngineRunning() }
        self.emitStatus()
      } catch {
        self.audioTrackUnderruns += 1
        self.lastError = error.localizedDescription
        self.surfaceError("route_reconfigure_failed", error.localizedDescription, recoverable: true)
      }
    }
  }
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}

final class NativeSmartMixPlugin: NSObject, FlutterStreamHandler {
  private static let lock = NSLock()
  private static let plugins = NSMapTable<AnyObject, NativeSmartMixPlugin>(
    keyOptions: .weakMemory,
    valueOptions: .strongMemory
  )

  private let engine = IOSNativeSmartMixEngine.shared
  private let methods: FlutterMethodChannel
  private let events: FlutterEventChannel

  private init(messenger: FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(
      name: "mewsify/smart_mix/methods",
      binaryMessenger: messenger
    )
    events = FlutterEventChannel(
      name: "mewsify/smart_mix/events",
      binaryMessenger: messenger
    )
    super.init()
    methods.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "engine_unavailable", message: "Smart Mix is detached", details: nil))
        return
      }
      self.engine.handle(call, result: result)
    }
    events.setStreamHandler(self)
  }

  static func register(with registrar: FlutterPluginRegistrar) -> NativeSmartMixPlugin {
    let messenger = registrar.messenger()
    lock.lock()
    defer { lock.unlock() }
    if let existing = plugins.object(forKey: messenger as AnyObject) { return existing }
    let plugin = NativeSmartMixPlugin(messenger: messenger)
    plugins.setObject(plugin, forKey: messenger as AnyObject)
    return plugin
  }

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    engine.setEventSink(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    engine.setEventSink(nil)
    return nil
  }
}
