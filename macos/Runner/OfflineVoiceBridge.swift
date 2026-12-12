import FlutterMacOS
import Foundation

/// Bridges offline speech model downloads and local ASR inference for macOS.
final class OfflineVoiceBridge: @unchecked Sendable {
  static let shared = OfflineVoiceBridge()

  private var channel: FlutterMethodChannel?
  private var localTranscriptions: [String: (work: DispatchWorkItem, reply: FlutterResult)] = [:]

  private init() {}

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "between_models/system_voice", binaryMessenger: messenger)
    self.channel = channel
    Task { [weak self] in
      await OfflineSpeechModels.shared.setProgressHandler { [weak self] progress in
        DispatchQueue.main.async {
          self?.channel?.invokeMethod("offlineModelProgress", arguments: [
            "pack": progress.pack.rawValue,
            "fileIndex": progress.fileIndex,
            "totalFiles": progress.totalFiles,
            "bytesWritten": progress.bytesWritten,
            "bytesExpected": progress.bytesExpected,
            "packBytesWritten": progress.packBytesWritten,
            "packBytesExpected": progress.packBytesExpected,
            "receivedBytes": progress.receivedBytes,
            "verifying": progress.verifying,
          ])
        }
      }
    }
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "isQwenInstalled":
        result((try? OfflineSpeechModels.installed(.qwen)) != nil)
      case "offlineModelStatuses":
        let senseVoice = OfflineSpeechModels.status(.senseVoice)
        let qwen = OfflineSpeechModels.status(.qwen)
        let speakers = OfflineSpeechModels.status(.speakers)
        result([
          "sensevoice": [
            "installed": senseVoice.installed,
            "bytes": senseVoice.bytes,
            "partialBytes": senseVoice.partialBytes,
          ],
          "qwen": [
            "installed": qwen.installed,
            "bytes": qwen.bytes,
            "partialBytes": qwen.partialBytes,
          ],
          "speakers": [
            "installed": speakers.installed,
            "bytes": speakers.bytes,
            "partialBytes": speakers.partialBytes,
          ],
        ])
      case "deleteOfflineModel":
        guard let raw = args["pack"] as? String,
              let pack = OfflineSpeechModels.Pack(rawValue: raw) else {
          result(self.makeError("offline_model_delete"))
          return
        }
        if pack == .senseVoice { SenseVoiceRecognizer.shared.unloadIfLoaded(.senseVoice) }
        if pack == .qwen { SenseVoiceRecognizer.shared.unloadIfLoaded(.qwen) }
        Task { @MainActor in
          do {
            try await OfflineSpeechModels.shared.remove(pack)
            result(nil)
          } catch {
            result(self.makeError("offline_model_delete"))
          }
        }
      case "cancelOfflineModelDownload":
        guard let raw = args["pack"] as? String,
              let pack = OfflineSpeechModels.Pack(rawValue: raw) else {
          result(nil)
          return
        }
        Task { @MainActor in
          await OfflineSpeechModels.shared.cancelDownload(pack)
          result(nil)
        }
      case "prepareSenseVoice", "prepareQwen", "prepareSpeakerModels":
        let pack: OfflineSpeechModels.Pack = switch call.method {
        case "prepareSenseVoice": .senseVoice
        case "prepareQwen": .qwen
        default: .speakers
        }
        Task { @MainActor in
          do {
            try await OfflineSpeechModels.shared.prepare(pack)
            result(nil)
          } catch is CancellationError {
            result(self.makeError("offline_model_cancelled"))
          } catch let urlError as URLError where urlError.code == .cancelled {
            result(self.makeError("offline_model_cancelled"))
          } catch {
            result(self.makeError("offline_model_download"))
          }
        }
      case "transcribeWithSenseVoice", "transcribeWithQwen":
        let model: SenseVoiceRecognizer.Model = call.method == "transcribeWithQwen" ? .qwen : .senseVoice
        guard let bytes = args["audio"] as? FlutterStandardTypedData else {
          result(self.makeError("invalid_audio"))
          return
        }
        let requestId = args["requestId"] as? String
        let work = SenseVoiceRecognizer.shared.transcribe(bytes.data, model: model, onStarted: {
          if let requestId, self.localTranscriptions[requestId] != nil {
            self.channel?.invokeMethod("localTranscriptionStarted", arguments: requestId)
          }
        }) { outcome in
          if let requestId, self.localTranscriptions.removeValue(forKey: requestId) == nil { return }
          switch outcome {
          case .success(let text):
            result(text)
          case .failure(SenseVoiceRecognizer.Failure.invalidAudio):
            result(self.makeError("invalid_audio"))
          case .failure:
            result(self.makeError(model == .qwen ? "qwen_unavailable" : "sensevoice_unavailable"))
          }
        }
        if let requestId { self.localTranscriptions[requestId] = (work, result) }
      case "cancelLocalTranscription":
        if let requestId = call.arguments as? String,
           let request = self.localTranscriptions.removeValue(forKey: requestId) {
          request.work.cancel()
          request.reply(self.makeError("cancelled"))
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func makeError(_ code: String) -> FlutterError {
    FlutterError(code: code, message: code, details: nil)
  }
}
