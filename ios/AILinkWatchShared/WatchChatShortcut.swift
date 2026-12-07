import Foundation

/// A local launch route shared by the watch app and its complication extension.
/// The extension needs no access to settings, credentials, audio, or chat history.
enum WatchChatShortcut {
  static let kind = "AILinkChatLauncher"

  static var chatURL: URL {
    let scheme = Bundle.main.object(forInfoDictionaryKey: "AILinkWatchURLScheme") as? String ?? "ailink-watch"
    return URL(string: "\(scheme)://chat")!
  }

  static func opensChat(_ url: URL) -> Bool {
    url.scheme == chatURL.scheme && url.host == "chat"
  }
}

enum WatchRecordingShortcut {
  static let kind = "AILinkRecordingLauncher"
  static let account = "quick_recording_status"

  enum Action: Equatable { case open, start, finish(UUID) }

  struct Snapshot: Codable, Equatable {
    let id: UUID?
    let recording: Bool
    let chinese: Bool
  }

  static func url(_ snapshot: Snapshot) -> URL {
    var components = URLComponents()
    components.scheme = WatchChatShortcut.chatURL.scheme
    components.host = "recording"
    if let id = snapshot.id {
      components.queryItems = [URLQueryItem(name: "finish", value: id.uuidString)]
    } else {
      components.queryItems = [URLQueryItem(name: "start", value: "1")]
    }
    return components.url!
  }

  static func action(_ url: URL) -> Action? {
    guard url.scheme == WatchChatShortcut.chatURL.scheme, url.host == "recording" else { return nil }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    guard let item = items?.first, items?.count == 1 else { return .open }
    if item.name == "start", item.value == "1" { return .start }
    if item.name == "finish", let id = item.value.flatMap(UUID.init(uuidString:)) { return .finish(id) }
    return .open
  }
}
