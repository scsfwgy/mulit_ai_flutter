import AVFoundation
import Combine
import Foundation
import WatchConnectivity
import WidgetKit
import WatchKit

/// One capture tap feeds consecutive files, so rotating files keeps the microphone open.
private final class QuickRecordingWriter {
  private let queue = DispatchQueue(label: "com.maxhall.ailink.quick-recording.writer")
  private let pending = DispatchSemaphore(value: 32)
  private let recording: QuickRecordingState
  private let format: AVAudioFormat
  private let onPart: (Int, Int) -> Void
  private let onFailure: () -> Void
  private let meterLock = NSLock()
  private var levels = Array(repeating: Float.zero, count: 33)
  private var meterFrames = 0
  private var peak: Float = 0

  func samples() -> [Float] { meterLock.withLock { levels } }

  private func meter(_ buffer: AVAudioPCMBuffer) {
    guard let data = buffer.floatChannelData?[0] else { return }
    for i in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
      peak = max(peak, abs(data[i]))
    }
    meterFrames += Int(buffer.frameLength)
    guard meterFrames >= Int(format.sampleRate / 14) else { return }
    let value = min(1, sqrt(peak * 2))
    meterLock.withLock {
      levels.removeFirst()
      levels.append(value)
    }
    meterFrames = 0
    peak = 0
  }

  private var file: AVAudioFile?
  private var frames: AVAudioFramePosition = 0
  private var recordedMs: Int
  private var index: Int
  private var failed = false
  private var stopped = false

  init(state: QuickRecordingState, format: AVAudioFormat,
       onPart: @escaping (Int, Int) -> Void, onFailure: @escaping () -> Void) {
    recording = state
    index = state.partCount
    recordedMs = state.recordedMs
    self.format = format
    self.onPart = onPart
    self.onFailure = onFailure
  }

  private var directory: URL { QuickRecordingWire.directory(recording.id) }
  private var temporary: URL { directory.appendingPathComponent("capturing.m4a") }

  func capture(_ input: AVAudioPCMBuffer) {
    guard input.frameLength > 0 else { return }
    guard pending.wait(timeout: .now()) == .success else {
      onFailure()
      return
    }
    guard let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else {
      pending.signal()
      onFailure()
      return
    }
    copy.frameLength = input.frameLength
    let from = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
    let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    for (source, destination) in zip(from, to) {
      if let a = source.mData, let b = destination.mData {
        memcpy(b, a, Int(source.mDataByteSize))
      }
    }
    queue.async {
      defer { self.pending.signal() }
      guard !self.failed, !self.stopped else { return }
      do {
        if self.file == nil {
          try? FileManager.default.removeItem(at: self.temporary)
          self.file = try AVAudioFile(forWriting: self.temporary, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: self.format.sampleRate,
            AVNumberOfChannelsKey: self.format.channelCount,
            AVEncoderBitRateKey: 48_000,
          ], commonFormat: self.format.commonFormat, interleaved: self.format.isInterleaved)
        }
        try self.file?.write(from: copy)
        self.meter(copy)
        self.frames += AVAudioFramePosition(copy.frameLength)
        if self.frames >= AVAudioFramePosition(self.format.sampleRate * 25) {
          try self.seal()
        }
      } catch {
        self.failed = true
        self.onFailure()
      }
    }
  }

  func finish() -> (count: Int, recordedMs: Int, failed: Bool) {
    queue.sync {
      stopped = true
      do { try seal() } catch { failed = true }
      return (index, recordedMs, failed)
    }
  }

  private func seal() throws {
    guard file != nil else { return }
    file = nil
    defer { frames = 0 }
    guard frames > 0 else { return }
    let part = QuickRecordingPart(
      id: recording.id, index: index, createdAt: recording.createdAt,
      startedAt: recording.createdAt + Int64(recordedMs),
      durationMs: max(1, Int(Double(frames) * 1_000 / format.sampleRate)),
      checksum: try QuickRecordingWire.digest(temporary)
    )
    guard part.isValid else { throw CocoaError(.fileWriteUnknown) }
    let destination = directory.appendingPathComponent(part.audioName)
    if FileManager.default.fileExists(atPath: destination.path) {
      try FileManager.default.removeItem(at: destination)
    }
    try FileManager.default.moveItem(at: temporary, to: destination)
    try QuickRecordingWire.save(part, at: directory.appendingPathComponent(part.manifestName))
    index += 1
    recordedMs += part.durationMs
    onPart(index, recordedMs)
  }
}

@MainActor
final class WatchQuickRecording: ObservableObject {
  @Published private(set) var state: QuickRecordingState? {
    didSet {
      if oldValue?.phase != state?.phase { publishShortcut() }
    }
  }
  private enum Startup: Equatable {
    case idle, requesting(UUID), animating
  }

