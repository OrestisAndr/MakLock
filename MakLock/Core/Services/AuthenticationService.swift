import AppKit
import LocalAuthentication

/// Thread-safe "this evaluation has returned" flag. Set on LocalAuthentication's
/// reply thread, read on the main thread, so a focus change that arrives after
/// the user already finished (Touch ID success or Cancel) never restarts the prompt.
private final class TouchIDEvaluation {
    private let lock = NSLock()
    private var finished = false

    func markFinished() {
        lock.lock(); finished = true; lock.unlock()
    }

    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }
}

/// Handles Touch ID and password authentication.
final class AuthenticationService {
    static let shared = AuthenticationService()

    /// Whether a Touch ID evaluation is currently in progress.
    private(set) var isAuthenticating = false

    /// The active LAContext — kept so it can be cancelled on overlay dismiss.
    private var activeContext: LAContext?

    // MARK: Touch ID focus recovery
    //
    // Some apps (e.g. Telegram) bring themselves to the front again shortly after
    // launching. If that happens after the Touch ID dialog has appeared, the dialog
    // stays on screen but loses focus, and the fingerprint sensor ignores the finger
    // until the user clicks it. When the locked app activates while Touch ID is
    // pending, the prompt is quietly cancelled and shown again, so it regains focus.

    /// How many times one unlock may restart the prompt after a focus steal.
    private static let maxFocusRestarts = 3
    /// Delay before re-showing the prompt, so the app's own activation settles first.
    private static let focusRestartDelay: TimeInterval = 0.3

    /// The current Touch ID evaluation. Results from any other (cancelled) one are ignored.
    private var activeEvaluation: TouchIDEvaluation?
    /// Completion of the current Touch ID unlock, called exactly once.
    private var touchIDCompletion: ((AuthResult) -> Void)?
    private var activationObserver: NSObjectProtocol?
    private var pendingRestart: DispatchWorkItem?
    private var focusRestarts = 0

    private init() {}

    /// Attempt Touch ID authentication.
    /// Concurrent calls are silently ignored — only one evaluatePolicy at a time.
    ///
    /// - Parameter lockedBundleID: The app being unlocked. If it comes to the front
    ///   while the prompt is pending, the prompt is restarted so it regains focus.
    func authenticateWithTouchID(
        reason: String = "Unlock this app",
        lockedBundleID: String? = nil,
        completion: @escaping (AuthResult) -> Void
    ) {
        guard !isAuthenticating else {
            NSLog("[MakLock] Touch ID already in progress — ignoring duplicate call")
            return
        }

        var error: NSError?
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            completion(.failure(mapLAError(error)))
            return
        }

        isAuthenticating = true
        touchIDCompletion = completion
        focusRestarts = 0

        if let lockedBundleID {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == lockedBundleID else { return }
                self?.restartAfterFocusSteal(reason: reason, bundleID: lockedBundleID)
            }
        }

        startTouchIDEvaluation(reason: reason)
    }

    private func startTouchIDEvaluation(reason: String) {
        let context = LAContext()
        let evaluation = TouchIDEvaluation()
        activeContext = context
        activeEvaluation = evaluation

        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, error in
            evaluation.markFinished()
            DispatchQueue.main.async {
                self.finishTouchIDEvaluation(evaluation, success: success, error: error)
            }
        }
    }

    /// The locked app took focus from the Touch ID dialog: cancel it and show a fresh one.
    private func restartAfterFocusSteal(reason: String, bundleID: String) {
        guard isAuthenticating,
              pendingRestart == nil,
              let evaluation = activeEvaluation,
              !evaluation.isFinished,
              focusRestarts < Self.maxFocusRestarts else { return }

        focusRestarts += 1
        NSLog("[MakLock] %@ took focus from Touch ID — restarting prompt (%d/%d)",
              bundleID, focusRestarts, Self.maxFocusRestarts)

        // Detach first so the cancelled evaluation's error is ignored.
        activeEvaluation = nil
        let context = activeContext
        activeContext = nil
        context?.invalidate()

        let restart = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRestart = nil
            self.startTouchIDEvaluation(reason: reason)
        }
        pendingRestart = restart
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusRestartDelay, execute: restart)
    }

    private func finishTouchIDEvaluation(_ evaluation: TouchIDEvaluation, success: Bool, error: Error?) {
        // A cancelled (restarted) evaluation can only fail; ignore that failure.
        // A success always counts, even in the rare race with a restart.
        guard success || evaluation === activeEvaluation else { return }

        let completion = touchIDCompletion
        endTouchIDSession()

        if success {
            completion?(.success)
        } else if let error = error as? LAError, error.code == .userCancel {
            completion?(.cancelled)
        } else {
            completion?(.failure(mapLAError(error as NSError?)))
        }
    }

    /// Tear down the current unlock: observer, pending restart and context.
    private func endTouchIDSession() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        pendingRestart?.cancel()
        pendingRestart = nil
        activeEvaluation = nil
        touchIDCompletion = nil
        focusRestarts = 0
        activeContext?.invalidate()
        activeContext = nil
        isAuthenticating = false
    }

    /// Cancel any in-progress Touch ID evaluation (called when overlay is dismissed externally).
    func cancelAuthentication() {
        let completion = touchIDCompletion
        endTouchIDSession()
        completion?(.cancelled)
    }

    /// Verify the backup password.
    func authenticateWithPassword(_ password: String) -> AuthResult {
        guard KeychainManager.shared.hasPassword() else {
            return .failure(.noPasswordSet)
        }

        if KeychainManager.shared.verifyPassword(password) {
            return .success
        } else {
            return .failure(.wrongPassword)
        }
    }

    /// Authenticate with Touch ID, falling back to macOS login password.
    /// Used for settings access gating — shows the native system dialog, not the full-screen overlay.
    func authenticateWithSystemFallback(reason: String, completion: @escaping (AuthResult) -> Void) {
        guard !isAuthenticating else {
            completion(.cancelled)
            return
        }

        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            completion(.failure(mapLAError(error)))
            return
        }

        isAuthenticating = true
        activeContext = context

        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
            DispatchQueue.main.async {
                self.isAuthenticating = false
                self.activeContext = nil

                if success {
                    completion(.success)
                } else if let error = error as? LAError, error.code == .userCancel {
                    completion(.cancelled)
                } else {
                    completion(.failure(self.mapLAError(error as NSError?)))
                }
            }
        }
    }

    /// Check if Touch ID is available on this Mac.
    var isTouchIDAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    // MARK: - Private

    private func mapLAError(_ error: NSError?) -> AuthError {
        guard let error else { return .systemError("Unknown error") }

        switch LAError.Code(rawValue: error.code) {
        case .biometryNotAvailable:
            return .biometryNotAvailable
        case .biometryNotEnrolled:
            return .biometryNotEnrolled
        case .biometryLockout:
            return .biometryLockout
        default:
            return .systemError(error.localizedDescription)
        }
    }
}
