import CryptoKit
import Foundation

actor OfflineSpeechModels {
  static let shared = OfflineSpeechModels()

  enum Pack: String {
    case senseVoice = "sensevoice"
    case qwen = "qwen"
    case speakers = "speakers"

    fileprivate var assets: [Asset] {
      switch self {
      case .senseVoice:
        let bases = [
          "https://oss.tools24.uk/ai-link/models/sensevoice-small-int8-2024-07-17/",
          "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/2365baeacb507f821a0c8120fcee3d484dba7a07/",
        ]
        return [
          Asset("model.int8.onnx", bases: bases, "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"),
          Asset("tokens.txt", bases: bases, "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"),
        ]
      case .qwen:
        let bases = [
          "https://oss.tools24.uk/ai-link/models/qwen3-asr-0.6b-int8-2026-03-25/",
          "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/resolve/68818b2313fe77bd06f6a7c5068ff3ef59d02b8a/",
        ]
        return [
          Asset("conv_frontend.onnx", bases: bases, "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e"),
          Asset("encoder.int8.onnx", bases: bases, "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9"),
          Asset("decoder.int8.onnx", bases: bases, "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771"),
          Asset("tokenizer/merges.txt", bases: bases, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
          Asset("tokenizer/tokenizer_config.json", bases: bases, "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
          Asset("tokenizer/vocab.json", bases: bases, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910")
        ]
      case .speakers:
        let cdn = "https://oss.tools24.uk/ai-link/models/speakers-v1/"
        return [
          Asset("model.onnx",
                bases: [
                  cdn,
                  "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0/resolve/9403a6902bb58e3d5ae8c7e77c3422de279db2e0/",
                ],
                "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079"),
          Asset("3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx",
                bases: [
                  cdn,
                  "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/",
                ],
                "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25")
        ]
      }
    }
  }

  fileprivate struct Asset: Sendable {
    let name: String
    let sources: [String]
    let sha256: String

    init(_ name: String, bases: [String], _ sha256: String) {
      self.name = name
      sources = bases.map { $0 + name }
      self.sha256 = sha256
    }
  }

  struct DownloadProgress: Sendable {
    let pack: Pack
    let fileIndex: Int
    let totalFiles: Int
    let bytesWritten: Int64
    let bytesExpected: Int64
    let verifying: Bool
  }

  struct PackStatus: Sendable {
    let installed: Bool
    let bytes: Int64
    let partialBytes: Int64
  }

  private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DownloadProgress) -> Void)?

    func set(_ handler: (@Sendable (DownloadProgress) -> Void)?) {
      lock.lock()
      self.handler = handler
      lock.unlock()
    }

    func emit(_ progress: DownloadProgress) {
      lock.lock()
      let current = handler
      lock.unlock()
      current?(progress)
    }
  }

  private let progressRelay = ProgressRelay()
  private var downloads: [Pack: (id: UUID, task: Task<Void, Error>)] = [:]

  func setProgressHandler(_ handler: (@Sendable (DownloadProgress) -> Void)?) {
    progressRelay.set(handler)
  }

  nonisolated static func installed(_ pack: Pack) throws -> URL {
    let folder = try location(pack)
    guard pack.assets.allSatisfy({
      FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path)
    }) else { throw SenseVoiceRecognizer.Failure.unavailable }
    return folder
  }

  private nonisolated static func directoryBytes(_ folder: URL) -> Int64 {
    guard FileManager.default.fileExists(atPath: folder.path) else { return 0 }
    var total: Int64 = 0
    if let enumerator = FileManager.default.enumerator(
      at: folder,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
    ) {
      for case let file as URL in enumerator {
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if values?.isRegularFile == true, let size = values?.fileSize {
          total += Int64(size)
        }
      }
    }
    return total
  }

  nonisolated static func status(_ pack: Pack) -> PackStatus {
    guard let folder = try? location(pack) else {
      return PackStatus(installed: false, bytes: 0, partialBytes: 0)
    }
    if let installedFolder = try? installed(pack) {
      return PackStatus(installed: true, bytes: directoryBytes(installedFolder), partialBytes: 0)
    }
    let staging = folder.deletingLastPathComponent().appendingPathComponent(pack.rawValue + ".partial", isDirectory: true)
    return PackStatus(installed: false, bytes: 0, partialBytes: directoryBytes(staging))
  }

  func prepare(_ pack: Pack) async throws {
    if (try? Self.installed(pack)) != nil { return }
    if let pending = downloads[pack] { return try await pending.task.value }
    let relay = progressRelay
    let id = UUID()
    let pending = Task { try await Self.download(pack) { relay.emit($0) } }
    downloads[pack] = (id, pending)
    defer {
      if downloads[pack]?.id == id { downloads[pack] = nil }
    }
    try await pending.value
  }

  func cancelDownload(_ pack: Pack) async {
    guard let pending = downloads[pack] else { return }
    pending.task.cancel()
    _ = try? await pending.task.value
    if downloads[pack]?.id == pending.id { downloads[pack] = nil }
  }

  func remove(_ pack: Pack) async throws {
    await cancelDownload(pack)
    let files = FileManager.default
    let folder = try Self.location(pack)
    if files.fileExists(atPath: folder.path) {
      try files.removeItem(at: folder)
    }
    let staging = folder.deletingLastPathComponent().appendingPathComponent(pack.rawValue + ".partial", isDirectory: true)
    if files.fileExists(atPath: staging.path) {
      try? files.removeItem(at: staging)
    }
  }

  private nonisolated static func location(_ pack: Pack) throws -> URL {
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    return support.appendingPathComponent("OfflineSpeechModels", isDirectory: true)
      .appendingPathComponent(pack.rawValue + "-1", isDirectory: true)
  }

  private nonisolated static func download(
    _ pack: Pack,
    onProgress: @escaping @Sendable (DownloadProgress) -> Void
  ) async throws {
    let folder = try location(pack)
    let files = FileManager.default
    var root = folder.deletingLastPathComponent()
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    var metadata = URLResourceValues()
    metadata.isExcludedFromBackup = true
    try root.setResourceValues(metadata)
    // Retain completed and verified files so retries can resume at the next file.
    let staging = root.appendingPathComponent(pack.rawValue + ".partial", isDirectory: true)
    try files.createDirectory(at: staging, withIntermediateDirectories: true)
    let totalFiles = pack.assets.count
    for (offset, asset) in pack.assets.enumerated() {
      try Task.checkCancellation()
      let fileIndex = offset + 1
      let target = staging.appendingPathComponent(asset.name)
      if files.fileExists(atPath: target.path) { continue }
      let partFile = staging.appendingPathComponent(asset.name + ".part")
      try files.createDirectory(at: partFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      var lastError: Error = URLError(.badURL)
      var completed = false
      for source in asset.sources {
        try Task.checkCancellation()
        guard let candidate = URL(string: source) else { continue }
        var attempt = 0
        while attempt < 2 {
          attempt += 1
          try Task.checkCancellation()
          let existing = (try? files.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value ?? 0
          onProgress(DownloadProgress(
            pack: pack, fileIndex: fileIndex, totalFiles: totalFiles,
            bytesWritten: existing, bytesExpected: -1, verifying: false
          ))
          do {
            let outcome = try await ResumableAssetDownloader.download(
              from: candidate, partFile: partFile
            ) { written, expected in
              onProgress(DownloadProgress(
                pack: pack, fileIndex: fileIndex, totalFiles: totalFiles,
                bytesWritten: written, bytesExpected: expected, verifying: false
              ))
            }
            let written: Int64
            let expected: Int64
            let retryAfterReset: Bool
            switch outcome {
            case .downloaded(let w, let e):
              written = w
              expected = e
              retryAfterReset = false
            case .rangeNotSatisfiable:
              written = (try? files.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value ?? existing
              expected = written
              retryAfterReset = true
            }
            onProgress(DownloadProgress(
              pack: pack, fileIndex: fileIndex, totalFiles: totalFiles,
              bytesWritten: written, bytesExpected: expected, verifying: true
            ))
            if try sha256(partFile) == asset.sha256 {
              if files.fileExists(atPath: target.path) { try? files.removeItem(at: target) }
              try files.moveItem(at: partFile, to: target)
              completed = true
              break
            }
            try? files.removeItem(at: partFile)
            if retryAfterReset && attempt < 2 {
              continue
            }
            throw URLError(.cannotDecodeContentData)
          } catch is CancellationError {
            throw CancellationError()
          } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
          } catch {
            lastError = error
            break
          }
        }
        if completed { break }
      }
      if !completed { throw lastError }
    }
    if files.fileExists(atPath: folder.path) {
      _ = try files.replaceItemAt(folder, withItemAt: staging)
    } else {
      try files.moveItem(at: staging, to: folder)
    }
  }

  private nonisolated static func sha256(_ url: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var digest = SHA256()
    while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      digest.update(data: chunk)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

private enum ResumableOutcome: Sendable {
  case downloaded(bytesWritten: Int64, bytesExpected: Int64)
  case rangeNotSatisfiable
}

private final class ResumableAssetDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let partFile: URL
  private let onProgress: @Sendable (Int64, Int64) -> Void
  private let lock = NSLock()
  private var continuation: CheckedContinuation<ResumableOutcome, Error>?
  private var session: URLSession?
  private var task: URLSessionDataTask?
  private var fileHandle: FileHandle?
  private var existingBytes: Int64 = 0
  private var cancelled = false
  private var rangeNotSatisfiable = false
  private var responseError: Error?
  private var writeError: Error?
  private var bytesWritten: Int64 = 0
  private var bytesExpected: Int64 = -1
  private var lastReport = Date.distantPast

  private init(partFile: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
    self.partFile = partFile
    self.onProgress = onProgress
  }

  static func download(
    from url: URL,
    partFile: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> ResumableOutcome {
    let downloader = ResumableAssetDownloader(partFile: partFile, onProgress: onProgress)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        downloader.start(url: url, continuation: continuation)
      }
    } onCancel: {
      downloader.cancel()
    }
  }

  private func start(url: URL, continuation: CheckedContinuation<ResumableOutcome, Error>) {
    let offset = (try? FileManager.default.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value ?? 0
    lock.lock()
    if cancelled {
      lock.unlock()
      continuation.resume(throwing: CancellationError())
      return
    }
    self.continuation = continuation
    existingBytes = offset
    bytesWritten = offset
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    if offset > 0 {
      request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
    }
    let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    let task = session.dataTask(with: request)
    self.session = session
    self.task = task
    lock.unlock()
    task.resume()
  }

  private func cancel() {
    lock.lock()
    cancelled = true
    let currentTask = task
    let currentSession = session
    let pending = currentTask == nil ? continuation : nil
    if currentTask == nil {
      continuation = nil
      session = nil
    }
    lock.unlock()
    currentTask?.cancel()
    currentSession?.invalidateAndCancel()
    pending?.resume(throwing: CancellationError())
  }

  private static func parseContentRange(_ header: String?) -> (start: Int64, total: Int64?)? {
    guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
    let body = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
    let parts = body.split(separator: "/", maxSplits: 1)
    guard parts.count == 2 else { return nil }
    let span = parts[0].split(separator: "-", maxSplits: 1)
    guard span.count == 2, let start = Int64(span[0]) else { return nil }
    return (start, Int64(parts[1]))
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let http = response as? HTTPURLResponse
    lock.lock()
    let offset = existingBytes
    let isCancelled = cancelled
    lock.unlock()
    if isCancelled {
      completionHandler(.cancel)
      return
    }
    if status == 206 && offset > 0 {
      guard let parsed = Self.parseContentRange(http?.value(forHTTPHeaderField: "Content-Range")),
            parsed.start == offset else {
        lock.lock()
        responseError = URLError(.badServerResponse)
        lock.unlock()
        completionHandler(.cancel)
        return
      }
      do {
        let handle = try FileHandle(forWritingTo: partFile)
        try handle.seekToEnd()
        let expected = parsed.total ?? (response.expectedContentLength > 0 ? offset + response.expectedContentLength : -1)
        lock.lock()
        fileHandle = handle
        bytesWritten = offset
        bytesExpected = expected
        lastReport = Date()
        lock.unlock()
        onProgress(offset, expected)
        completionHandler(.allow)
      } catch {
        lock.lock()
        writeError = error
        lock.unlock()
        completionHandler(.cancel)
      }
      return
    }
    if status == 416 && offset > 0 {
      lock.lock()
      rangeNotSatisfiable = true
      lock.unlock()
      completionHandler(.cancel)
      return
    }
    guard status == 200 else {
      lock.lock()
      responseError = URLError(.badServerResponse)
      lock.unlock()
      completionHandler(.cancel)
      return
    }
    do {
      try FileManager.default.createDirectory(
        at: partFile.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      FileManager.default.createFile(atPath: partFile.path, contents: nil)
      let handle = try FileHandle(forWritingTo: partFile)
      let expected = response.expectedContentLength
      lock.lock()
      fileHandle = handle
      bytesWritten = 0
      bytesExpected = expected
      lastReport = Date()
      lock.unlock()
      onProgress(0, expected)
      completionHandler(.allow)
    } catch {
      lock.lock()
      writeError = error
      lock.unlock()
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    let handle = fileHandle
    let isCancelled = cancelled
    let hasError = writeError != nil || responseError != nil
    lock.unlock()
    guard let handle, !isCancelled, !hasError else { return }
    do {
      try handle.write(contentsOf: data)
      let now = Date()
      lock.lock()
      bytesWritten += Int64(data.count)
      let written = bytesWritten
      let expected = bytesExpected
      let finished = expected > 0 && written >= expected
      let shouldReport = lastReport == .distantPast || finished || now.timeIntervalSince(lastReport) >= 0.15
      if shouldReport { lastReport = now }
      lock.unlock()
      if shouldReport {
        onProgress(written, expected)
      }
    } catch {
      lock.lock()
      writeError = error
      lock.unlock()
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    let pending = continuation
    continuation = nil
    let currentSession = self.session
    self.session = nil
    self.task = nil
    let handle = fileHandle
    fileHandle = nil
    let written = bytesWritten
    let expected = bytesExpected
    let wasCancelled = cancelled
    let isRangeDone = rangeNotSatisfiable
    let respErr = responseError
    let ioErr = writeError
    lock.unlock()

    try? handle?.synchronize()
    try? handle?.close()
    currentSession?.finishTasksAndInvalidate()
    guard let pending else { return }
    if wasCancelled {
      pending.resume(throwing: CancellationError())
    } else if isRangeDone {
      pending.resume(returning: .rangeNotSatisfiable)
    } else if let ioErr {
      pending.resume(throwing: ioErr)
    } else if let respErr {
      pending.resume(throwing: respErr)
    } else if let error {
      pending.resume(throwing: error)
    } else {
      pending.resume(returning: .downloaded(bytesWritten: written, bytesExpected: expected))
    }
  }
}
