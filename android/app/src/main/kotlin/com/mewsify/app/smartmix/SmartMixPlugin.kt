package com.mewsify.app.smartmix

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Engine-scoped bridge so Activity detach/recreation cannot stop playback. */
class SmartMixPlugin : FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private var engine: SmartMixEngine? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val methods = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL)
        val events = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        engine = SmartMixEngine(binding.applicationContext) { event ->
            eventSink?.success(event)
        }
        methodChannel = methods
        eventChannel = events
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        eventSink = null
        engine?.dispose()
        engine = null
        methodChannel = null
        eventChannel = null
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        eventSink = sink
        engine?.getDiagnostics { _ -> Unit }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val nativeEngine = engine
        if (nativeEngine == null) {
            result.error("engine_unavailable", "Smart Mix engine is detached", null)
            return
        }
        try {
            when (call.method) {
                "preparePair" -> preparePair(nativeEngine, call, result)
                "prepareNext" -> nativeEngine.prepareNext(
                    call.requiredString("url"),
                    call.intValue("index", "queueIndex") ?: error("index is required"),
                    result.completion(),
                )
                "play" -> nativeEngine.play(result.completion())
                "pause" -> nativeEngine.pause(result.completion())
                "seek" -> nativeEngine.seek(
                    call.longValue("positionMs") ?: error("positionMs is required"),
                    result.completion(),
                )
                "setTransition" -> nativeEngine.setTransition(
                    call.longValue("durationMs") ?: error("durationMs is required"),
                    call.longValue("incomingOffsetMs") ?: 0L,
                    result.completion(),
                )
                "cancelTransition" -> nativeEngine.cancelTransition(result.completion())
                "stop" -> nativeEngine.stop(result.completion())
                "dispose" -> nativeEngine.dispose(result.completion())
                "getDiagnostics" -> nativeEngine.getDiagnostics(result.completion())
                else -> result.notImplemented()
            }
        } catch (failure: Throwable) {
            result.error("invalid_arguments", failure.message, null)
        }
    }

    private fun preparePair(
        nativeEngine: SmartMixEngine,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val primary = call.mapValue("primary")
        val secondary = call.mapValue("secondary")
        val primaryUrl = primary?.stringValue("url")
            ?: call.stringValue("primaryUrl")
            ?: error("primaryUrl is required")
        val primaryIndex = primary?.intValue("index", "queueIndex")
            ?: call.intValue("primaryIndex")
            ?: error("primaryIndex is required")
        val secondaryUrl = secondary?.stringValue("url") ?: call.stringValue("secondaryUrl")
        val secondaryIndex = secondary?.intValue("index", "queueIndex")
            ?: call.intValue("secondaryIndex")
        nativeEngine.preparePair(
            primaryUrl,
            primaryIndex,
            secondaryUrl,
            secondaryIndex,
            result.completion(),
        )
    }
    @Suppress("UNCHECKED_CAST")
    private fun MethodCall.mapValue(key: String): Map<String, Any?>? =
        argument<Any?>(key) as? Map<String, Any?>

    private fun MethodCall.stringValue(key: String): String? = argument<String>(key)

    private fun MethodCall.requiredString(key: String): String =
        stringValue(key)?.takeIf { it.isNotBlank() } ?: error("$key is required")

    private fun MethodCall.longValue(key: String): Long? =
        (argument<Any?>(key) as? Number)?.toLong()

    private fun MethodCall.intValue(vararg keys: String): Int? =
        keys.firstNotNullOfOrNull { key ->
            (argument<Any?>(key) as? Number)?.toInt()
        }

    private fun Map<String, Any?>.stringValue(key: String): String? = this[key] as? String

    private fun Map<String, Any?>.intValue(vararg keys: String): Int? =
        keys.firstNotNullOfOrNull { key -> (this[key] as? Number)?.toInt() }

    private fun MethodChannel.Result.completion(): Completion = { outcome ->
        outcome.fold(
            onSuccess = { success(it) },
            onFailure = { failure ->
                error(
                    "smart_mix_error",
                    failure.message ?: failure.javaClass.simpleName,
                    null,
                )
            },
        )
    }

    companion object {
        const val METHOD_CHANNEL = "mewsify/smart_mix/methods"
        const val EVENT_CHANNEL = "mewsify/smart_mix/events"
    }
}
