import CryptoKit
import Foundation

enum QuickRecordingWire {
  static let part = "quick-recording-part"
  static let status = "quick-recording-status"
  static let receipt = "quick-recording-receipt"
  static let maxPartBytes = 4 * 1024 * 1024

  static var root: URL {
    var base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    #if os(macOS)
    if let bundleId = Bundle.main.bundleIdentifier {
      base = base.appendingPathComponent(bundleId, isDirectory: true)
    }
    #endif
    return base.appendingPathComponent("quick_recordings", isDirectory: true)
  }

  static func directory(_ id: String) -> URL {
    root.appendingPathComponent(id, isDirectory: true)
  }

  static func timestamp() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

  static func validID(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString == id }

  static func save<T: Encodable>(_ value: T, at url: URL) throws {
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
  }

  static func read<T: Decodable>(_ url: URL, as type: T.Type) -> T? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  static func fromMessage<T: Decodable>(_ message: [String: Any], as type: T.Type) -> T? {
    guard let data = message["recording"] as? Data, data.count <= 2_048 else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  static func digest(_ file: URL) throws -> String {
    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
    guard !bytes.isEmpty, bytes.count <= maxPartBytes else { throw CocoaError(.fileReadCorruptFile) }
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
}

struct QuickRecordingPart: Codable {
  let id: String
  let index: Int
  let createdAt: Int64
  let startedAt: Int64
  let durationMs: Int
  let checksum: String

  var key: String { "\(id):\(index)" }
  var audioName: String { "part-\(index).m4a" }
  var manifestName: String { "part-\(index).json" }
  var isValid: Bool {
    QuickRecordingWire.validID(id) && (0..<1_000_000).contains(index)
      && createdAt > 0 && startedAt > 0 && (1...40_000).contains(durationMs)
      && checksum.utf8.count == 64 && checksum.utf8.allSatisfy {
        (48...57).contains($0) || (97...102).contains($0)
      }
  }
}

struct QuickRecordingState: Codable {
  enum Phase: String, Codable { case recording, paused, interrupted, finished }
  let id: String
  let createdAt: Int64
  var revision: Int
  var phase: Phase
  var partCount: Int
  var recordedMs: Int
  // Older sessions may already have published their status to the phone.
  var deferSyncUntilMinimumDuration: Bool? = nil

  var isBelowSyncMinimum: Bool {
    deferSyncUntilMinimumDuration == true && recordedMs < 5_000
  }

  var isValid: Bool {
    QuickRecordingWire.validID(id) && createdAt > 0
      && revision >= 0 && (0...1_000_000).contains(partCount) && recordedMs >= 0
  }
}

struct QuickRecordingReceipt: Codable {
  let id: String
  let index: Int
  let checksum: String
}
