import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingLive: Widget {
  private func clock(_ state: RecordingAttributes.ContentState) -> some View {
    Group {
      if let paused = state.paused {
        Text(paused)
      } else {
        Text(timerInterval: state.started...Date.distantFuture, countsDown: false)
      }
    }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
  }

  private func icon(_ state: RecordingAttributes.ContentState) -> some View {
    Image(systemName: state.paused == nil ? "waveform" : "pause.fill")
      .foregroundStyle(state.paused == nil ? Color.red : .orange)
  }

  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RecordingAttributes.self) { context in
      HStack(spacing: 12) {
        icon(context.state).font(.title)
        Text(context.state.label).font(.headline)
        Spacer()
        clock(context.state).font(.title2).multilineTextAlignment(.trailing).frame(width: 106)
      }.padding(20)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Label { Text(context.state.label) } icon: { icon(context.state) }
        }
        DynamicIslandExpandedRegion(.trailing) {
          clock(context.state).frame(width: 96).multilineTextAlignment(.trailing)
        }
      } compactLeading: {
        icon(context.state)
      } compactTrailing: {
        clock(context.state).frame(width: 58).multilineTextAlignment(.trailing)
      } minimal: {
        icon(context.state)
      }.keylineTint(.red)
    }
  }
}
