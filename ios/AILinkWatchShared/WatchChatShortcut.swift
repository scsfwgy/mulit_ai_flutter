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

  enum Action: Equatable { case open, toggle, start, finish(UUID) }

  struct Snapshot: Codable, Equatable {
    let language: String
  }

  static var toggleURL: URL {
    URL(string: "\(WatchChatShortcut.scheme)://recording/toggle")!
  }

  static func action(_ url: URL) -> Action? {
    guard url.scheme == WatchChatShortcut.scheme, url.host == "recording" else { return nil }
    if url == toggleURL { return .toggle }
    // Older complication timelines may still send the original explicit actions.
    guard url.path.isEmpty else { return .open }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    guard let item = items?.first, items?.count == 1 else { return .open }
    if item.name == "start", item.value == "1" { return .start }
    if item.name == "finish", let id = item.value.flatMap(UUID.init(uuidString:)) { return .finish(id) }
    return .open
  }
}
