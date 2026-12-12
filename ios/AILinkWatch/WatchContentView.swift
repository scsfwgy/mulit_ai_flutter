import SwiftUI
import AVFoundation

struct WatchContentView: View {
  @ObservedObject var session: WatchChatSession
  @ObservedObject private var purchases = ApplePurchaseStore.shared
  @Environment(\.scenePhase) private var scenePhase
  @State private var page = 0
  @State private var quickOrigin = 0
  @State private var savedAt: Date?
  @State private var finalSamples: [Float] = []
  @Environment(\.isLuminanceReduced) private var dimmed
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage("watchGestureGuideSeen") private var guideSeen = false
  @AppStorage("watchSimpleRecording") private var simpleRecording = false
  @GestureState private var holdingChat = false
  @State private var recordingPressStarted = false
  @State private var confirmClear = false
  @State private var choosingSystemVoice = false
  @State private var systemVoiceChoices: [AVSpeechSynthesisVoice] = []
  private let accent = Color(red: 24 / 255, green: 126 / 255, blue: 240 / 255)

  private func label(_ zh: String, _ en: String) -> String { session.chinese ? zh : en }

  var body: some View {
    ZStack {
      chatPage
        .opacity(page == 0 && guideSeen ? 1 : 0)
        .allowsHitTesting(page == 0 && guideSeen)
        .accessibilityHidden(page != 0 || !guideSeen)
      if page == 1 { settingsPage }
      else if page == 2 { quickRecordingScreen }
      else if !guideSeen { introduction }
    }
    .safeAreaInset(edge: .top, spacing: 4) {
      if page == 0 && guideSeen && !session.recording && !session.busy &&
          (session.quickRecording.state != nil || (session.turns.isEmpty && session.answer.isEmpty && session.transcript.isEmpty)) {
        Button { quickOrigin = 0; page = 2 } label: {
          Label(label("随手录音", "Quick Recording"), systemImage: "record.circle.fill")
            .font(.caption).foregroundStyle(.red).frame(minHeight: 32)
        }.buttonStyle(.plain)
      }
      if page == 0 && guideSeen && (session.processingLabel != nil || session.loadingAudio || session.playing) {
        speechIndicator.frame(height: 26).allowsHitTesting(false)
      }
    }
    .tint(accent)
    .blur(radius: session.recording ? 4 : 0)
    .overlay {
      if session.recording { recordingOverlay.allowsHitTesting(false) }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        session.refreshPhoneSettings()
        session.refreshPurchases()
        session.quickRecording.returnedToForeground()
        if session.quickRecording.isRecording { page = 2 }
        Task { await purchases.refresh() }
      }
      else { session.cancelRecording() }
      if phase == .background { session.quickRecording.cancelPendingStart() }
    }
    .alert(label("需要配置服务", "Services required"), isPresented: $session.configurationPrompt) {
      Button(label("查看设置", "View settings")) { page = 1 }
      Button(label("知道了", "OK"), role: .cancel) {}
    } message: {
      Text(session.configurationGuidance)
    }
    .onAppear {
      session.refreshPhoneSettings()
      session.quickRecording.publishShortcut()
      if session.quickRecording.state != nil { page = 2 }
      #if DEBUG && targetEnvironment(simulator)
      if ProcessInfo.processInfo.environment["AILINK_RECORDINGS"] == "1" { page = 2 }
      #endif
    }
    .alert(label("清除手表数据？", "Clear watch data?"), isPresented: $confirmClear) {
      Button(label("清除", "Clear"), role: .destructive) { session.clearLocalData() }
      Button(label("取消", "Cancel"), role: .cancel) {}
    } message: {
      Text(label("将删除手表保存的密钥、问答和未同步录音，手机数据保留。重新使用需同步手机配置。",
        "Deletes watch credentials, chats, and unsynced recordings. Phone data remains. Sync phone settings to use again."))
    }
    .onOpenURL { url in
      if WatchChatShortcut.opensChat(url) {
        page = 0
      } else if WatchRecordingShortcut.opensRecording(url) {
        page = 2
      }
    }
    .onChange(of: page) { _, value in
      if value != 0 { session.cancelRecording() }
      if value != 2 { session.quickRecording.cancelPendingStart() }
    }
    .sheet(isPresented: $choosingSystemVoice) { systemVoiceSheet }
    .onChange(of: holdingChat) { _, holding in
      // Release or interruption must also stop a pending recording preflight.
      if !holding && recordingPressStarted {
        session.cancelRecording()
        recordingPressStarted = false
      }
    }
  }

  private var quickRecordingScreen: some View {
    let quick = session.quickRecording
    return Group {
      if let savedAt {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || dimmed)) { frame in
          let t = reduceMotion || dimmed ? 1.0 : min(1, max(0, frame.date.timeIntervalSince(savedAt) / 0.38))
          VStack(spacing: 10) {
            ZStack {
              HStack(spacing: 2) {
                ForEach(0..<finalSamples.count, id: \.self) { i in
                  Capsule().fill(.red).frame(width: 2, height: 2 + CGFloat(finalSamples[i]) * 22)
                }
              }.scaleEffect(x: 1 - t, y: 1 - t).opacity(1 - t)
              Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .font(.system(size: 46)).scaleEffect(1 - pow(1 - t, 3)).opacity(t)
            }.frame(height: 52)
            Text(label("录音已保存", "Recording saved")).font(.caption)
          }
        }.task {
          try? await Task.sleep(for: .milliseconds(790))
          self.savedAt = nil
        }.onDisappear { self.savedAt = nil }
      } else if quick.animatingStart {
        if scenePhase == .active {
          QuickRecordingLaunch(title: label("正在开启录音", "Starting recording")) {
            quick.finishStartAnimation()
          }
        } else {
          Color.black.ignoresSafeArea()
        }
      } else {
        quickRecordingPage
      }
    }
    .transition(.identity)
    .transaction { transaction in
      // The recording controls and the previous page must never crossfade.
      transaction.animation = nil
      transaction.disablesAnimations = true
    }
  }

  private var quickRecordingPage: some View {
    let quick = session.quickRecording
    let live = quick.isRecording
    let active = quick.state != nil
    let status = quick.storageError ? label("请检查存储空间", "Check storage")
      : quick.permissionDenied ? label("请允许麦克风权限", "Allow mic access")
      : quick.requesting ? label("等待授权", "Waiting for access")
      : live ? label("录音中", "Recording")
      : quick.state?.phase == .interrupted ? label("已中断", "Interrupted")
      : active ? label("已暂停", "Paused") : label("随手录音", "Quick Recording")
    return GeometryReader { geo in
      let compact = geo.size.height < 165
      let size: CGFloat = compact ? 44 : 52
      VStack(spacing: 0) {
        HStack(spacing: 2) {
          Button { page = quickOrigin } label: {
            Image(systemName: "chevron.left").frame(width: 32, height: 32)
          }.buttonStyle(.plain).accessibilityLabel(label("返回", "Back"))
          Text(status).font(.system(size: compact ? 14 : 16, weight: .semibold))
            .foregroundStyle(live ? Color.red : active || quick.storageError || quick.permissionDenied ? .orange : .white)
            .lineLimit(1).minimumScaleFactor(0.65).frame(maxWidth: .infinity)
          Color.clear.frame(width: 32, height: 1)
        }
        Spacer(minLength: 0)
        if active {
          TimelineView(.periodic(from: .now, by: dimmed ? 60 : 1)) { time in
            let seconds = quick.elapsed(at: time.date)
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
              .font(.system(size: compact ? 31 : 38, weight: .medium, design: .rounded))
              .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
          }
          TimelineView(.animation(minimumInterval: 0.075, paused: !live || dimmed || reduceMotion)) { _ in
            let samples = live && !dimmed && !reduceMotion ? quick.samples : []
            HStack(spacing: 2) {
              ForEach(0..<33, id: \.self) { index in
                Capsule().frame(height: 2 + (samples.isEmpty ? 0 : CGFloat(samples[index]) * (compact ? 14 : 23)))
              }
            }.foregroundStyle(live ? Color.red : .gray)
          }.frame(height: compact ? 17 : 27).padding(.horizontal, 18).accessibilityHidden(true)
          Spacer(minLength: 0)
          HStack(spacing: 22) {
            Button { session.toggleQuickRecording() } label: {
              Image(systemName: live ? "pause.fill" : "play.fill")
                .frame(width: size, height: size)
                .background(live ? Color(white: 0.2) : .green, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel(live ? label("暂停", "Pause") : label("继续", "Resume"))
            HoldToFinish(size: size, title: label("按住结束", "Hold to finish")) {
              finalSamples = quick.samples
              quick.finish()
              if quick.outcome == .pending || quick.outcome == .received { savedAt = .now }
            }
          }.disabled(quick.requesting || session.recording)
          TimelineView(.periodic(from: .now, by: dimmed ? 60 : 1)) { time in
            Text(quick.elapsed(at: time.date) < 5 ? label("不足 5 秒不保存", "5s minimum")
                 : label("按住方块结束", "Hold square to finish"))
              .font(.system(size: 10)).foregroundStyle(.secondary).padding(.top, 3)
          }
        } else {
          Button { session.toggleQuickRecording() } label: {
            TimelineView(.animation(minimumInterval: 0.05, paused: dimmed || reduceMotion)) { time in
              let pulse = dimmed || reduceMotion ? 0 : sin(time.date.timeIntervalSinceReferenceDate * 2.7)
              Circle().fill(Color.red.gradient).padding(7)
                .overlay(Circle().stroke(.white.opacity(0.75), lineWidth: 2))
                .shadow(color: .red.opacity(0.38 + pulse * 0.2), radius: 8 + pulse * 3)
            }.frame(width: compact ? 64 : 78, height: compact ? 64 : 78)
          }.buttonStyle(.plain).disabled(session.recording || quick.requesting)
            .accessibilityLabel(label("开始录音", "Start recording"))
          Spacer(minLength: 0)
          Group {
            switch quick.outcome {
            case .discarded: Text(label("不足 5 秒，未保存", "Under 5s · Discarded"))
            case .pending: Label(label("已保存 · 待同步", "Saved · Pending"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .received: Label(label("音频已同步", "Audio synced"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case nil: Text(label("点击录音", "Tap to record"))
            }
          }.font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
      }.frame(width: geo.size.width, height: geo.size.height)
    }.contentShape(Rectangle()).simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
      if drag.translation.width > 46 && drag.translation.width > abs(drag.translation.height) * 2 { page = quickOrigin }
    })
  }

  private var introduction: some View {
    ScrollView {
      VStack(spacing: 12) {
        Text(label("开始聊天", "Start chatting")).font(.headline)
        gestureInstructions
        Button(label("知道了", "Got it")) { guideSeen = true }
      }.padding(.horizontal, 8).padding(.vertical, 8)
    }
  }

  private var gestureInstructions: some View {
    VStack(spacing: 10) {
      Text(session.usesSystemInput
        ? label("点击提问，使用系统听写或键盘输入，确认文字后发送。语音服务可在 iPhone 设置中切换。",
          "Tap to ask with system dictation or keyboard, then confirm to send. Change voice services in iPhone settings.")
        : label("长按屏幕说话，松手发送；左上滑取消，右上滑转文字后确认。",
          "Hold to speak, release to send. Slide up-left to cancel, up-right to review text."))
      Text(label("双击切换聊天与设置，设置页右滑返回；上下滑动查看内容。",
        "Double-tap to switch chat and settings. Swipe right to leave settings; swipe up or down to read."))
    }.font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
  }

  private func voiceQuality(_ value: Int) -> String {
    switch value {
    case 2: return label("增强", "Enhanced")
    case 3: return label("高品质", "Premium")
    default: return label("标准", "Standard")
    }
  }

  private var chatPage: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          Color.clear.frame(height: 0).id("top")
          if session.usesSystemInput && !session.awaitingConfirmation {
            TextFieldLink(prompt: Text(label("请输入问题", "Enter your question"))) {
              Image(systemName: "mic.fill").font(.system(size: 24))
            } onSubmit: { session.acceptSystemTranscript($0) }
            .accessibilityLabel(label("语音或文字提问", "Ask by voice or text"))
            .disabled(session.busy || session.quickRecording.ownsMicrophone)
            .frame(maxWidth: .infinity)
          }

          if !session.status.isEmpty && session.processingLabel == nil {
            Text(session.status).font(.system(size: 12)).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if !session.transcript.isEmpty {
            Text("\(label("我", "Me")) · \(session.transcript)")
              .font(.system(size: 12)).foregroundStyle(.secondary)
          }
          if !session.answer.isEmpty {
            WatchMarkdownView(session.answer)
              .padding(.bottom, 8)
          }
          if session.awaitingConfirmation {
            Button(label("确认发送", "Confirm and send")) { session.confirmTranscript() }
              .frame(maxWidth: .infinity)
            Button(session.usesSystemInput ? label("重新输入", "Enter again") : label("重新录音", "Record again")) { session.resetForRecording() }
              .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
          }
          if session.turns.isEmpty && session.transcript.isEmpty && session.answer.isEmpty {
            Text(label("还没有问答", "No chats yet")).font(.system(size: 13)).foregroundStyle(.secondary)
          }
          ForEach(session.visibleHistory.reversed()) { turn in
            VStack(alignment: .leading, spacing: 4) {
              Text("\(label("我", "Me")) · \(turn.question)")
                .font(.system(size: 12)).foregroundStyle(.secondary)
              WatchMarkdownView(turn.answer)
            }.padding(.bottom, 8)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.bottom, 12)
      }
      .scrollDisabled(recordingPressStarted)
      .contentShape(Rectangle())
      .onTapGesture(count: 2) { page = 1 }
      .simultaneousGesture(recordingGesture, including: session.usesSystemInput ? .none : .all)
      .accessibilityHint(session.usesSystemInput ? label("点击提问按钮输入，双击进入设置", "Tap Ask to enter text, double-tap for settings") : label("长按录音，双击进入设置", "Hold to record, double-tap for settings"))
      .onChange(of: session.scrollGeneration) { _, _ in proxy.scrollTo("top", anchor: .top) }
    }
  }

  private var recordingGesture: some Gesture {
    LongPressGesture(minimumDuration: 0.5, maximumDistance: 10)
      .sequenced(before: DragGesture(minimumDistance: 0))
      .updating($holdingChat) { value, state, _ in
        if case .second(true, _) = value { state = true }
      }
      .onChanged { value in
        guard case .second(true, let drag) = value, !session.busy else { return }
        if !recordingPressStarted {
          recordingPressStarted = true
          session.startRecording()
        }
        session.releaseAction = WatchReleaseAction.fromDrag(drag?.translation ?? .zero)
      }
      .onEnded { value in
        guard recordingPressStarted else { return }
        let action: WatchReleaseAction
        if case .second(true, let drag) = value {
          action = WatchReleaseAction.fromDrag(drag?.translation ?? .zero)
        } else { action = .cancel }
        session.stopRecording(action: action)
        recordingPressStarted = false
      }
  }

  private var settingsPage: some View {
    ScrollView {
      VStack(spacing: 10) {
        VStack(spacing: 4) {
          Text(label("设置", "Settings")).font(.headline)
          Text(label("双击或右滑返回聊天", "Double-tap or swipe right to chat"))
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        Text(session.connectionLabel).font(.system(size: 12)).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Button { quickOrigin = 1; page = 2 } label: {
          Label(label("随手录音", "Quick Recording"), systemImage: "record.circle")
        }
        Button(label("开启新话题", "Start new topic")) {
          session.startNewTopic()
          page = 0
        }.disabled(session.busy || session.recording)
        Text(label("清空当前聊天；历史问答同步保存到手机，离线记录将在重连后同步。",
          "Clears the current chat. History is saved to your phone; offline chats sync after reconnecting."))
          .font(.system(size: 10)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if !session.usesSystemInput {
          VStack(alignment: .leading, spacing: 6) {
            Text(label("录音界面", "Recording view")).font(.system(size: 12)).foregroundStyle(.secondary)
            HStack(spacing: 4) {
              recordingMode(label("新手模式", "Beginner"), simple: false)
              recordingMode(label("简洁模式", "Simple"), simple: true)
            }
            Text(label("新手：显示方向提示、波形和计时。\n简洁：仅显示语音图标和音量环。\n两种模式的录音手势相同。",
              "Beginner: hints, waveform and timer.\nSimple: voice icon and volume ring.\nBoth use the same recording gestures."))
              .font(.system(size: 10)).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
        serviceDetails(label("文本模型", "Text model"),
          provider: session.configuration?.providerName, model: session.configuration?.model)
        serviceDetails(label("语音识别", "Speech recognition"),
          provider: session.usesSystemInput ? label("苹果系统听写", "Apple system dictation") : session.configuration?.asr?.providerName, model: session.configuration?.asr?.asrModel, system: session.usesSystemInput)
        serviceDetails(label("语音朗读", "Speech synthesis"),
          provider: session.configuration?.systemTts == true ? label("苹果系统朗读", "Apple system speech") : session.configuration?.tts?.providerName, model: session.configuration?.tts?.ttsModel,
          voice: session.configuration?.tts?.voice, showVoice: true, system: session.configuration?.systemTts == true)
        if session.configuration?.systemTts == true {
          Button {
            // Enumerate once on entry, not on every scroll/focus update.
            systemVoiceChoices = session.availableSystemVoices
            choosingSystemVoice = true
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 3) {
                Text(label("系统朗读音色", "System speech voice"))
                Text(systemVoiceSelectionLabel).font(.system(size: 11)).foregroundStyle(.secondary)
              }
              Spacer()
              Image(systemName: "chevron.right").font(.system(size: 11))
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          Text(label("显示当前语言及已选可用音色；手机所选音色不可用时使用默认音色。",
            "Lists available voices for the current language and selection. Unavailable iPhone voices fall back to the default."))
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(label("联网搜索", "Web search")).font(.system(size: 13, weight: .semibold))
          serviceField(label("状态", "Status"), value: session.configuration?.searchEnabled == true
            ? label("已开启", "Enabled") : label("已关闭", "Disabled"))
          serviceField(label("提供商", "Provider"), value: session.configuration?.search?.name)
          serviceField(label("搜索服务", "Search service"), value: session.configuration?.search?.service == "bocha"
            ? label("博查", "Bocha") : session.configuration?.search?.serviceLabel)
        }.frame(maxWidth: .infinity, alignment: .leading)
        if !session.textReady || !session.asrReady {
          Text(session.configurationGuidance).font(.system(size: 11)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        Toggle(label("自动播报回答", "Speak replies automatically"), isOn: Binding(
          get: { session.speak }, set: { session.setSpeak($0) }
        ))
        if purchases.enabled {
          Text(label(purchases.permanent ? "已永久解锁" : purchases.canUse ? "7 天试用中" : "试用与永久解锁请在 iPhone 操作",
                     purchases.permanent ? "Permanently unlocked" : purchases.canUse ? "7-day trial active" : "Start trial or unlock on iPhone"))
            .font(.system(size: 11)).foregroundStyle(.secondary)
          Button(label("刷新购买权益", "Refresh purchases")) {
            session.refreshPurchases()
          }
          .disabled(session.syncingPurchases)
          if !session.purchasesStatus.isEmpty {
            Text(session.purchasesStatus).font(.system(size: 11)).foregroundStyle(.secondary)
          }
        }
        Button(label("同步手机配置", "Sync phone settings")) { session.refreshPhoneSettings(manual: true) }
        if !session.settingsStatus.isEmpty {
          Text(session.settingsStatus).font(.system(size: 11)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        if session.playing || session.loadingAudio {
          Button(label("停止播放", "Stop playback")) { session.stopPlayback() }
        }
        gestureInstructions
        Text(label("模型、语音与联网服务在手机端设置", "Set up text, voice and search services on phone"))
          .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        Text(label("优先由手表请求；手表网络不可用时尝试手机。密钥保存在手表钥匙串。", "Uses the watch first, then tries the phone if the watch network is unavailable. Credentials are stored in watch Keychain."))
          .font(.system(size: 10)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        Button(label("清除手表配置和问答", "Clear watch settings and chats"), role: .destructive) { confirmClear = true }
          .disabled(session.busy || session.recording || session.syncingSettings)
        Button(label("返回聊天", "Back to chat")) { page = 0 }
          .buttonStyle(.plain).foregroundStyle(accent).padding(.vertical, 8)
      }.font(.system(size: 13)).padding(.horizontal, 8)
    }
    .contentShape(Rectangle())
    .highPriorityGesture(TapGesture(count: 2).onEnded { page = 0 })
    .simultaneousGesture(
      DragGesture(minimumDistance: 20).onEnded { value in
        let translation = value.translation
        if translation.width > 48 && translation.width > abs(translation.height) * 1.5 {
          page = 0
        }
      }
    )
    .accessibilityHint(label("双击或右滑返回聊天", "Double-tap or swipe right to chat"))
  }

  private var systemVoiceSelectionLabel: String {
    guard !session.systemVoiceIdentifier.isEmpty else { return label("跟随手机", "Follow iPhone") }
    guard let voice = AVSpeechSynthesisVoice(identifier: session.systemVoiceIdentifier) else {
      return label("音色不可用，使用默认音色", "Voice unavailable; using default")
    }
    return "\(voice.name) · \(voice.language) · \(voiceQuality(voice.quality.rawValue))"
  }

  private var systemVoiceSheet: some View {
    NavigationStack {
      List {
        Button {
          session.setSystemVoice("")
          choosingSystemVoice = false
        } label: {
          HStack {
            Text(label("跟随手机", "Follow iPhone"))
            Spacer()
            if session.systemVoiceIdentifier.isEmpty { Image(systemName: "checkmark") }
          }
        }
        ForEach(systemVoiceChoices, id: \.identifier) { voice in
          Button {
            session.setSystemVoice(voice.identifier)
            choosingSystemVoice = false
          } label: {
            HStack {
              Text("\(voice.name) · \(voice.language) · \(voiceQuality(voice.quality.rawValue))")
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
              Spacer()
              if session.systemVoiceIdentifier == voice.identifier { Image(systemName: "checkmark") }
            }
          }
        }
      }
      .navigationTitle(label("系统朗读音色", "System speech voice"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(label("取消", "Cancel")) { choosingSystemVoice = false }
        }
      }
    }
  }

  private var speechIndicator: some View {
    TimelineView(.animation(minimumInterval: 0.08)) { timeline in
      let time = timeline.date.timeIntervalSinceReferenceDate
      HStack(spacing: 6) {
        if session.processingLabel != nil || session.loadingAudio {
          Circle().trim(from: 0.15, to: 0.95)
            .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 14, height: 14)
            .rotationEffect(.degrees(time * 260))
        } else {
          HStack(spacing: 2) {
            ForEach(0..<5) { index in
              Capsule().fill(accent)
                .frame(width: 3, height: 5 + 11 * (sin(time * 7 + Double(index) * 1.3) + 1) / 2)
            }
          }.frame(width: 23, height: 18)
        }
        Text(session.processingLabel ?? (session.loadingAudio ? label("语音加载中", "Loading audio") : label("播放语音中", "Playing audio")))
          .font(.system(size: 10))
      }.frame(height: 18).fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
    }
  }

  private func serviceDetails(_ title: String, provider: String?, model: String?, voice: String? = nil, showVoice: Bool = false, system: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.system(size: 13, weight: .semibold))
      serviceField(label("提供商", "Provider"), value: provider,
        fallback: model?.isEmpty == false ? label("同步后显示", "Sync to display") : nil)
      if system {
        Text(label("无需语音服务密钥", "No voice API key needed"))
          .font(.system(size: 10)).foregroundStyle(.secondary)
      } else {
        serviceField(label("模型 ID", "Model ID"), value: model)
        if showVoice { serviceField(label("音色", "Voice"), value: voice) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(10)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
  }

  private func recordingMode(_ title: String, simple: Bool) -> some View {
    Button { simpleRecording = simple } label: {
      Text(title).font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity).padding(.vertical, 10)
        .foregroundStyle(simpleRecording == simple ? .white : .secondary)
        .background(simpleRecording == simple ? accent : Color.secondary.opacity(0.15),
          in: RoundedRectangle(cornerRadius: 10))
    }.buttonStyle(.plain)
      .accessibilityAddTraits(simpleRecording == simple ? .isSelected : [])
  }

  private func serviceField(_ title: String, value: String?, fallback: String? = nil) -> some View {
    let display = value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    return VStack(alignment: .leading, spacing: 2) {
      Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
      Text(display ?? fallback ?? label("未配置", "Not configured"))
        .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
    }
  }

  private var recordingOverlay: some View {
    let cancelling = session.releaseAction == .cancel
    let reviewing = session.releaseAction == .review
    let color = cancelling ? Color.red : reviewing ? Color.green : accent
    let seconds = session.elapsedMs / 1000
    let time = String(format: "%02d:%02d.%d", seconds / 60, seconds % 60, session.elapsedMs % 1000 / 100)
    return GeometryReader { geometry in
      let diameter = min(geometry.size.width, geometry.size.height) * 0.92
      ZStack {
        Color.black.opacity(0.6).ignoresSafeArea()
        if simpleRecording {
          TimelineView(.animation(minimumInterval: 0.05)) { timeline in
            let pulse = (sin(timeline.date.timeIntervalSinceReferenceDate * .pi * 2) + 1) / 2
            let size = diameter * 0.7
            ZStack {
              Circle().stroke(color.opacity(0.45), lineWidth: 2)
                .scaleEffect(1.04 + session.level * 0.1 + pulse * 0.02)
              Circle().fill(color.opacity(0.2))
              Image(systemName: cancelling ? "xmark" : reviewing ? "text.alignleft" : "mic.fill")
                .font(.system(size: size * 0.35, weight: .medium)).foregroundStyle(color)
            }.frame(width: size, height: size)
              .accessibilityLabel(cancelling ? label("松开取消", "Release to cancel")
                : reviewing ? label("松开转文字", "Release to transcribe") : label("正在录音", "Recording"))
          }
        } else {
          VStack(spacing: 7) {
            HStack {
              recordingTarget("arrow.up.left", label("取消", "Cancel"), selected: cancelling, color: .red)
              Spacer(minLength: 8)
              recordingTarget("arrow.up.right", label("转文字", "Text"), selected: reviewing, color: .green)
            }
            Image(systemName: cancelling ? "xmark" : reviewing ? "text.alignleft" : "mic.fill")
              .font(.system(size: 28, weight: .medium)).foregroundStyle(color)
              .frame(width: 64, height: 64).background(color.opacity(0.15), in: Circle())
            TimelineView(.animation(minimumInterval: 0.05)) { timeline in
              HStack(spacing: 3) {
                ForEach(0..<19) { index in
                  let weight = 1 - Double(abs(index - 9)) / 10
                  let pulse = abs(sin(timeline.date.timeIntervalSinceReferenceDate / 1.5 * .pi * 2 + Double(index) * 0.63)) * 0.72 + 0.28
                  Capsule().fill(color)
                    .frame(width: 2.5, height: 2 + 12 * (0.15 + session.level * 0.85) * weight * pulse)
                }
              }.frame(height: 14)
            }
            Text(time).font(.system(size: 18, weight: .medium, design: .monospaced))
            Text(cancelling ? label("松开取消", "Release to cancel") : reviewing ? label("松开转文字", "Release to transcribe") : label("松开发送", "Release to send"))
              .font(.system(size: 11)).foregroundStyle(session.releaseAction == .send ? .secondary : color)
          }
          .lineLimit(1).minimumScaleFactor(0.75)
          .frame(width: diameter * 0.72).frame(width: diameter, height: diameter)
          .background(.regularMaterial, in: Circle())
        }
      }.frame(width: geometry.size.width, height: geometry.size.height)
    }
  }
  private func recordingTarget(_ icon: String, _ title: String, selected: Bool, color: Color) -> some View {
    HStack(spacing: 3) {
      Image(systemName: icon)
        .font(.system(size: 11, weight: .medium))
      Text(title).font(.system(size: 10))
    }.foregroundStyle(selected ? color : .secondary)
      .padding(.horizontal, 5).padding(.vertical, 4)
      .background(selected ? color.opacity(0.15) : .clear, in: Capsule())
  }

}

private struct QuickRecordingLaunch: View {
  let title: String
  let onFinished: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var beganAt = Date.now
  private let duration: TimeInterval = 0.55
  private let highlight = Color(red: 1, green: 0.28, blue: 0.37)

  var body: some View {
    GeometryReader { geometry in
      let width = min(geometry.size.width, geometry.size.height)
      let diameter = min(width * 0.36, 74)
      TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
        let progress = reduceMotion ? 1 : min(1, max(0, timeline.date.timeIntervalSince(beganAt) / duration))
        let expansion = 1 - pow(1 - progress, 3)
        ZStack {
          Color.black
          RadialGradient(colors: [highlight.opacity(0.14 + 0.12 * (1 - progress)), .black],
                         center: .center, startRadius: 0, endRadius: width * 0.62)
          if !reduceMotion {
            Circle()
              .strokeBorder(highlight.opacity(0.6 * (1 - progress)), lineWidth: 1.5)
              .frame(width: diameter + width * expansion, height: diameter + width * expansion)
            Circle()
              .strokeBorder(highlight.opacity(0.38 * (1 - progress)), lineWidth: 1)
              .frame(width: diameter + width * expansion * 0.62,
                     height: diameter + width * expansion * 0.62)
          }
          VStack(spacing: 10) {
            Image(systemName: "mic.fill")
              .font(.system(size: diameter * 0.43, weight: .semibold))
              .foregroundStyle(.white)
              .frame(width: diameter, height: diameter)
              .background(
                LinearGradient(colors: [highlight, Color(red: 0.67, green: 0.02, blue: 0.14)],
                               startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle()
              )
              .overlay(Circle().strokeBorder(.white.opacity(0.2)))
              .scaleEffect(0.86 + 0.14 * expansion)
            Text(title)
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.white.opacity(0.86))
          }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .clipped()
      }
    }
    .ignoresSafeArea()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
    .task {
      beganAt = .now
      do { try await Task.sleep(for: .seconds(reduceMotion ? 0.12 : duration)) }
      catch { return }
      guard !Task.isCancelled else { return }
      onFinished()
    }
  }
}

private struct HoldToFinish: View {
  let size: CGFloat
  let title: String
  let finish: () -> Void
  @GestureState private var down = false
  @State private var start = Date()
  var body: some View {
    Image(systemName: "stop.fill").frame(width: size, height: size)
      .background(Color.red, in: Circle())
      .overlay {
        if down {
          TimelineView(.animation) { time in
            Circle().trim(from: 0, to: min(1, max(0, time.date.timeIntervalSince(start) / 0.65)))
              .stroke(.white, lineWidth: 3).rotationEffect(.degrees(-90))
          }
        }
      }.contentShape(Circle())
      .gesture(LongPressGesture(minimumDuration: 0.65, maximumDistance: 16)
        .updating($down) { pressed, state, _ in state = pressed }
        .onEnded { _ in finish() })
      .onChange(of: down) { _, pressed in if pressed { start = Date() } }
      .accessibilityLabel(title).accessibilityAddTraits(.isButton)
      .accessibilityAction { finish() }
  }
}
