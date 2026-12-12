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
          Asset("model.int8.onnx", bases: bases, "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51", bytes: 239_233_841, parallel: true),
          Asset("tokens.txt", bases: bases, "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc", bytes: 315_894),
        ]
      case .qwen:
        let bases = [
          "https://oss.tools24.uk/ai-link/models/qwen3-asr-0.6b-int8-2026-03-25/",
          "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/resolve/68818b2313fe77bd06f6a7c5068ff3ef59d02b8a/",
        ]
        return [
          Asset("conv_frontend.onnx", bases: bases, "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e", bytes: 44_148_281),
          Asset("encoder.int8.onnx", bases: bases, "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9", bytes: 182_491_662, parallel: true),
          Asset("decoder.int8.onnx", bases: bases, "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771", bytes: 755_914_231, parallel: true),
          Asset("tokenizer/merges.txt", bases: bases, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5", bytes: 1_671_853),
          Asset("tokenizer/tokenizer_config.json", bases: bases, "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c", bytes: 12_487),
          Asset("tokenizer/vocab.json", bases: bases, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910", bytes: 2_776_833)
        ]
      case .speakers:
        let cdn = "https://oss.tools24.uk/ai-link/models/speakers-v1/"
        return [
          Asset("model.onnx",
                bases: [
                  cdn,
                  "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0/resolve/9403a6902bb58e3d5ae8c7e77c3422de279db2e0/",
                ],
                "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079", bytes: 5_992_913),
          Asset("3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx",
                bases: [
                  cdn,
                  "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/",
                ],
                "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25", bytes: 28_281_139)
        ]
      }
    }
  }

  fileprivate struct Asset: Sendable {
    let name: String
    let sources: [String]
    let sha256: String
    let bytes: Int64
    let parallelBytes: Int64?

    init(_ name: String, bases: [String], _ sha256: String, bytes: Int64, parallel: Bool = false) {
      self.name = name
      sources = bases.map { $0 + name }
      self.sha256 = sha256
      self.bytes = bytes
      parallelBytes = parallel ? bytes : nil
    }
  }

  struct DownloadProgress: Sendable {
    let pack: Pack
    let fileIndex: Int
    let totalFiles: Int
    let bytesWritten: Int64
    let bytesExpected: Int64
    let packBytesWritten: Int64
    let packBytesExpected: Int64
    let receivedBytes: Int64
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
    var support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    #if os(macOS)
    if let bundleId = Bundle.main.bundleIdentifier {
      support = support.appendingPathComponent(bundleId, isDirectory: true)
    }
    #endif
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
    let assets = pack.assets
    let totalFiles = assets.count
    let packBytesExpected = assets.reduce(0) { $0 + $1.bytes }
    var completedBytes: Int64 = 0
    for (offset, asset) in assets.enumerated() {
      try Task.checkCancellation()
      let fileIndex = offset + 1
      let bytesBeforeFile = completedBytes
      defer { completedBytes += asset.bytes }
      let report: @Sendable (Int64, Int64, Int64, Bool) -> Void = { written, expected, received, verifying in
        onProgress(DownloadProgress(
          pack: pack, fileIndex: fileIndex, totalFiles: totalFiles,
          bytesWritten: written, bytesExpected: expected,
          packBytesWritten: bytesBeforeFile + min(written, asset.bytes),
          packBytesExpected: packBytesExpected, receivedBytes: received, verifying: verifying
        ))
      }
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
          report(existing, -1, 0, false)
          do {
            let outcome = try await ResumableAssetDownloader.download(
              from: candidate, partFile: partFile, parallelBytes: asset.parallelBytes
            ) { written, expected, received in
              report(written, expected, received, false)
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
            report(written, expected, 0, true)
            if try sha256(partFile) == asset.sha256 {
              try Task.checkCancellation()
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
    try Task.checkCancellation()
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
      try Task.checkCancellation()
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
  private struct Slice: Sendable {
    let bytes: Range<Int64>
    let total: Int64

    var length: Int64 { bytes.upperBound - bytes.lowerBound }
  }

  private struct SliceFile: Sendable {
    let slice: Slice
    let url: URL

    func alreadyAssembled(_ prefix: Int64) -> Int64 {
      max(0, min(prefix, slice.bytes.upperBound) - slice.bytes.lowerBound)
    }
  }

  private final class SliceProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [Int64]
    private let prefix: Int64
    private let total: Int64
    private let report: @Sendable (Int64, Int64, Int64) -> Void

    init(written: [Int64], prefix: Int64, total: Int64,
         report: @escaping @Sendable (Int64, Int64, Int64) -> Void) {
      self.written = written
      self.prefix = prefix
      self.total = total
      self.report = report
      report(prefix + written.reduce(0, +), total, 0)
    }

    func update(_ index: Int, _ bytes: Int64, received: Int64) {
      lock.lock()
      defer { lock.unlock() }
      written[index] = bytes
      report(prefix + written.reduce(0, +), total, received)
    }
  }

  private enum RangeFailure: Error { case unsupported }

  static func download(
    from url: URL,
    partFile: URL,
    parallelBytes: Int64?,
    onProgress: @escaping @Sendable (Int64, Int64, Int64) -> Void
  ) async throws -> ResumableOutcome {
    if let total = parallelBytes {
      let folder = partFile.appendingPathExtension("ranges")
      let prefix = fileSize(partFile)
      if prefix == total {
        try removeRanges(folder)
        return .downloaded(bytesWritten: total, bytesExpected: total)
      }
      if total - prefix >= 16 * 1024 * 1024 || FileManager.default.fileExists(atPath: folder.path) {
        do {
          try await downloadSlices(from: url, to: partFile, folder: folder, prefix: prefix,
                                   total: total, onProgress: onProgress)
          return .downloaded(bytesWritten: total, bytesExpected: total)
        } catch RangeFailure.unsupported {
          try Task.checkCancellation()
          // A server that ignores the Range header can still serve the original sequential download.
          try removeRanges(folder)
        }
      }
    }
    return try await download(from: url, partFile: partFile, slice: nil, onProgress: onProgress)
  }

  private static func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
  }

  private static func removeRanges(_ folder: URL) throws {
    if FileManager.default.fileExists(atPath: folder.path) {
      try FileManager.default.removeItem(at: folder)
    }
  }

  private static func downloadSlices(
    from url: URL, to partFile: URL, folder: URL, prefix: Int64, total: Int64,
    onProgress: @escaping @Sendable (Int64, Int64, Int64) -> Void
  ) async throws {
    guard prefix < total else { throw RangeFailure.unsupported }
    let files = FileManager.default
    let plan = folder.appendingPathComponent("start")
    let start: Int64
    if let saved = try? String(contentsOf: plan, encoding: .utf8),
       let restored = Int64(saved), restored >= 0, restored <= prefix {
      start = restored
    } else {
      // Keep a prefix already downloaded by the previous single-request version.
      try removeRanges(folder)
      try files.createDirectory(at: folder, withIntermediateDirectories: true)
      try String(prefix).write(to: plan, atomically: true, encoding: .utf8)
      start = prefix
    }

    let count = 4
    let remaining = total - start
    let parts: [SliceFile] = (0..<count).compactMap { index in
      let lower = start + remaining * Int64(index) / Int64(count)
      let upper = start + remaining * Int64(index + 1) / Int64(count)
      guard upper > max(lower, prefix) else { return nil }
      return SliceFile(slice: Slice(bytes: lower..<upper, total: total),
                       url: folder.appendingPathComponent("slice-\(index)"))
    }
    let progress = SliceProgress(written: parts.map {
      max(0, min(fileSize($0.url), $0.slice.length) - $0.alreadyAssembled(prefix))
    }, prefix: prefix, total: total, report: onProgress)
    try await withThrowingTaskGroup(of: Void.self) { group in
      for (index, part) in parts.enumerated() {
        group.addTask {
          let length = part.slice.length
          let saved = fileSize(part.url)
          if saved == length { return }
          if saved > length { try files.removeItem(at: part.url) }
          let result = try await download(from: url, partFile: part.url, slice: part.slice) { written, _, received in
            progress.update(index, max(0, written - part.alreadyAssembled(prefix)), received: received)
          }
          guard case .downloaded(let written, _) = result, written == length else {
            throw URLError(.cannotDecodeContentData)
          }
        }
      }
      for try await _ in group {}
    }
    try Task.checkCancellation()

    if !files.fileExists(atPath: partFile.path) {
      files.createFile(atPath: partFile.path, contents: nil)
    }
    let output = try FileHandle(forWritingTo: partFile)
    defer { try? output.close() }
    guard try output.seekToEnd() == UInt64(prefix) else { throw URLError(.cannotWriteToFile) }
    // Append in order and release each slice after syncing it to disk. A paused merge can resume
    // from the file offset, without re-downloading the prefix or keeping a second full-size copy.
    for part in parts {
      try Task.checkCancellation()
      let input = try FileHandle(forReadingFrom: part.url)
      defer { try? input.close() }
      try input.seek(toOffset: UInt64(part.alreadyAssembled(prefix)))
      while let buffer = try input.read(upToCount: 1024 * 1024), !buffer.isEmpty {
        try Task.checkCancellation()
        try output.write(contentsOf: buffer)
      }
      try output.synchronize()
      try files.removeItem(at: part.url)
    }
    guard fileSize(partFile) == total else { throw URLError(.cannotWriteToFile) }
    try removeRanges(folder)
  }

  private let partFile: URL
  private let slice: Slice?
  private let onProgress: @Sendable (Int64, Int64, Int64) -> Void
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
  private var lastReportedBytes: Int64 = 0

  private init(partFile: URL, slice: Slice?, onProgress: @escaping @Sendable (Int64, Int64, Int64) -> Void) {
    self.partFile = partFile
    self.slice = slice
    self.onProgress = onProgress
  }

  private static func download(
    from url: URL,
    partFile: URL,
    slice: Slice?,
    onProgress: @escaping @Sendable (Int64, Int64, Int64) -> Void
  ) async throws -> ResumableOutcome {
    let downloader = ResumableAssetDownloader(partFile: partFile, slice: slice, onProgress: onProgress)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        downloader.start(url: url, continuation: continuation)
      }
    } onCancel: {
      downloader.cancel()
    }
  }

  private func start(url: URL, continuation: CheckedContinuation<ResumableOutcome, Error>) {
    let offset = Self.fileSize(partFile)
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
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if let slice {
      request.setValue("bytes=\(slice.bytes.lowerBound + offset)-\(slice.bytes.upperBound - 1)",
                       forHTTPHeaderField: "Range")
    } else if offset > 0 {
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

  private static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64?)? {
    guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
    let body = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
    let parts = body.split(separator: "/", maxSplits: 1)
    guard parts.count == 2 else { return nil }
    let span = parts[0].split(separator: "-", maxSplits: 1)
    guard span.count == 2, let start = Int64(span[0]), let end = Int64(span[1]),
          start >= 0, end >= start else { return nil }
    return (start, end, Int64(parts[1]))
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
    if let slice {
      let range = Self.parseContentRange(http?.value(forHTTPHeaderField: "Content-Range"))
      let valid = status == 206 && range?.start == slice.bytes.lowerBound + offset
        && range?.end == slice.bytes.upperBound - 1 && range?.total == slice.total
        && (response.expectedContentLength < 0 || response.expectedContentLength == slice.length - offset)
      guard valid else {
        lock.lock()
        responseError = (status == 200 || status == 206 || status == 416)
          ? RangeFailure.unsupported : URLError(.badServerResponse)
        lock.unlock()
        completionHandler(.cancel)
        return
      }
      openPart(offset: offset, expected: slice.length, completionHandler: completionHandler)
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
      let expected = parsed.total ?? (response.expectedContentLength > 0 ? offset + response.expectedContentLength : -1)
      openPart(offset: offset, expected: expected, completionHandler: completionHandler)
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
    openPart(offset: 0, expected: response.expectedContentLength, completionHandler: completionHandler)
  }

  private func openPart(offset: Int64, expected: Int64,
                        completionHandler: (URLSession.ResponseDisposition) -> Void) {
    do {
      if !FileManager.default.fileExists(atPath: partFile.path) {
        FileManager.default.createFile(atPath: partFile.path, contents: nil)
      }
      let handle = try FileHandle(forWritingTo: partFile)
      if offset == 0 {
        try handle.truncate(atOffset: 0)
      } else if try handle.seekToEnd() != UInt64(offset) {
        throw URLError(.cannotWriteToFile)
      }
      lock.lock()
      fileHandle = handle
      bytesWritten = offset
      bytesExpected = expected
      lastReport = Date()
      lastReportedBytes = offset
      lock.unlock()
      onProgress(offset, expected, 0)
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
    let exceedsSlice = slice.map { bytesWritten + Int64(data.count) > $0.length } ?? false
    lock.unlock()
    guard let handle, !isCancelled, !hasError else { return }
    do {
      if exceedsSlice { throw URLError(.badServerResponse) }
      try handle.write(contentsOf: data)
      let now = Date()
      lock.lock()
      bytesWritten += Int64(data.count)
      let written = bytesWritten
      let expected = bytesExpected
      let finished = expected > 0 && written >= expected
      let shouldReport = lastReport == .distantPast || finished || now.timeIntervalSince(lastReport) >= 0.15
      let received = written - lastReportedBytes
      if shouldReport {
        lastReport = now
        lastReportedBytes = written
      }
      lock.unlock()
      if shouldReport {
        onProgress(written, expected, received)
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
    let received = written - lastReportedBytes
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
      if received > 0 { onProgress(written, expected, received) }
      pending.resume(returning: .downloaded(bytesWritten: written, bytesExpected: expected))
    }
  }
}
