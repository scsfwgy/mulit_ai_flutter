import ActivityKit
import Foundation

@available(iOS 16.2, *)
struct RecordingAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    let label: String
    let started: Date
    let paused: String?
  }
}
