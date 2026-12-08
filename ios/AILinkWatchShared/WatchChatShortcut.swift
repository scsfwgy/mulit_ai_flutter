import Foundation

/// A local launch route shared by the watch app and its complication extension.
/// The extension needs no access to settings, credentials, audio, or chat history.
enum WatchChatShortcut {
  static let kind = "AILinkChatLauncher"

  static var scheme: String {
    Bundle.main.object(forInfoDictionaryKey: "AILinkWatchURLScheme") as? String ?? "ailink-watch"
  }

  static var chatURL: URL {
    URL(string: "\(scheme)://chat")!
  }

  static func opensChat(_ url: URL) -> Bool {
    url.scheme == scheme && url.host == "chat"
  }
}

enum WatchRecordingShortcut {
  static let kind = "AILinkRecordingLauncher"
  static let account = "quick_recording_status"

  struct Snapshot: Codable, Equatable {
    let language: String
    let recording: Bool
  }

  static var recordingURL: URL {
    URL(string: "\(WatchChatShortcut.scheme)://recording")!
  }

  static func opensRecording(_ url: URL) -> Bool {
    // Cached start and finish links must also leave the recorder untouched.
    url.scheme == WatchChatShortcut.scheme && url.host == "recording"
  }
}
