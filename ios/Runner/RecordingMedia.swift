import ActivityKit
import Flutter
import MediaPlayer

/// Only generic labels and timing leave the app UI, never transcript or file names.
final class RecordingMedia {
  private let channel: FlutterMethodChannel
  private var targets: [(MPRemoteCommand, Any)] = []
  private var updates: Task<Void, Never>?

  init(_ messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "between_models/recording_media", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      let data = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "capture": self?.capture(data)
      case "playback": self?.playback(data)
      case "close": self?.close()
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
    capture([:])
  }

  private func capture(_ data: [String: Any]) {
    guard #available(iOS 16.2, *) else { return }
    let previous = updates
    updates = Task { @MainActor in
      await previous?.value
      let activities = Activity<RecordingAttributes>.activities
      guard let label = data["label"] as? String, let ms = data["position"] as? Int else {
        for activity in activities { await activity.end(nil, dismissalPolicy: .immediate) }
        return
      }
      let state = RecordingAttributes.ContentState(label: label,
        started: Date().addingTimeInterval(-Double(ms) / 1000), paused: data["paused"] as? String)
      let content = ActivityContent(state: state, staleDate: nil)
      if let existing = activities.first {
        await existing.update(content)
      } else if ActivityAuthorizationInfo().areActivitiesEnabled {
        _ = try? Activity.request(attributes: RecordingAttributes(), content: content)
      }
    }
  }

  private func bind(_ command: MPRemoteCommand, _ action: String) {
    let token = command.addTarget { [weak self] event in
      let position = (event as? MPChangePlaybackPositionCommandEvent).map { Int($0.positionTime * 1000) }
      DispatchQueue.main.async { self?.channel.invokeMethod(action, arguments: position) }
      return .success
    }
    targets.append((command, token))
  }

  private func playback(_ data: [String: Any]) {
    guard let label = data["label"] as? String, let position = data["position"] as? Int,
          let duration = data["duration"] as? Int, let rate = data["speed"] as? Double else { return }
    if targets.isEmpty {
      let commands = MPRemoteCommandCenter.shared()
      bind(commands.playCommand, "play")
      bind(commands.pauseCommand, "pause")
      bind(commands.togglePlayPauseCommand, "toggle")
      bind(commands.changePlaybackPositionCommand, "seek")
      commands.skipForwardCommand.preferredIntervals = [15]
      commands.skipBackwardCommand.preferredIntervals = [15]
      bind(commands.skipForwardCommand, "forward")
      bind(commands.skipBackwardCommand, "back")
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [
      MPMediaItemPropertyTitle: label,
      MPMediaItemPropertyPlaybackDuration: Double(duration) / 1000,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(position) / 1000,
      MPNowPlayingInfoPropertyPlaybackRate: rate
    ]
  }

  func close() {
    guard !targets.isEmpty else { return }
    for (command, token) in targets { command.removeTarget(token) }
    targets.removeAll()
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }
}
