import AppKit
import Foundation
import OrcaPetStageCore
import ServiceManagement

/// Production `SMAppService.mainApp` adapter (macOS 13+).
/// Never invoked automatically during launch, quit, or unit tests.
final class SystemLoginItemService: LoginServiceProviding {
    private let service: SMAppService

    init(service: SMAppService = .mainApp) {
        self.service = service
    }

    var currentStatus: LoginItemStatus {
        switch service.status {
        case .notRegistered:
            return .notRegistered
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .unknown
        }
    }

    func register() throws {
        try service.register()
    }

    func unregister() throws {
        try service.unregister()
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Main-thread Launch-at-Login controller backed by `SMAppService.mainApp` (or an injectable fake for tests).
///
/// Design invariants:
/// - Reads live OS status on demand and when the app becomes active; never fakes enabled state in local storage.
/// - Surfaces `.requiresApproval` and `.notFound` truthfully with System Settings handoff when needed.
/// - Never calls `register()` or `unregister()` on launch or quit (quit never respawns the app).
final class LoginController {
    var onChange: ((LoginItemSnapshot) -> Void)? {
        get { core.onChange }
        set { core.onChange = newValue }
    }

    private let core: LoginControllerCore
    private var becomeActiveObserver: NSObjectProtocol?

    init(
        service: LoginServiceProviding = SystemLoginItemService(),
        isAppBundle: Bool = Bundle.main.bundleURL.pathExtension.lowercased() == "app",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        observeAppActivation: Bool = true,
        assertMainThread: @escaping () -> Void = {
            dispatchPrecondition(condition: .onQueue(.main))
        }
    ) {
        self.core = LoginControllerCore(
            service: service,
            isAppBundle: isAppBundle,
            isManagedByLaunchAgent: LoginItemEnvironment.isManagedByLaunchAgent(environment: environment),
            assertMainThread: assertMainThread
        )

        if observeAppActivation {
            self.becomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                _ = self?.refresh()
            }
        }
    }

    deinit {
        if let observer = becomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            becomeActiveObserver = nil
        }
    }

    var snapshot: LoginItemSnapshot {
        core.snapshot
    }

    @discardableResult
    func refresh() -> LoginItemSnapshot {
        core.refresh()
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> LoginItemChangeResult {
        core.setEnabled(enabled)
    }

    func openSystemSettingsLoginItems() {
        core.openSystemSettingsLoginItems()
    }

    /// Explicit no-op on app termination so quitting never re-registers or respawns the process.
    func prepareForQuit() {
        core.prepareForQuit()
    }
}
