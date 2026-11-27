import AppKit

/// Waits until a just-locked app has settled before the first Touch ID prompt is shown.
///
/// Some apps (e.g. Telegram) bring themselves to the front again shortly after
/// launching, when their main window appears. If the Touch ID dialog is already
/// up at that moment it loses focus, and the fingerprint sensor stops responding.
/// Waiting for the app to settle avoids that in most cases;
/// `AuthenticationService` restarts the prompt as a fallback if focus is still stolen.
///
/// "Settled" means all of:
/// - the app has finished launching,
/// - it has a normal window on screen,
/// - it has not come to the front for `quietPeriod`.
///
/// An app that was already running (an app switch, not a fresh launch) and has a
/// window counts as settled immediately. The wait never exceeds `maxWait`,
/// counted from when the lock appeared.
final class AppSettleWaiter {
    /// How long the app must stay quiet (no activation) to count as settled.
    static let quietPeriod: TimeInterval = 0.3
    /// Latest time after the lock appeared at which the prompt is shown, settled or not.
    static let maxWait: TimeInterval = 1.5
    /// An app launched longer ago than this is treated as already running.
    static let freshLaunchWindow: TimeInterval = 1.5
    private static let pollInterval: TimeInterval = 0.1

    /// The wait in progress; a new wait cancels the previous one.
    private static var current: AppSettleWaiter?

    private let bundleID: String
    private let lockShownAt: Date
    private var completion: (() -> Void)?
    private var lastActivation: Date?
    private var observer: NSObjectProtocol?
    private var timer: Timer?

    /// Call `completion` once the app with `bundleID` has settled, or when the
    /// `maxWait` cap (counted from `lockShownAt`) is reached. Runs on the main thread.
    static func waitUntilSettled(
        bundleID: String,
        lockShownAt: Date,
        completion: @escaping () -> Void
    ) {
        current?.cancel()
        let waiter = AppSettleWaiter(bundleID: bundleID, lockShownAt: lockShownAt, completion: completion)
        current = waiter
        waiter.start()
    }

    private init(bundleID: String, lockShownAt: Date, completion: @escaping () -> Void) {
        self.bundleID = bundleID
        self.lockShownAt = lockShownAt
        self.completion = completion
    }

    private func start() {
        // A fresh launch counts the activation that triggered the lock as the
        // start of the quiet period. An already-running app is not delayed by it.
        if let app = runningApp, isFreshLaunch(app) {
            lastActivation = lockShownAt
        }

        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let self, app?.bundleIdentifier == self.bundleID else { return }
            self.lastActivation = Date()
        }

        if check() { return }

        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            _ = self?.check()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Returns true (and finishes) once settled or past the cap.
    private func check() -> Bool {
        let now = Date()

        guard let app = runningApp else {
            finish("app not running")
            return true
        }

        var missing: [String] = []
        if !app.isFinishedLaunching { missing.append("finished launching") }
        if !AppMonitorService.shared.appHasWindows(app) { missing.append("window") }
        if let lastActivation, now.timeIntervalSince(lastActivation) < Self.quietPeriod {
            missing.append("quiet")
        }

        if missing.isEmpty {
            finish(isFreshLaunch(app) ? "settled" : "already running")
            return true
        }
        if now.timeIntervalSince(lockShownAt) >= Self.maxWait {
            finish("cap reached, missing: " + missing.joined(separator: ", "))
            return true
        }
        return false
    }

    private var runningApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { !$0.isTerminated }
    }

    private func isFreshLaunch(_ app: NSRunningApplication) -> Bool {
        guard let launchDate = app.launchDate else { return false }
        return lockShownAt.timeIntervalSince(launchDate) < Self.freshLaunchWindow
    }

    private func finish(_ reason: String) {
        NSLog("[MakLock] Touch ID wait for %@: %.2fs after lock (%@)",
              bundleID, Date().timeIntervalSince(lockShownAt), reason)
        let completion = self.completion
        cancel()
        completion?()
    }

    private func cancel() {
        timer?.invalidate()
        timer = nil
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observer = nil
        completion = nil
        if Self.current === self { Self.current = nil }
    }
}
