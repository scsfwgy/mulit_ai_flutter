import AVFoundation
import Foundation
import SherpaOnnxC
#if canImport(UIKit)
import UIKit
#endif

final class SenseVoiceRecognizer {
  static let shared = SenseVoiceRecognizer()

  enum Failure: Error {
    case invalidAudio
    case unavailable
  }

  enum Model: String {
    case senseVoice = "sensevoice-small"
    case qwen = "qwen3-asr-0.6b"
  }

  struct RecordingClip {
    let url: URL
    let offsetMs: Int64
  }

  struct SpeakerSegment: Equatable {
    let part: Int
    let startMs: Int
    let endMs: Int
    let globalStartMs: Int64
    let speakers: [Int]
  }

  struct ClipSegment {
    let startMs: Int
    let endMs: Int
    let globalStartMs: Int64
    let speakers: [Int]
  }

  private let queue = DispatchQueue(label: "com.maxhall.ailink.sensevoice", qos: .userInitiated)
  // The queue owns the model and serializes loading, decoding and release.
  private var recognizer: OpaquePointer?
  private var loadedModel: Model?
  private var voiceDetector: OpaquePointer?

  private init() {
    #if canImport(UIKit)
    NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.queue.async {
        if let recognizer = self.recognizer {
          SherpaOnnxDestroyOfflineRecognizer(recognizer)
          self.recognizer = nil
          self.loadedModel = nil
        }
        if let detector = self.voiceDetector {
          SherpaOnnxDestroyVoiceActivityDetector(detector)
          self.voiceDetector = nil
        }
      }
    }
    #endif
  }

  func unloadIfLoaded(_ model: Model) {
    queue.async {
      guard self.loadedModel == model, let recognizer = self.recognizer else { return }
      SherpaOnnxDestroyOfflineRecognizer(recognizer)
      self.recognizer = nil
      self.loadedModel = nil
    }
  }

  func transcribe(_ audio: Data, model: Model, onStarted: @escaping () -> Void,
                  completion: @escaping (Result<String, Error>) -> Void) -> DispatchWorkItem {
    let work = DispatchWorkItem {
      DispatchQueue.main.async(execute: onStarted)
      let outcome = Result { try self.decode(audio, model: model) }
      DispatchQueue.main.async { completion(outcome) }
    }
    queue.async(execute: work)
    return work
  }

  func transcribeFile(_ url: URL, model: Model = .senseVoice, completion: @escaping (Result<String, Error>) -> Void) {
    // Each request decodes one sealed clip. Foreground dictation can enqueue between clips.
    queue.async {
      let outcome = Result { try self.decode(samples: self.readClip(url), model: model) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  func pcmFile(_ url: URL, completion: @escaping (Result<Data, Error>) -> Void) {
    queue.async {
      let outcome = Result {
        let samples = try self.readClip(url).map { value in
          Int16((max(-1, min(1, value)) * 32_767).rounded()).littleEndian
        }
        return samples.withUnsafeBytes { Data($0) }
      }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  private let waveformQueue = DispatchQueue(label: "recording-waveform", qos: .utility)

  func waveformFile(_ url: URL, completion: @escaping (Result<Data, Error>) -> Void) {
    waveformQueue.async {
      let outcome = Result {
        let samples = try self.readClip(url)
        let count = min(128, samples.count)
        let peaks = (0..<count).map { index -> UInt8 in
          let start = index * samples.count / count
          let end = (index + 1) * samples.count / count
          var peak: Float = 0
          for sample in samples[start..<end] where sample.isFinite {
            peak = max(peak, abs(sample))
          }
          return UInt8((min(peak, 1) * 255).rounded())
        }
        return Data(peaks)
      }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  func analyzeFile(_ url: URL, transcribe: Bool,
                   completion: @escaping (Result<[String: Any], Error>) -> Void) {
    queue.async {
      let outcome = Result { try self.analyze(self.readClip(url), transcribe: transcribe) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  private func analyze(_ samples: [Float], transcribe: Bool) throws -> [String: Any] {
    let frame = 1_600 // 100 ms at 16 kHz.
    var labels = Array(repeating: "ambient", count: (samples.count + frame - 1) / frame)
    let detector = try loadVoiceDetector()
    SherpaOnnxVoiceActivityDetectorReset(detector)
    SherpaOnnxVoiceActivityDetectorAcceptWaveform(detector, samples, Int32(samples.count))
    SherpaOnnxVoiceActivityDetectorFlush(detector)
    while SherpaOnnxVoiceActivityDetectorEmpty(detector) == 0 {
      guard let segment = SherpaOnnxVoiceActivityDetectorFront(detector) else { break }
      let first = max(0, Int(segment.pointee.start) / frame - 4)
      let end = min(labels.count, (Int(segment.pointee.start) + Int(segment.pointee.n) + frame - 1) / frame + 4)
      if first < end {
        for index in first..<end { labels[index] = "speech" }
      }
      SherpaOnnxDestroySpeechSegment(segment)
      SherpaOnnxVoiceActivityDetectorPop(detector)
    }
    for index in labels.indices where labels[index] == "ambient" {
      let start = index * frame
      let end = min(start + frame, samples.count)
      var squareSum: Float = 0
      var peak: Float = 0
      for value in samples[start..<end] {
        squareSum += value * value
        peak = max(peak, abs(value))
      }
      if peak < 0.012 && squareSum < Float(end - start) * 0.00000625 {
        labels[index] = "silence"
      }
    }
    var spans: [[String: Any]] = []
    var kept: [Float] = []
    var offset = 0
    while offset < labels.count {
      var end = offset + 1
      while end < labels.count && labels[end] == labels[offset] { end += 1 }
      let lastSample = min(end * frame, samples.count)
      // Brief stops in speech are useful context. Only filter sustained quiet.
      let kind = labels[offset] == "silence" && end - offset < 15 ? "ambient" : labels[offset]
      let startMs = offset * 100
      let endMs = Int(ceil(Double(lastSample) / 16))
      if let previous = spans.last, previous["kind"] as? String == kind {
        spans[spans.count - 1]["end"] = endMs
      } else {
        spans.append(["start": startMs, "end": endMs, "kind": kind])
      }
      if transcribe && kind != "silence" {
        kept.append(contentsOf: samples[offset * frame..<lastSample])
      }
      offset = end
    }
    var result: [String: Any] = ["spans": spans]
    if transcribe { result["text"] = kept.isEmpty ? "" : try decode(samples: kept) }
    return result
  }

  func diarizeClips(_ clips: [RecordingClip],
                    completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    queue.async {
      let outcome = Result { try self.diarizeClips(clips) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  func transcribeSegments(_ url: URL, segments: [ClipSegment], model: Model,
                          completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    queue.async {
      let outcome = Result { try self.transcribeSegments(url, segments: segments, model: model) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  func transcribeSpeakers(_ clips: [RecordingClip], model: Model,
                          completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    queue.async {
      let outcome = Result { try self.transcribeSpeakers(clips, model: model) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  private func diarizeClips(_ clips: [RecordingClip]) throws -> [[String: Any]] {
    try withConcatenatedPCM(clips) { audio, count, ranges in
      // Diarization and decoding run sequentially so a large ASR model need not stay resident.
      if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
      recognizer = nil
      loadedModel = nil
      let turns = try speakerTurns(audio, count: count)
      return Self.sliceSpeakerTurns(turns, clipRanges: ranges).map { segment in
        [
          "part": segment.part,
          "start": segment.startMs,
          "end": segment.endMs,
          "globalStart": segment.globalStartMs,
          "speakers": segment.speakers,
        ]
      }
    }
  }

  private func transcribeSegments(_ url: URL, segments: [ClipSegment], model: Model) throws -> [[String: Any]] {
    let samples = try readClip(url)
    return try samples.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return [] }
      var transcript: [[String: Any]] = []
      for seg in segments {
        let startSample = max(0, min(samples.count, seg.startMs * 16))
        let endSample = max(startSample, min(samples.count, seg.endMs * 16))
        guard endSample - startSample >= 1_600, !seg.speakers.isEmpty else { continue }
        let slice = UnsafeBufferPointer(start: base + startSample, count: endSample - startSample)
        let text = try decode(slice, model: model).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
          transcript.append([
            "start": seg.globalStartMs,
            "speakers": seg.speakers,
            "text": text
          ])
        }
      }
      return transcript
    }
  }

  static func sliceSpeakerTurns(
    _ turns: [(range: Range<Int>, speakers: [Int])],
    clipRanges: [(samples: Range<Int>, offsetMs: Int64)]
  ) -> [SpeakerSegment] {
    var result: [SpeakerSegment] = []
    var firstClip = 0
    for turn in turns {
      while firstClip < clipRanges.count, clipRanges[firstClip].samples.upperBound <= turn.range.lowerBound {
        firstClip += 1
      }
      for partIndex in firstClip..<clipRanges.count {
        let clip = clipRanges[partIndex]
        if clip.samples.lowerBound >= turn.range.upperBound { break }
        let start = max(clip.samples.lowerBound, turn.range.lowerBound)
        let end = min(clip.samples.upperBound, turn.range.upperBound)
        guard end - start >= 4_000 else { continue }
        let localStartMs = (start - clip.samples.lowerBound) / 16
        let localEndMs = (end - clip.samples.lowerBound) / 16
        let globalStartMs = clip.offsetMs + Int64(localStartMs)
        if let last = result.last,
           last.part == partIndex,
           last.speakers == turn.speakers,
           localStartMs - last.endMs <= 300 {
          result[result.count - 1] = SpeakerSegment(
            part: last.part,
            startMs: last.startMs,
            endMs: max(last.endMs, localEndMs),
            globalStartMs: last.globalStartMs,
            speakers: last.speakers
          )
        } else {
          result.append(SpeakerSegment(
            part: partIndex,
            startMs: localStartMs,
            endMs: localEndMs,
            globalStartMs: globalStartMs,
            speakers: turn.speakers
          ))
        }
      }
    }
    return result
  }

  private func withConcatenatedPCM<T>(
    _ clips: [RecordingClip],
    _ body: (UnsafePointer<Float>, Int, [(samples: Range<Int>, offsetMs: Int64)]) throws -> T
  ) throws -> T {
    let files = FileManager.default
    let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    guard files.createFile(atPath: scratch.path, contents: nil) else { throw Failure.unavailable }
    defer { try? files.removeItem(at: scratch) }
    let file = try FileHandle(forUpdating: scratch)
    defer { try? file.close() }
    // The descriptor keeps the scratch PCM alive only for this process.
    try files.removeItem(at: scratch)
    var ranges: [(samples: Range<Int>, offsetMs: Int64)] = []
    var count = 0
    var previousEnd: Int64?
    for clip in clips {
      let samples = try readClip(clip.url)
      if let previousEnd, clip.offsetMs > previousEnd {
        let padding = Int(min(500, clip.offsetMs - previousEnd)) * 16
        try file.write(contentsOf: Data(count: padding * MemoryLayout<Float>.stride))
        count += padding
      }
      let end = count + samples.count
      guard end <= Int(Int32.max) else { throw Failure.invalidAudio }
      try samples.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
      ranges.append((count..<end, clip.offsetMs))
      previousEnd = clip.offsetMs + Int64(samples.count / 16)
      count = end
    }
    guard count > 0 else { throw Failure.invalidAudio }
    let byteCount = count * MemoryLayout<Float>.stride
    let mapped = mmap(nil, byteCount, PROT_READ, MAP_PRIVATE, file.fileDescriptor, 0)
    guard let mapped, mapped != MAP_FAILED else { throw Failure.unavailable }
    defer { munmap(mapped, byteCount) }
    let audio = mapped.assumingMemoryBound(to: Float.self)
    return try body(audio, count, ranges)
  }

  private func transcribeSpeakers(_ clips: [RecordingClip], model: Model) throws -> [[String: Any]] {
    try withConcatenatedPCM(clips) { audio, count, ranges in
      // Diarization and decoding run sequentially so a large ASR model need not stay resident.
      if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
      recognizer = nil
      loadedModel = nil
      let turns = try speakerTurns(audio, count: count)
      var transcript: [[String: Any]] = []
      var firstClip = 0
      for turn in turns {
        while firstClip < ranges.count, ranges[firstClip].samples.upperBound <= turn.range.lowerBound {
          firstClip += 1
        }
        var groupStart: Int?
        var groupEnd = 0
        var groupOriginClip: (samples: Range<Int>, offsetMs: Int64)?
        var previousClipUpper: Int?

        func flushGroup() throws {
          guard let start = groupStart, let origin = groupOriginClip, groupEnd > start else { return }
          let input = UnsafeBufferPointer(start: audio + start, count: groupEnd - start)
          let text = try decode(input, model: model).trimmingCharacters(in: .whitespacesAndNewlines)
          if !text.isEmpty {
            transcript.append([
              "start": origin.offsetMs + Int64((start - origin.samples.lowerBound) / 16),
              "speakers": turn.speakers,
              "text": text
            ])
          }
          groupStart = nil
          groupOriginClip = nil
        }

        for clip in ranges[firstClip...] {
          if clip.samples.lowerBound >= turn.range.upperBound { break }
          let start = max(clip.samples.lowerBound, turn.range.lowerBound)
          let end = min(clip.samples.upperBound, turn.range.upperBound)
          if let prevUpper = previousClipUpper, prevUpper == clip.samples.lowerBound, groupStart != nil {
            groupEnd = max(groupEnd, end)
          } else {
            try flushGroup()
            groupStart = start
            groupEnd = end
            groupOriginClip = clip
          }
          previousClipUpper = clip.samples.upperBound
        }
        try flushGroup()
      }
      return transcript
    }
  }

  private func speakerTurns(_ audio: UnsafePointer<Float>, count: Int)
    throws -> [(range: Range<Int>, speakers: [Int])] {
    let folder = try OfflineSpeechModels.installed(.speakers)
    let embedding = folder.appendingPathComponent("3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx")
    let diarizer = folder.appendingPathComponent("model.onnx").path.withCString { segmentation in
      embedding.path.withCString { voice in
        var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
        config.segmentation.pyannote.model = segmentation
        config.segmentation.num_threads = 2
        config.embedding.model = voice
        config.embedding.num_threads = 2
        config.clustering.num_clusters = -1
        config.clustering.threshold = 0.5
        config.min_duration_on = 0.25
        config.min_duration_off = 0.3
        return SherpaOnnxCreateOfflineSpeakerDiarization(&config)
      }
    }
    guard let diarizer else { throw Failure.unavailable }
    defer { SherpaOnnxDestroyOfflineSpeakerDiarization(diarizer) }
    guard let result = SherpaOnnxOfflineSpeakerDiarizationProcess(diarizer, audio, Int32(count)) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) }
    let size = Int(SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result))
    if size == 0 { return [] }
    guard let segments = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segments) }

    var ids: [Int32: Int] = [:]
    var changes: [Int: [Int: Int]] = [:]
    for segment in UnsafeBufferPointer(start: segments, count: size) {
      guard segment.start.isFinite, segment.end.isFinite else { continue }
      let start = Int(min(Double(count), max(0, Double(segment.start) * 16_000)))
      let end = Int(min(Double(count), max(0, Double(segment.end) * 16_000)))
      guard end > start else { continue }
      let id = ids[segment.speaker] ?? ids.count + 1
      ids[segment.speaker] = id
      changes[start, default: [:]][id, default: 0] += 1
      changes[end, default: [:]][id, default: 0] -= 1
    }
    // Decode overlapping speech once and keep both active speaker labels.
    var active: [Int: Int] = [:]
    var previous = 0
    var turns: [(Range<Int>, [Int])] = []
    for position in changes.keys.sorted() {
      let speakers = active.keys.sorted()
      if !speakers.isEmpty, position > previous {
        if let last = turns.last, last.0.upperBound == previous, last.1 == speakers {
          turns[turns.count - 1] = (last.0.lowerBound..<position, speakers)
        } else {
          turns.append((previous..<position, speakers))
        }
      }
      for (id, delta) in changes[position, default: [:]] {
        let value = active[id, default: 0] + delta
        active[id] = value > 0 ? value : nil
      }
      previous = position
    }
    return turns
  }

  private func loadVoiceDetector() throws -> OpaquePointer {
    if let voiceDetector { return voiceDetector }
    guard let path = Bundle.main.path(forResource: "silero_vad", ofType: "onnx") else {
      throw Failure.unavailable
    }
    let loaded = path.withCString { model in
      var config = SherpaOnnxVadModelConfig()
      config.silero_vad.model = model
      config.silero_vad.threshold = 0.35
      config.silero_vad.min_silence_duration = 0.35
      config.silero_vad.min_speech_duration = 0.15
      config.silero_vad.max_speech_duration = 30
      config.silero_vad.window_size = 512
      config.sample_rate = 16_000
      config.num_threads = 1
      return SherpaOnnxCreateVoiceActivityDetector(&config, 45)
    }
    guard let loaded else { throw Failure.unavailable }
    voiceDetector = loaded
    return loaded
  }

  private func readClip(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let input = file.processingFormat
    guard input.sampleRate > 0, input.sampleRate <= 96_000, input.channelCount <= 2,
          file.length > 0, Double(file.length) <= input.sampleRate * 40,
          let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
          let converter = AVAudioConverter(from: input, to: target) else {
      throw Failure.invalidAudio
    }
    let capacity = AVAudioFrameCount(ceil(Double(file.length) * 16_000 / input.sampleRate)) + 256
    guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
      throw Failure.invalidAudio
    }
    var error: NSError?
    var readError: Error?
    let status = converter.convert(to: converted, error: &error) { requested, inputStatus in
      let remaining = file.length - file.framePosition
      if remaining <= 0 || readError != nil {
        inputStatus.pointee = .endOfStream
        return nil
      }
      let count = AVAudioFrameCount(min(Int64(requested), remaining))
      guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: count) else {
        inputStatus.pointee = .endOfStream
        return nil
      }
      do {
        try file.read(into: buffer, frameCount: count)
      } catch {
        readError = error
        inputStatus.pointee = .endOfStream
        return nil
      }
      if buffer.frameLength == 0 {
        inputStatus.pointee = .endOfStream
        return nil
      }
      inputStatus.pointee = .haveData
      return buffer
    }
    if let readError { throw readError }
    guard status != .error, let channel = converted.floatChannelData?[0], converted.frameLength > 0 else {
      throw error ?? Failure.invalidAudio as NSError
    }
    return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
  }

  private func decode(_ audio: Data, model: Model) throws -> String {
    guard !audio.isEmpty, audio.count.isMultiple(of: 2), audio.count <= 2 * 1024 * 1024 else {
      throw Failure.invalidAudio
    }
    // The phone recorder supplies 16 kHz mono signed little-endian PCM.
    let samples = audio.withUnsafeBytes { bytes in
      stride(from: 0, to: bytes.count, by: 2).map { offset in
        let sample = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
        return Float(Int16(littleEndian: sample)) / 32_768
      }
    }

    return try samples.withUnsafeBufferPointer { try decode($0, model: model) }
  }

  private func decode(samples: [Float], model: Model = .senseVoice) throws -> String {
    try samples.withUnsafeBufferPointer { try decode($0, model: model) }
  }

  private func decode(_ samples: UnsafeBufferPointer<Float>, model: Model) throws -> String {
    guard let base = samples.baseAddress else { return "" }
    let maxLength = (model == .qwen ? 20 : 30) * 16_000
    if samples.count > maxLength {
      var start = 0
      var segments: [String] = []
      while start < samples.count {
        let limit = min(start + maxLength, samples.count)
        var end = limit
        if limit < samples.count {
          // Prefer a quiet moment in the last second of a long dictation chunk.
          var quietest = Float.infinity
          for candidate in stride(from: limit - 16_000, through: limit, by: 800) {
            let energy = samples[(candidate - 800)..<candidate].reduce(Float(0)) { $0 + $1 * $1 }
            if energy < quietest {
              quietest = energy
              end = candidate
            }
          }
        }
        let chunk = UnsafeBufferPointer(start: base + start, count: end - start)
        segments.append(try decode(chunk, model: model))
        start = end
      }
      return segments.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    let recognizer = try loadRecognizer(model)
    guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxDestroyOfflineStream(stream) }
    SherpaOnnxAcceptWaveformOffline(stream, 16_000, base, Int32(samples.count))
    SherpaOnnxDecodeOfflineStream(recognizer, stream)
    guard let result = SherpaOnnxGetOfflineStreamResult(stream) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
    return result.pointee.text.map { String(cString: $0) } ?? ""
  }

  private func loadRecognizer(_ model: Model) throws -> OpaquePointer {
    if let recognizer, loadedModel == model { return recognizer }
    if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
    recognizer = nil
    loadedModel = nil
    let loaded = try model == .qwen ? makeQwenRecognizer() : makeSenseVoiceRecognizer()
    guard let loaded else { throw Failure.unavailable }
    recognizer = loaded
    loadedModel = model
    return loaded
  }

  private func makeQwenRecognizer() throws -> OpaquePointer? {
    let folder = try OfflineSpeechModels.installed(.qwen)
    return folder.appendingPathComponent("conv_frontend.onnx").path.withCString { frontend in
      folder.appendingPathComponent("encoder.int8.onnx").path.withCString { encoder in
        folder.appendingPathComponent("decoder.int8.onnx").path.withCString { decoder in
          folder.appendingPathComponent("tokenizer").path.withCString { tokenizer in
            var config = SherpaOnnxOfflineRecognizerConfig()
            config.feat_config.sample_rate = 16_000
            config.feat_config.feature_dim = 80
            config.model_config.num_threads = 2
            config.model_config.qwen3_asr.conv_frontend = frontend
            config.model_config.qwen3_asr.encoder = encoder
            config.model_config.qwen3_asr.decoder = decoder
            config.model_config.qwen3_asr.tokenizer = tokenizer
            config.model_config.qwen3_asr.max_total_len = 512
            config.model_config.qwen3_asr.max_new_tokens = 256
            config.model_config.qwen3_asr.temperature = 1e-6
            config.model_config.qwen3_asr.top_p = 0.8
            config.model_config.qwen3_asr.seed = 42
            return SherpaOnnxCreateOfflineRecognizer(&config)
          }
        }
      }
    }
  }

  private func makeSenseVoiceRecognizer() throws -> OpaquePointer? {
    let folder = try OfflineSpeechModels.installed(.senseVoice)
    let model = folder.appendingPathComponent("model.int8.onnx").path
    let tokens = folder.appendingPathComponent("tokens.txt").path
    return model.withCString { modelPath in
      tokens.withCString { tokensPath in
        "auto".withCString { language in
          var config = SherpaOnnxOfflineRecognizerConfig()
          config.feat_config.sample_rate = 16_000
          config.feat_config.feature_dim = 80
          config.model_config.tokens = tokensPath
          config.model_config.num_threads = 2
          config.model_config.sense_voice.model = modelPath
          config.model_config.sense_voice.language = language
          config.model_config.sense_voice.use_itn = 1
          return SherpaOnnxCreateOfflineRecognizer(&config)
        }
      }
    }
  }
}
