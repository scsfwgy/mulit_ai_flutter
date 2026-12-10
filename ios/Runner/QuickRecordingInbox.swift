import AVFoundation
import Flutter
import Foundation
import WatchConnectivity

final class QuickRecordingInbox {
  static let shared = QuickRecordingInbox()
  private let root: URL
  private let queue = DispatchQueue(label: "com.maxhall.ailink.quick-recording.inbox")
  private var updates: FlutterMethodChannel?
  private var tombstones: URL { root.appendingPathComponent("deleted") }

  init(root: URL = QuickRecordingWire.root) { self.root = root }

  private func directory(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
  private func audioMarker(_ id: String) -> URL {
    directory(id).appendingPathComponent("audio-removed")
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "between_models/quick_recordings", binaryMessenger: messenger
    )
    updates = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "delete", "deleteAudio":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id) else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        self.mutate(result) {
          if call.method == "deleteAudio" { try self.deleteAudio(id) }
          else { try self.delete(id) }
        }
      case "clear":
        self.mutate(result) {
          let root = self.root
          guard FileManager.default.fileExists(atPath: root.path) else { return }
          let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
          for folder in folders where QuickRecordingWire.validID(folder.lastPathComponent) {
            try self.delete(folder.lastPathComponent)
          }
        }
      case "transcribe", "analyze", "pcm", "waveform":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id),
              let index = args["index"] as? Int, (0..<1_000_000).contains(index) else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        let directory = self.directory(id)
        let manifest = directory.appendingPathComponent("part-\(index).json")
        guard let part = QuickRecordingWire.read(manifest, as: QuickRecordingPart.self),
              part.isValid, part.id == id, part.index == index else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        let audio = directory.appendingPathComponent(part.audioName)
        let recognizer = SenseVoiceRecognizer.shared
        if call.method == "pcm" {
          recognizer.pcmFile(audio) {
            switch $0 {
            case .success(let pcm): result(FlutterStandardTypedData(bytes: pcm))
            case .failure: result(FlutterError(code: "invalid_recording", message: nil, details: nil))
            }
          }
        } else if call.method == "waveform" {
          recognizer.waveformFile(audio) {
            self.reply($0.map { FlutterStandardTypedData(bytes: $0) }, result: result)
          }
        } else if call.method == "analyze" {
          recognizer.analyzeFile(audio, transcribe: args["transcribe"] as? Bool == true) {
            self.reply($0, result: result)
          }
        } else {
          let model: SenseVoiceRecognizer.Model
          if let raw = args["model"] as? String {
            guard let parsed = SenseVoiceRecognizer.Model(rawValue: raw) else {
              result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
            }
            model = parsed
          } else {
            model = .senseVoice
          }
          recognizer.transcribeFile(audio, model: model) { self.reply($0, result: result) }
        }
      case "diarizeSpeakers":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id),
              let clips = try? self.recordingClips(id) else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        SenseVoiceRecognizer.shared.diarizeClips(clips) {
          self.reply($0, result: result)
        }
      case "transcribeSegments":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id),
              let index = args["index"] as? Int, (0..<1_000_000).contains(index),
              let rawModel = args["model"] as? String,
              let model = SenseVoiceRecognizer.Model(rawValue: rawModel),
              let rawSegments = args["segments"] as? [[String: Any]] else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        let directory = self.directory(id)
        let manifest = directory.appendingPathComponent("part-\(index).json")
        guard let part = QuickRecordingWire.read(manifest, as: QuickRecordingPart.self),
              part.isValid, part.id == id, part.index == index else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        var parsed: [SenseVoiceRecognizer.ClipSegment] = []
        for item in rawSegments {
          guard let start = item["start"] as? Int,
                let end = item["end"] as? Int,
                let speakers = item["speakers"] as? [Int],
                start >= 0, end > start, !speakers.isEmpty,
                speakers.allSatisfy({ $0 > 0 }) else {
            result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
          }
          let globalStart = (item["globalStart"] as? Int64)
            ?? (item["globalStart"] as? Int).map(Int64.init)
            ?? (max(0, part.startedAt - part.createdAt) + Int64(start))
          parsed.append(SenseVoiceRecognizer.ClipSegment(
            startMs: start, endMs: end, globalStartMs: globalStart, speakers: speakers
          ))
        }
        let audio = directory.appendingPathComponent(part.audioName)
        SenseVoiceRecognizer.shared.transcribeSegments(audio, segments: parsed, model: model) {
          self.reply($0, result: result)
        }
      case "transcribeSpeakers":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id),
              let value = args["model"] as? String,
              let model = SenseVoiceRecognizer.Model(rawValue: value),
              let clips = try? self.recordingClips(id) else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        SenseVoiceRecognizer.shared.transcribeSpeakers(clips, model: model) {
          self.reply($0, result: result)
        }
      case "export":
        guard let id = args["id"] as? String, QuickRecordingWire.validID(id) else {
          result(FlutterError(code: "invalid_recording", message: nil, details: nil)); return
        }
        Task { @MainActor in
          do { result(try await self.export(id).path) }
          catch { result(FlutterError(code: "recording_export", message: nil, details: nil)) }
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func reply<T>(_ value: Result<T, Error>, result: FlutterResult) {
    switch value {
    case .success(let value): result(value)
    case .failure: result(FlutterError(code: "transcription_failed", message: nil, details: nil))
    }
  }

  // WCSession removes its temporary file as soon as the delegate returns.
  func receive(_ file: WCSessionFile, session: WCSession) {
    guard let metadata = file.metadata,
          let part = QuickRecordingWire.fromMessage(metadata, as: QuickRecordingPart.self),
          part.isValid else { return }
    if persistPart(file.fileURL, part: part), let data = try? JSONEncoder().encode(
      QuickRecordingReceipt(id: part.id, index: part.index, checksum: part.checksum)
    ) {
      if session.activationState == .activated {
        session.transferUserInfo(["kind": QuickRecordingWire.receipt, "recording": data])
      }
      changed()
    }
  }

  func persistPart(_ source: URL, part: QuickRecordingPart) -> Bool {
    guard part.isValid else { return false }
    return queue.sync {
      if isDeleted(part.id) || FileManager.default.fileExists(atPath: audioMarker(part.id).path) {
        return true
      }
      do {
        let directory = directory(part.id)
        let manifest = directory.appendingPathComponent(part.manifestName)
        let destination = directory.appendingPathComponent(part.audioName)
        if let existing = QuickRecordingWire.read(manifest, as: QuickRecordingPart.self) {
          guard existing.checksum == part.checksum else { return false }
          if (try? QuickRecordingWire.digest(destination)) == existing.checksum { return true }
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = attributes[.size] as? Int, (1...QuickRecordingWire.maxPartBytes).contains(size),
              try QuickRecordingWire.digest(source) == part.checksum else { return false }
        try createDirectory(directory)
        if FileManager.default.fileExists(atPath: destination.path) {
          try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
          ofItemAtPath: destination.path
        )
        try QuickRecordingWire.save(part, at: manifest)
        return true
      } catch { return false }
    }
  }

  func receiveState(_ message: [String: Any]) {
    guard let state = QuickRecordingWire.fromMessage(message, as: QuickRecordingState.self),
          state.isValid else { return }
    queue.async {
      guard !self.isDeleted(state.id) else { return }
      let directory = self.directory(state.id)
      let file = directory.appendingPathComponent("state.json")
      let old = QuickRecordingWire.read(file, as: QuickRecordingState.self)
      if let old, state.revision <= old.revision { return }
      do {
        try self.createDirectory(directory)
        try QuickRecordingWire.save(state, at: file)
        self.changed()
      } catch {}
    }
  }

  private func isDeleted(_ id: String) -> Bool {
    FileManager.default.fileExists(atPath: tombstones.appendingPathComponent(id).path)
  }

  private func delete(_ id: String) throws {
    try createDirectory(tombstones)
    try Data().write(to: tombstones.appendingPathComponent(id), options: .atomic)
    let directory = directory(id)
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  private func recordingClips(_ id: String) throws -> [SenseVoiceRecognizer.RecordingClip] {
    let folder = directory(id)
    guard let state = QuickRecordingWire.read(folder.appendingPathComponent("state.json"), as: QuickRecordingState.self),
          state.isValid, state.id == id, state.phase == .finished, state.partCount > 0,
          !FileManager.default.fileExists(atPath: audioMarker(id).path) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let audio = try audioFiles(id)
    guard audio.count == state.partCount else { throw CocoaError(.fileReadCorruptFile) }
    return try audio.enumerated().map { index, audio in
      let manifest = folder.appendingPathComponent("part-\(index).json")
      guard let part = QuickRecordingWire.read(manifest, as: QuickRecordingPart.self), part.isValid,
            part.id == id, part.index == index, part.audioName == audio.lastPathComponent else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return SenseVoiceRecognizer.RecordingClip(url: audio, offsetMs: max(0, part.startedAt - part.createdAt))
    }
  }

  private func audioFiles(_ id: String) throws -> [URL] {
    let folder = directory(id)
    return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .compactMap { url -> (Int, URL)? in
        let name = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "m4a", name.hasPrefix("part-"),
              let part = Int(name.dropFirst(5)), part >= 0 else { return nil }
        return (part, url)
      }
      .sorted { $0.0 < $1.0 }.map { $0.1 }
  }

  func deleteOriginalAudio(_ id: String) throws {
    guard QuickRecordingWire.validID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
    try queue.sync { try deleteAudio(id) }
  }

  private func deleteAudio(_ id: String) throws {
    let folder = directory(id)
    guard let state = QuickRecordingWire.read(folder.appendingPathComponent("state.json"), as: QuickRecordingState.self),
          state.isValid, state.phase == .finished else { throw CocoaError(.fileWriteUnknown) }
    let files = try audioFiles(id)
    let marker = audioMarker(id)
    if !FileManager.default.fileExists(atPath: marker.path) {
      guard files.count == state.partCount,
            files.enumerated().allSatisfy({ $0.element.lastPathComponent == "part-\($0.offset).m4a" }) else {
        throw CocoaError(.fileWriteUnknown)
      }
      try Data().write(to: marker, options: .atomic)
    }
    for file in files { try FileManager.default.removeItem(at: file) }
  }

  private func export(_ id: String) async throws -> URL {
    let files = try audioFiles(id)
    let composition = AVMutableComposition()
    guard !files.isEmpty, let output = composition.addMutableTrack(
      withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
    ) else { throw CocoaError(.fileReadNoSuchFile) }
    var offset = CMTime.zero
    for file in files {
      let asset = AVURLAsset(url: file)
      guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let range = try await track.load(.timeRange)
      try output.insertTimeRange(range, of: track, at: offset)
      offset = CMTimeAdd(offset, range.duration)
    }
    guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let destination = FileManager.default.temporaryDirectory
      .appendingPathComponent("AILink-Recording-\(UUID().uuidString).m4a")
    exporter.outputURL = destination
    exporter.outputFileType = .m4a
    await exporter.export()
    guard exporter.status == .completed else {
      try? FileManager.default.removeItem(at: destination)
      throw exporter.error ?? CocoaError(.fileWriteUnknown)
    }
    return destination
  }

  private func createDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    )
  }

  private func mutate(_ result: @escaping FlutterResult, action: @escaping () throws -> Void) {
    queue.async {
      do {
        try action()
        self.changed()
        DispatchQueue.main.async { result(nil) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "recording_storage", message: nil, details: nil))
        }
      }
    }
  }

  private func changed() {
    DispatchQueue.main.async { self.updates?.invokeMethod("changed", arguments: nil) }
  }
}