  @Published private var startup = Startup.idle
  @Published private(set) var storageError = false
  @Published private(set) var permissionDenied = false
  private var engine: AVAudioEngine?
  private var writer: QuickRecordingWriter?
  private var startedAt: Date?
  private var elapsedBeforeStart: TimeInterval = 0
  private var interruption: NSObjectProtocol?
  private var routeChange: NSObjectProtocol?
  private var recentlySent: [String: Date] = [:]
  private var retry: Task<Void, Never>?
  private var lastSentStates: [String: Int] = [:]

  enum Outcome { case discarded, pending, received }
  @Published private(set) var outcome: Outcome?
  private var finishedID: String?
  var samples: [Float] { writer?.samples() ?? [] }

  var requesting: Bool {
    if case .requesting = startup { return true }
    return false
  }

  var animatingStart: Bool { startup == .animating }
  var ownsMicrophone: Bool { startup != .idle || engine != nil }
  var isRecording: Bool { state?.phase == .recording && engine != nil }
  func elapsed(at date: Date) -> Int {
    Int(elapsedBeforeStart + (startedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0))
  }

  init() {
    for directory in folders() {
      let file = directory.appendingPathComponent("state.json")
      guard var saved = QuickRecordingWire.read(file, as: QuickRecordingState.self), saved.isValid else { continue }
      let existing = parts(in: directory)
      saved.partCount = max(saved.partCount, (existing.map(\.index).max() ?? -1) + 1)
      for part in existing {
        saved.recordedMs = max(saved.recordedMs, Int(part.startedAt - saved.createdAt) + part.durationMs)
      }
      if saved.phase == .recording {
        saved.phase = .interrupted
        saved.revision += 1
        try? QuickRecordingWire.save(saved, at: file)
      }
      if saved.phase != .finished && saved.createdAt > (state?.createdAt ?? 0) {
        state = saved
        elapsedBeforeStart = Double(saved.recordedMs) / 1_000
      }
    }
    interruption = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] notice in
      if notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
        Task { @MainActor in self?.pause(interrupted: true) }
      }
    }
    routeChange = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
    ) { [weak self] notice in
      let changed = notice.object as? AVAudioEngine
      Task { @MainActor in
        if let engine = self?.engine, changed === engine, !engine.isRunning {
          self?.pause(interrupted: true)
        }
      }
    }
  }

  func toggle() {
    if isRecording { pause(); WKInterfaceDevice.current().play(.click); return }
    guard !ownsMicrophone else { return }
    outcome = nil
    finishedID = nil
    storageError = false
    permissionDenied = false
    switch AVAudioApplication.shared.recordPermission {
    case .granted:
      beginAuthorizedStart()
    case .denied:
      permissionDenied = true
    default:
      let request = UUID()
      startup = .requesting(request)
      AVAudioApplication.requestRecordPermission { [weak self] granted in
        Task { @MainActor in
          guard let self, self.startup == .requesting(request) else { return }
          if granted {
            self.beginAuthorizedStart()
          } else {
            self.permissionDenied = true
            self.startup = .idle
          }
        }
      }
    }
  }

  private func beginAuthorizedStart() {
    if state == nil {
      startup = .animating
    } else {
      start()
      startup = .idle
    }
  }

  func finishStartAnimation() {
    guard animatingStart else { return }
    start()
    startup = .idle
  }

  func cancelPendingStart() {
    if startup != .idle { startup = .idle }
  }

  private func start() {
    let audio = AVAudioSession.sharedInstance()
    let capture = AVAudioEngine()
    let new = state ?? QuickRecordingState(
      id: UUID().uuidString, createdAt: QuickRecordingWire.timestamp(),
      revision: 0, phase: .paused, partCount: 0, recordedMs: 0,
      deferSyncUntilMinimumDuration: true
    )
    do {
      let directory = QuickRecordingWire.directory(new.id)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
      )
      try audio.setCategory(.record)
      try audio.setActive(true)
      let input = capture.inputNode
      let format = input.outputFormat(forBus: 0)
      guard format.sampleRate > 0, format.channelCount > 0 else {
        throw CocoaError(.fileWriteUnknown)
      }
      let writer = QuickRecordingWriter(
        state: new, format: format,
        onPart: { [weak self] count, duration in
          Task { @MainActor in self?.partSaved(id: new.id, count: count, duration: duration) }
        },
        onFailure: { [weak self, weak capture] in
          Task { @MainActor in
            if let capture, self?.engine === capture {
              self?.pause(interrupted: true, error: true)
            }
          }
        }
      )
      try save(new, phase: .recording)
      input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
        writer.capture(buffer)
      }
      do {
        capture.prepare()
        try capture.start()
      } catch {
        input.removeTap(onBus: 0)
        _ = writer.finish()
        throw error
      }
      self.writer = writer
      engine = capture
      startedAt = Date()
      WKInterfaceDevice.current().play(.start)
      objectWillChange.send()
    } catch {
      try? audio.setActive(false, options: .notifyOthersOnDeactivation)
      if let state, state.id == new.id { try? save(state, phase: .interrupted) }
      storageError = true
    }
    sync()
  }

  func pause(interrupted: Bool = false, error: Bool = false) {
    guard let engine, let writer, let state else { return }
    startedAt = nil
    self.engine = nil
    self.writer = nil
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    let outcome = writer.finish()
    elapsedBeforeStart = Double(outcome.recordedMs) / 1_000
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    let failed = error || outcome.failed
    var stopped = state
    stopped.partCount = outcome.count
    stopped.recordedMs = outcome.recordedMs
    do { try save(stopped, phase: (interrupted || failed) ? .interrupted : .paused) }
    catch {
      stopped.phase = .interrupted
      self.state = stopped
      storageError = true
    }
    if failed { storageError = true }
    sync()
  }

  func finish() {
    if isRecording { pause() }
    guard let state else { return }
    do {
      if state.isBelowSyncMinimum {
        try FileManager.default.removeItem(at: QuickRecordingWire.directory(state.id))
      } else {
        try save(state, phase: .finished)
        finishedID = state.id
      }
      outcome = state.isBelowSyncMinimum ? .discarded :
        (parts(in: QuickRecordingWire.directory(state.id)).isEmpty ? .received : .pending)
      WKInterfaceDevice.current().play(state.isBelowSyncMinimum ? .notification : .success)
      self.state = nil
      elapsedBeforeStart = 0
      storageError = false
      sync()
    } catch { storageError = true }
  }

  func clear() {
    cancelPendingStart()
    pause()
    retry?.cancel()
    retry = nil
    let session = WCSession.default
    session.outstandingFileTransfers.filter {
      $0.file.metadata?["kind"] as? String == QuickRecordingWire.part
    }.forEach { $0.cancel() }
    session.outstandingUserInfoTransfers.filter {
      $0.userInfo["kind"] as? String == QuickRecordingWire.status
    }.forEach { $0.cancel() }
    try? FileManager.default.removeItem(at: QuickRecordingWire.root)
    state = nil
    elapsedBeforeStart = 0
    recentlySent.removeAll()
    lastSentStates.removeAll()
    outcome = nil
    finishedID = nil
    storageError = false
    permissionDenied = false
  }

  private func save(_ old: QuickRecordingState, phase: QuickRecordingState.Phase) throws {
    var updated = old
    updated.phase = phase
    updated.revision += 1
    try QuickRecordingWire.save(updated, at: QuickRecordingWire.directory(updated.id).appendingPathComponent("state.json"))
    state = updated
  }

  private func partSaved(id: String, count: Int, duration: Int) {
    if var state, state.id == id, count > state.partCount {
      state.partCount = count
      state.recordedMs = duration
      do {
        try QuickRecordingWire.save(state, at: QuickRecordingWire.directory(id).appendingPathComponent("state.json"))
        self.state = state
      } catch {
        pause(interrupted: true, error: true)
      }
    }
    sync()
  }

  func receiveReceipt(_ message: [String: Any]) -> Bool {
    guard message["kind"] as? String == QuickRecordingWire.receipt else { return false }
    guard let receipt = QuickRecordingWire.fromMessage(message, as: QuickRecordingReceipt.self),
          QuickRecordingWire.validID(receipt.id), (0..<1_000_000).contains(receipt.index) else { return true }
    let directory = QuickRecordingWire.directory(receipt.id)
    let file = directory.appendingPathComponent("part-\(receipt.index).json")
    guard let part = QuickRecordingWire.read(file, as: QuickRecordingPart.self),
          part.id == receipt.id, part.index == receipt.index, part.checksum == receipt.checksum,
          let saved = QuickRecordingWire.read(directory.appendingPathComponent("state.json"), as: QuickRecordingState.self),
          saved.partCount > receipt.index else { return true }
    try? FileManager.default.removeItem(at: directory.appendingPathComponent(part.audioName))
    try? FileManager.default.removeItem(at: file)
    if receipt.id == finishedID && parts(in: directory).isEmpty { outcome = .received }
    recentlySent.removeValue(forKey: part.key)
    sync()
    return true
  }

  func transferFinished(_ transfer: WCSessionFileTransfer) -> Bool {
    guard let metadata = transfer.file.metadata,
          metadata["kind"] as? String == QuickRecordingWire.part else { return false }
    // Keep the local copy until the iPhone confirms durable storage.
    if let part = QuickRecordingWire.fromMessage(metadata, as: QuickRecordingPart.self) {
      recentlySent[part.key] = Date()
    }
    sync()
    return true
  }

  func statusTransferFinished(_ transfer: WCSessionUserInfoTransfer, error: Error?) {
    guard let value = QuickRecordingWire.fromMessage(transfer.userInfo, as: QuickRecordingState.self),
          transfer.userInfo["kind"] as? String == QuickRecordingWire.status else { return }
    if error == nil {
      lastSentStates[value.id] = max(lastSentStates[value.id] ?? 0, value.revision)
      if value.phase == .finished {
        let directory = QuickRecordingWire.directory(value.id)
        if parts(in: directory).isEmpty {
          try? FileManager.default.removeItem(at: directory)
          lastSentStates.removeValue(forKey: value.id)
        }
      }
    } else { scheduleRetry() }
  }

  func sync() {
    let session = WCSession.default
    guard session.activationState == .activated else { return }
    let outstanding = session.outstandingFileTransfers.compactMap { item -> String? in
      guard item.file.metadata?["kind"] as? String == QuickRecordingWire.part,
            let metadata = item.file.metadata else { return nil }
      return QuickRecordingWire.fromMessage(metadata, as: QuickRecordingPart.self)?.key
    }
    var capacity = max(0, 6 - outstanding.count)
    let queuedStates = session.outstandingUserInfoTransfers.compactMap { item -> QuickRecordingState? in
      guard item.userInfo["kind"] as? String == QuickRecordingWire.status else { return nil }
      return QuickRecordingWire.fromMessage(item.userInfo, as: QuickRecordingState.self)
    }
    var pending = false
    for directory in folders() {
      guard let saved = QuickRecordingWire.read(directory.appendingPathComponent("state.json"), as: QuickRecordingState.self),
            saved.isValid, !saved.isBelowSyncMinimum else { continue }
      let sealed = parts(in: directory)
      if (lastSentStates[saved.id] ?? -1) < saved.revision,
         !queuedStates.contains(where: { $0.id == saved.id && $0.revision == saved.revision }),
         let data = try? JSONEncoder().encode(saved) {
        session.transferUserInfo(["kind": QuickRecordingWire.status, "recording": data])
      } else if saved.phase == .finished, sealed.isEmpty,
                lastSentStates[saved.id] == saved.revision {
        try? FileManager.default.removeItem(at: directory)
        lastSentStates.removeValue(forKey: saved.id)
      }
      for part in sealed {
        pending = true
        guard capacity > 0, !outstanding.contains(part.key),
              Date().timeIntervalSince(recentlySent[part.key] ?? .distantPast) >= 60,
              let data = try? JSONEncoder().encode(part) else { continue }
        let url = directory.appendingPathComponent(part.audioName)
        guard FileManager.default.fileExists(atPath: url.path) else { continue }
        session.transferFile(url, metadata: ["kind": QuickRecordingWire.part, "recording": data])
        capacity -= 1
      }
    }
    if pending { scheduleRetry() }
  }

  func returnedToForeground() {
    if let engine, !engine.isRunning { pause(interrupted: true) }
    publishShortcut()
    sync()
  }

  func publishShortcut() {
    let store = WatchComplicationStore()
    let snapshot = WatchRecordingShortcut.Snapshot(
      language: UserDefaults.standard.string(forKey: "ai_link_phone_language") ?? "zh",
      recording: state?.phase == .recording
    )
    if store.load(WatchRecordingShortcut.Snapshot.self, account: WatchRecordingShortcut.account) != snapshot,
       store.save(snapshot, account: WatchRecordingShortcut.account) {
      WidgetCenter.shared.reloadTimelines(ofKind: WatchRecordingShortcut.kind)
    }
  }

  private func scheduleRetry() {
    guard retry == nil else { return }
    retry = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 65_000_000_000)
      guard !Task.isCancelled else { return }
      self?.retry = nil
      self?.sync()
    }
  }

  private func folders() -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: QuickRecordingWire.root, includingPropertiesForKeys: nil)) ?? [])
      .filter { QuickRecordingWire.validID($0.lastPathComponent) }
  }

  private func parts(in directory: URL) -> [QuickRecordingPart] {
    ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.lastPathComponent.hasPrefix("part-") && $0.pathExtension == "json" }
      .compactMap { QuickRecordingWire.read($0, as: QuickRecordingPart.self) }
      .filter { $0.isValid && $0.id == directory.lastPathComponent }
      .sorted { $0.index < $1.index }
  }
}
