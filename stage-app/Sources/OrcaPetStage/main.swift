import AppKit
import Darwin
import Foundation
import OrcaPetStageCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let instanceLock: SingleInstanceLock
    let lifecycle: AppLifecycleCoordinator
    let loginController: LoginController
    private var controller: StageController?
    private(set) var statusMenu: StatusMenuController?
    private var reopenObserver: NSObjectProtocol?
    private var termSignalSource: DispatchSourceSignal?
    private var intSignalSource: DispatchSourceSignal?

    /// Settings window presentation hooks connected by `StageController`.
    var settingsPresenter: ((SettingsTab, HarnessID?) -> Void)?
    var settingsHider: (() -> Void)?

    init(instanceLock: SingleInstanceLock) {
        self.instanceLock = instanceLock
        self.loginController = LoginController(observeAppActivation: true)
        var weakSelfRef: (() -> AppDelegate?) = { nil }
        self.lifecycle = AppLifecycleCoordinator(
            onShowSettings: { tab, focusHarness in
                weakSelfRef()?.settingsPresenter?(tab, focusHarness)
            },
            onHideSettings: {
                weakSelfRef()?.settingsHider?()
            },
            onActivateApp: {
                NSApp.activate(ignoringOtherApps: true)
            }
        )
        super.init()
        weakSelfRef = { [weak self] in self }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        registerReopenNotificationObserver()
        installTerminationSignalHandlers()

        let ctrl = StageController()
        ctrl.start()
        self.controller = ctrl

        let menuController = StatusMenuController()
        menuController.onAction = { [weak self] action in
            self?.handleFallbackAction(action)
        }
        menuController.install()
        self.statusMenu = menuController
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        lifecycle.handleReopen(hasVisibleWindows: flag, isInteractiveReopen: false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        lifecycle.shouldTerminateAfterLastWindowClosed()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if lifecycle.handleOpenURL(url) {
                break
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = reopenObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            reopenObserver = nil
        }
        termSignalSource?.cancel()
        termSignalSource = nil
        intSignalSource?.cancel()
        intSignalSource = nil

        // Never call loginController.setEnabled(...) or register on exit so quitting never respawns the app.
        lifecycle.prepareForQuit()
        loginController.prepareForQuit()
        statusMenu?.uninstall()
        statusMenu = nil
        controller?.stop()
        controller = nil
        instanceLock.release()
    }

    func requestQuit() {
        lifecycle.prepareForQuit()
        NSApp.terminate(nil)
    }

    /// Fallback action handler used before `StageController` attaches full routing.
    private func handleFallbackAction(_ action: StageAction) {
        switch action {
        case .openSettings(let tab, let focusHarness):
            lifecycle.handleOpenSettings(tab: tab, focusHarness: focusHarness)
        case .connectHarness(let harness):
            lifecycle.handleOpenSettings(tab: .pets, focusHarness: harness)
        case .quit:
            requestQuit()
        default:
            // Config persistence, pause/resume, recall, and live host focus verification live in StageController.
            break
        }
    }

    private func registerReopenNotificationObserver() {
        let name = Notification.Name(
            AppReopenSignal.notificationName(bundleIdentifier: Bundle.main.bundleIdentifier)
        )
        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isExplicit = (notification.userInfo?[AppReopenSignal.explicitUserInfoKey] as? Bool) ?? false
            let tab = (notification.userInfo?[AppReopenSignal.tabUserInfoKey] as? String)
                .flatMap { SettingsTab(rawValue: $0) }
            self?.lifecycle.handleSecondInstanceNotification(isExplicit: isExplicit, tab: tab)
        }
    }

    private func installTerminationSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.requestQuit()
        }
        termSource.resume()
        self.termSignalSource = termSource

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.requestQuit()
        }
        intSource.resume()
        self.intSignalSource = intSource
    }
}

// Acquire the single-instance flock before touching AppKit status bar items, StageController, or HTTP ports.
let instanceLock = SingleInstanceLock()
switch instanceLock.acquire() {
case .acquired:
    break
case .alreadyRunning:
    let intent = AppReopenSignal.resolveReopenIntent()
    guard intent.shouldSignalRunningInstance else {
        Darwin.exit(EXIT_SUCCESS)
    }
    var userInfo: [AnyHashable: Any] = [
        AppReopenSignal.explicitUserInfoKey: intent.isExplicit
    ]
    if let tab = intent.tab {
        userInfo[AppReopenSignal.tabUserInfoKey] = tab.rawValue
    }
    let name = Notification.Name(
        AppReopenSignal.notificationName(bundleIdentifier: Bundle.main.bundleIdentifier)
    )
    DistributedNotificationCenter.default().postNotificationName(
        name,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
    Darwin.exit(EXIT_SUCCESS)
case .failed(let errnoCode):
    fputs("[OrcaPetStage] Failed to acquire single-instance lock (errno \(errnoCode))\n", stderr)
    Darwin.exit(EXIT_FAILURE)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(instanceLock: instanceLock)
app.delegate = delegate
app.run()
