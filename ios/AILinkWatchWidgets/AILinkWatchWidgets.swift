import SwiftUI
import WidgetKit

struct ChatLauncherEntry: TimelineEntry {
  let date: Date
  let snapshot: WatchComplicationSnapshot
}

struct ChatLauncherProvider: TimelineProvider {
  func placeholder(in context: Context) -> ChatLauncherEntry { sample }

  func getSnapshot(in context: Context, completion: @escaping (ChatLauncherEntry) -> Void) {
    completion(context.isPreview ? sample : entry)
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<ChatLauncherEntry>) -> Void) {
    let current = entry
    var entries = [current]
    // Expire a transient state even if the app is suspended or killed.
    if let expiry = current.snapshot.expiresAt, expiry > current.date {
      entries.append(ChatLauncherEntry(date: expiry, snapshot: current.snapshot.display(at: expiry)))
    }
    completion(Timeline(entries: entries, policy: .never))
  }

  private var entry: ChatLauncherEntry {
    let date = Date()
    let snapshot = (WatchComplicationStore().load() ?? .empty).display(at: date)
    return ChatLauncherEntry(date: date, snapshot: snapshot)
  }

  private var sample: ChatLauncherEntry {
    ChatLauncherEntry(date: .now, snapshot: WatchComplicationSnapshot(state: .complete,
      preview: "抬起手腕查看最新回复，点按打开完整聊天。", language: "zh", updatedAt: .now))
  }
}

struct ChatLauncherView: View {
  @Environment(\.widgetFamily) private var family
  let snapshot: WatchComplicationSnapshot

  var body: some View {
    ChatComplicationContentView(snapshot: snapshot, layout: layout)
      .widgetURL(WatchChatShortcut.chatURL)
      .containerBackground(.fill.tertiary, for: .widget)
      .accessibilityLabel("AI Link, \(snapshot.label)")
  }

  private var layout: WatchComplicationLayout {
    switch family {
    case .accessoryRectangular: return .rectangular
    case .accessoryInline: return .inline
    default: return .circular
    }
  }
}

enum WatchComplicationLayout { case rectangular, inline, circular }

/// Kept separate from the widget host so the exact layout can be rendered locally.
struct ChatComplicationContentView: View {
  let snapshot: WatchComplicationSnapshot
  let layout: WatchComplicationLayout

  @ViewBuilder var body: some View {
    switch layout {
    case .rectangular:
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 4) {
          Image(systemName: snapshot.state.symbol).widgetAccentable()
          Text(snapshot.label).lineLimit(1).minimumScaleFactor(0.8)
          Spacer(minLength: 2)
          Text(verbatim: "AI Link").fontWeight(.semibold)
        }.font(.system(size: 11))
        Text(snapshot.preview.isEmpty
          ? (snapshot.chinese ? "点按打开聊天" : "Tap to open chat") : snapshot.preview)
          .font(.system(size: 13, weight: .medium))
          .lineLimit(2).multilineTextAlignment(.leading)
          .truncationMode(snapshot.state == .replying ? .head : .tail)
          .frame(maxWidth: .infinity, alignment: .leading)
          .privacySensitive()
      }
    case .inline:
      Label(snapshot.state == .idle ? "AI Link" : snapshot.label, systemImage: snapshot.state.symbol)
    case .circular:
      ZStack {
        AccessoryWidgetBackground()
        Image(systemName: snapshot.state.symbol)
          .font(.system(size: 24, weight: .semibold)).widgetAccentable()
      }
    }
  }
}

struct AILinkChatWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: WatchChatShortcut.kind, provider: ChatLauncherProvider()) { entry in
      ChatLauncherView(snapshot: entry.snapshot)
    }
    .configurationDisplayName("AI Link")
    .description("AI Link")
    .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
  }
}

private struct RecordingLauncherEntry: TimelineEntry {
  let date: Date
  let snapshot: WatchRecordingShortcut.Snapshot
}

private struct RecordingLauncherProvider: TimelineProvider {
  func placeholder(in context: Context) -> RecordingLauncherEntry {
    RecordingLauncherEntry(date: .now, snapshot: .init(language: "zh", recording: false))
  }

  func getSnapshot(in context: Context, completion: @escaping (RecordingLauncherEntry) -> Void) {
    completion(entry)
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<RecordingLauncherEntry>) -> Void) {
    completion(Timeline(entries: [entry], policy: .never))
  }

  private var entry: RecordingLauncherEntry {
    let snapshot = WatchComplicationStore()
      .load(WatchRecordingShortcut.Snapshot.self, account: WatchRecordingShortcut.account)
      ?? .init(language: "zh", recording: false)
    return RecordingLauncherEntry(date: .now, snapshot: snapshot)
  }
}

private struct RecordingLauncherView: View {
  @Environment(\.widgetFamily) private var family
  @Environment(\.widgetRenderingMode) private var renderingMode
  let snapshot: WatchRecordingShortcut.Snapshot

  var body: some View {
    let chinese = snapshot.language != "en"
    let title = snapshot.recording
      ? (chinese ? "录音中" : "Recording")
      : (chinese ? "随手录音" : "Quick Recording")
    let symbol = snapshot.recording ? "record.circle.fill" : "waveform"
    let color = snapshot.recording && renderingMode == .fullColor ? Color.red : Color.primary
    Group {
      if family == .accessoryCircular {
        ZStack {
          AccessoryWidgetBackground()
          Image(systemName: symbol).font(.title3).foregroundStyle(color).widgetAccentable()
        }
      } else {
        Label(title, systemImage: symbol)
          .lineLimit(1).minimumScaleFactor(0.7)
          .foregroundStyle(color)
      }
    }
    .widgetURL(WatchRecordingShortcut.recordingURL)
    .containerBackground(.fill.tertiary, for: .widget)
    .accessibilityLabel(title)
  }
}

private struct AILinkRecordingWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: WatchRecordingShortcut.kind, provider: RecordingLauncherProvider()) { entry in
      RecordingLauncherView(snapshot: entry.snapshot)
    }
    .configurationDisplayName("随手录音")
    .description("打开 AI Link 随手录音并查看当前状态。")
    .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
  }
}

@main
struct AILinkWatchWidgets: WidgetBundle {
  var body: some Widget {
    AILinkChatWidget()
    AILinkRecordingWidget()
  }
}

#Preview(as: .accessoryCircular) {
  AILinkChatWidget()
} timeline: {
  ChatLauncherEntry(date: .now, snapshot: .empty)
}

#Preview(as: .accessoryRectangular) {
  AILinkChatWidget()
} timeline: {
  ChatLauncherEntry(date: .now, snapshot: WatchComplicationSnapshot(state: .replying,
    preview: "先完成最重要的一件事，再给自己留一点休息时间。", language: "zh", updatedAt: .now))
}
