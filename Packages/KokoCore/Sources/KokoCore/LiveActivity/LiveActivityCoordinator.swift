import Foundation
import KokoShared
import Observation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import UIKit
#endif

/// What the Live Activity should show right now, derived from app state.
struct ActivityPlan: Equatable, Sendable {
    var cameraID: UUID
    var cameraName: String
    var state: CameraActivityState
    var connected: Bool
}

/// Drives the camera Live Activity (DESIGN.md §8.2).
///
/// - One serial stream of plans, so updates can never apply out of order.
/// - Pushes only when the phase / place / transfer step changes; the widget
///   renders "x seconds ago" itself from `lastFixAt`.
/// - Requests a new activity only in the foreground and only while connected
///   (ActivityKit refuses background requests); adopts an existing one at launch.
/// - Respects the user swiping it away until the next foreground connection.
/// - Ends at once when the camera drops while Koko is in the background: the
///   app stops location then and iOS suspends it, so no timer would ever run
///   to end it later (it stayed in the Dynamic Island all night). The last
///   state stays on the Lock Screen for a few minutes; the Dynamic Island
///   clears right away.
@MainActor
public final class LiveActivityCoordinator {
    private let coordinator: CameraCoordinator
    private let geotag: GeotagService
    private let transfers: TransferManager
    private let settings: Settings
    private var isForeground = false
    private var observeTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private let plans: AsyncStream<ActivityPlan?>
    private let planSink: AsyncStream<ActivityPlan?>.Continuation
    /// How long after a disconnect the activity lingers (greyed out) before ending.
    private let lingerAfterDisconnect: TimeInterval = 5 * 60

    public init(coordinator: CameraCoordinator, geotag: GeotagService, transfers: TransferManager, settings: Settings) {
        self.coordinator = coordinator
        self.geotag = geotag
        self.transfers = transfers
        self.settings = settings
        (plans, planSink) = AsyncStream.makeStream(of: ActivityPlan?.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func start() {
        guard observeTask == nil else { return }
        let applier = ActivityApplier()
        applyTask = Task { [plans] in
            for await plan in plans { await applier.apply(plan) }
        }
        observeTask = Task { [weak self] in
            guard let self else { return }
            let changes = Observations { [weak self] in self?.plan() }
            for await plan in changes {
                self.planSink.yield(plan ?? nil)
            }
        }
        // Linger timer: re-evaluate once the disconnect grace period ends.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                self.planSink.yield(self.plan())
            }
        }
    }

    public func setForeground(_ foreground: Bool) {
        isForeground = foreground
        ActivityApplier.foreground.withLockedValue { $0 = foreground }
        planSink.yield(plan())
    }

    /// End every Koko activity right now. Used when the app is terminated, so
    /// nothing is left on the Lock Screen / Dynamic Island for a dead app.
    public nonisolated static func endAllActivities() async {
        #if canImport(ActivityKit) && os(iOS)
        for activity in Activity<CameraActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        #endif
    }

    func plan() -> ActivityPlan? {
        guard settings.liveActivityEnabled, !coordinator.isStoppedByUser,
              let camera = coordinator.camera, camera.usesBluetooth else { return nil }
        let connected = coordinator.blePhase == .ready
        if !connected && !transfers.isRunning {
            guard let lost = coordinator.lastDisconnectAt, Date.now.timeIntervalSince(lost) < lingerAfterDisconnect else { return nil }
        }
        let phase: CameraActivityState.Phase
        var transfer: CameraActivityState.Transfer?
        if transfers.isRunning, transfers.batchTotal > 0 {
            phase = .transferring
            transfer = .init(completed: transfers.batchCompleted, total: transfers.batchTotal)
        } else if !settings.geotaggingEnabled {
            phase = .paused
        } else if coordinator.lastGeotagAt != nil, geotag.status == .active || geotag.status == .foregroundOnly {
            phase = .geotagging
        } else {
            phase = .waitingForFix
        }
        let state = CameraActivityState(phase: phase, lastFixAt: coordinator.lastGeotagAt, placeName: geotag.placeName, transfer: transfer)
        return ActivityPlan(cameraID: camera.id, cameraName: camera.name, state: state, connected: connected)
    }
}

