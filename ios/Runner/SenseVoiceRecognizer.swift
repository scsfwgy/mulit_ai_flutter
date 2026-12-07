import AVFoundation
import Foundation
import SherpaOnnxC
import UIKit

final class SenseVoiceRecognizer {
  static let shared = SenseVoiceRecognizer()

  enum Failure: Error {
    case invalidAudio
    case unavailable
  }

  private let queue = DispatchQueue(label: "com.maxhall.ailink.sensevoice", qos: .userInitiated)
  // The queue owns the model and serializes loading, decoding and release.
  private var recognizer: OpaquePointer?
  private var voiceDetector: OpaquePointer?

  private init() {
    NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.queue.async {
        if let recognizer = self.recognizer {
          SherpaOnnxDestroyOfflineRecognizer(recognizer)
          self.recognizer = nil
        }
        if let detector = self.voiceDetector {
          SherpaOnnxDestroyVoiceActivityDetector(detector)
          self.voiceDetector = nil
        }
      }
    }
  }

  func transcribe(_ audio: Data, completion: @escaping (Result<String, Error>) -> Void) {
    queue.async {
      let outcome = Result { try self.decode(audio) }
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  func transcribeFile(_ url: URL, completion: @escaping (Result<String, Error>) -> Void) {
    // Each request decodes one sealed clip. Foreground dictation can enqueue between clips.
    queue.async {
      let outcome = Result { try self.decode(samples: self.readClip(url)) }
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

  private func decode(_ audio: Data) throws -> String {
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

    return try decode(samples: samples)
  }

  private func decode(samples: [Float]) throws -> String {
    let recognizer = try loadRecognizer()
    guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxDestroyOfflineStream(stream) }
    SherpaOnnxAcceptWaveformOffline(stream, 16_000, samples, Int32(samples.count))
    SherpaOnnxDecodeOfflineStream(recognizer, stream)
    guard let result = SherpaOnnxGetOfflineStreamResult(stream) else {
      throw Failure.unavailable
    }
    defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
    return result.pointee.text.map { String(cString: $0) } ?? ""
  }

  private func loadRecognizer() throws -> OpaquePointer {
    if let recognizer { return recognizer }
    guard let url = Bundle.main.url(forResource: "AILinkSenseVoice", withExtension: "bundle"),
          let bundle = Bundle(url: url),
          let model = bundle.path(forResource: "model.int8", ofType: "onnx"),
          let tokens = bundle.path(forResource: "tokens", ofType: "txt"),
          let loaded = makeRecognizer(model: model, tokens: tokens) else {
      throw Failure.unavailable
    }
    recognizer = loaded
    return loaded
  }

  private func makeRecognizer(model: String, tokens: String) -> OpaquePointer? {
    model.withCString { modelPath in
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
