import ActivityKit
import AppIntents
import KokoShared
import SwiftUI
import WidgetKit

/// Live Activity v2 (DESIGN.md §8). Everything shown is derived from the
/// attributes and `CameraActivityState`; times tick on their own via
/// `Text(_:style: .relative)`, so the app only pushes real state changes.
struct CameraLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CameraActivityAttributes.self) { context in
            LockScreenView(attributes: context.attributes, state: context.state, isStale: context.isStale)
                .activityBackgroundTint(nil)
                .widgetURL(DeepLink.camera(context.attributes.cameraID).url)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.cameraName, systemImage: "camera.fill")
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    PhaseIcon(phase: state.phase, isStale: context.isStale)
                        .font(.title3)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        DetailLine(state: state, isStale: context.isStale)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        StopButton()
                    }
                }
            } compactLeading: {
                PhaseIcon(phase: state.phase, isStale: context.isStale)
            } compactTrailing: {
                CompactTrailing(state: state)
            } minimal: {
                PhaseIcon(phase: state.phase, isStale: context.isStale)
            }
            .widgetURL(DeepLink.camera(context.attributes.cameraID).url)
        }
    }
}

private struct LockScreenView: View {
    let attributes: CameraActivityAttributes
    let state: CameraActivityState
    let isStale: Bool

    var body: some View {
        HStack(spacing: 14) {
            PhaseIcon(phase: state.phase, isStale: isStale)
                .font(.title2)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(attributes.cameraName)
                    .font(.headline)
                    .lineLimit(1)
                DetailLine(state: state, isStale: isStale)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let transfer = state.transfer, state.phase == .transferring {
                    ProgressView(value: transfer.fraction)
                        .tint(.accentColor)
                }
            }
            Spacer(minLength: 0)
            StopButton()
        }
        .padding()
    }
}

/// Disconnects and stops location until Koko is opened again.
private struct StopButton: View {
    var body: some View {
        Button(intent: StopKokoIntent()) {
            Label("Stop", systemImage: "stop.fill")
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .tint(.secondary)
        .accessibilityLabel("Stop Koko")
    }
}

private struct PhaseIcon: View {
    let phase: CameraActivityState.Phase
    let isStale: Bool

    var body: some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(isStale ? .secondary : tint)
    }

    private var symbol: String {
        if isStale { return "antenna.radiowaves.left.and.right.slash" }
        return switch phase {
        case .geotagging: "location.fill"
        case .waitingForFix: "location.magnifyingglass"
        case .transferring: "arrow.down.circle.fill"
        case .paused: "pause.circle.fill"
        }
    }

    private var tint: Color {
        switch phase {
        case .geotagging: .green
        case .waitingForFix: .orange
        case .transferring: .blue
        case .paused: .secondary
        }
    }
}

private struct DetailLine: View {
    let state: CameraActivityState
    let isStale: Bool

    var body: some View {
        if isStale {
            Text("Camera disconnected")
        } else {
            switch state.phase {
            case .geotagging:
                if let fixAt = state.lastFixAt {
                    HStack(spacing: 4) {
                        if let place = state.placeName {
                            Text(place).lineLimit(1)
                            Text("·")
                        }
                        Text(fixAt, style: .relative)
                    }
                } else {
                    Text("Sending location")
                }
            case .waitingForFix:
                Text("Waiting for a GPS fix")
            case .transferring:
                if let transfer = state.transfer {
                    Text("Downloading \(transfer.completed) of \(transfer.total)")
                } else {
                    Text("Downloading")
                }
            case .paused:
                Text("Geotagging paused")
            }
        }
    }
}

private struct CompactTrailing: View {
    let state: CameraActivityState

    var body: some View {
        switch state.phase {
        case .geotagging:
            if let fixAt = state.lastFixAt {
                Text(fixAt, style: .timer)
                    .monospacedDigit()
                    .frame(maxWidth: 44)
            }
        case .transferring:
            if let transfer = state.transfer {
                Text("\(transfer.completed)/\(transfer.total)")
                    .monospacedDigit()
            }
        case .waitingForFix, .paused:
            EmptyView()
        }
    }
}