/// Applies plans to ActivityKit, one at a time, off the main actor.
private actor ActivityApplier {
    static let foreground = LockedBox(false)

    #if canImport(ActivityKit) && os(iOS)
    private var activity: Activity<CameraActivityAttributes>?
    private var lastState: CameraActivityState?
    private var lastPush = Date.distantPast
    private var dismissedCameraID: UUID?
    private var wasConnected = false
    private var dismissalWatch: Task<Void, Never>?
    #endif

    func apply(_ plan: ActivityPlan?) async {
        #if canImport(ActivityKit) && os(iOS)
        guard let plan else {
            await end()
            return
        }
        // A new foreground connection lifts an earlier dismissal.
        let foreground = Self.foreground.withLockedValue { $0 }
        if plan.connected && !wasConnected && foreground { dismissedCameraID = nil }
        wasConnected = plan.connected
        if dismissedCameraID == plan.cameraID { return }

        // Camera gone and Koko in the background: end now, while we still can.
        if !plan.connected && !foreground && plan.state.transfer == nil {
            await finish(plan)
            return
        }

        if activity == nil || activity?.attributes.cameraID != plan.cameraID {
            if let existing = Activity<CameraActivityAttributes>.activities.first(where: {
                $0.attributes.cameraID == plan.cameraID && $0.activityState == .active
            }) {
                adopt(existing)
            } else {
                await end()
                guard foreground, plan.connected, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
                do {
                    let created = try Activity.request(
                        attributes: CameraActivityAttributes(cameraID: plan.cameraID, cameraName: plan.cameraName),
                        content: ActivityContent(state: plan.state, staleDate: staleDate(plan)),
                        pushType: nil
                    )
                    adopt(created)
                    lastState = plan.state
                    lastPush = .now
                    Log.activity.info("Live Activity started")
                } catch {
                    Log.activity.error("Live Activity request failed: \(error)")
                }
                return
            }
        }

        guard let activity else { return }
        // Throttle transfer progress; phase / place changes go out at once.
        if let last = lastState {
            let onlyProgress = last.phase == plan.state.phase && last.placeName == plan.state.placeName
                && last.lastFixAt == plan.state.lastFixAt
            if last == plan.state && plan.connected { return }
            if onlyProgress && plan.state.phase == .transferring && Date.now.timeIntervalSince(lastPush) < 2,
               plan.state.transfer?.completed != plan.state.transfer?.total {
                return
            }
            // Geotag times tick every interval; the widget shows relative time,
            // so only push those at most once a minute.
            if last.phase == plan.state.phase && last.placeName == plan.state.placeName && last.transfer == plan.state.transfer
                && plan.connected && Date.now.timeIntervalSince(lastPush) < 60 {
                return
            }
        }
        // Activity isn't annotated Sendable; it is only used from this actor.
        nonisolated(unsafe) let target = activity
        await target.update(ActivityContent(state: plan.state, staleDate: staleDate(plan)))
        lastState = plan.state
        lastPush = .now
        #endif
    }

    #if canImport(ActivityKit) && os(iOS)
    private func staleDate(_ plan: ActivityPlan) -> Date {
        plan.connected ? .now.addingTimeInterval(15 * 60) : .now.addingTimeInterval(60)
    }

    private func adopt(_ activity: Activity<CameraActivityAttributes>) {
        self.activity = activity
        dismissalWatch?.cancel()
        let cameraID = activity.attributes.cameraID
        // Runs on this actor (captures self); the applier lives as long as the app.
        dismissalWatch = Task {
            for await state in activity.activityStateUpdates {
                if state == .dismissed || state == .ended {
                    self.activityGone(cameraID: cameraID, dismissed: state == .dismissed)
                    return
                }
            }
        }
    }

    private func activityGone(cameraID: UUID, dismissed: Bool) {
        if dismissed {
            dismissedCameraID = cameraID
            Log.activity.info("Live Activity dismissed by user")
        }
        activity = nil
        lastState = nil
    }

    /// Ends the live activities with their last state. The system removes them
    /// from the Dynamic Island now and from the Lock Screen a few minutes
    /// later, without the app having to run again.
    private func finish(_ plan: ActivityPlan) async {
        dismissalWatch?.cancel()
        dismissalWatch = nil
        activity = nil
        lastState = nil
        let live = Activity<CameraActivityAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        guard !live.isEmpty else { return }
        // Keep running long enough to finish even if iOS is about to suspend us.
        let work = await MainActor.run { UIApplication.shared.beginBackgroundTask(withName: "End Live Activity") }
        let content = ActivityContent(state: plan.state, staleDate: .now)
        let until = Date.now.addingTimeInterval(5 * 60)
        for activity in live {
            nonisolated(unsafe) let target = activity
            await target.end(content, dismissalPolicy: .after(until))
        }
        Log.activity.info("Live Activity ended in background after disconnect (\(live.count))")
        await MainActor.run { UIApplication.shared.endBackgroundTask(work) }
    }

    /// Ends ours and any orphan left by an earlier run of the app.
    private func end() async {
        dismissalWatch?.cancel()
        dismissalWatch = nil
        activity = nil
        lastState = nil
        let all = Activity<CameraActivityAttributes>.activities
        guard !all.isEmpty else { return }
        for activity in all {
            nonisolated(unsafe) let target = activity
            await target.end(nil, dismissalPolicy: .immediate)
        }
        Log.activity.info("Live Activity ended (\(all.count))")
    }
    #endif
}

final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLockedValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
