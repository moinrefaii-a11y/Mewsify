import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var nativeSmartMixPlugin: NativeSmartMixPlugin?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Audio-session activation belongs to the selected playback backend. The
    // native Smart Mix engine activates it on play; the legacy just_audio path
    // keeps its own audio_session lifecycle. Activating globally here can race
    // Flutter plugin setup and video/PiP configuration.
    GeneratedPluginRegistrant.register(with: self)
    // Register against this Flutter engine's messenger. audio_service remains
    // the sole remote-command/Now Playing owner.
    if let registrar = registrar(forPlugin: "NativeSmartMixPlugin") {
      nativeSmartMixPlugin = NativeSmartMixPlugin.register(with: registrar)
    } else {
      print("Native Smart Mix registration failed: Flutter registrar unavailable")
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
