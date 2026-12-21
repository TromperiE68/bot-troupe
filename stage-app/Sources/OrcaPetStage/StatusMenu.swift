import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

/// Abstraction over `NSStatusItem` so `StatusMenuController` can be exercised off-screen without touching the real macOS menu bar.
protocol StatusItemPresenting: AnyObject {
    var image: NSImage? { get set }
    var toolTip: String? { get set }
    var accessibilityLabelText: String? { get set }
    var accessibilityValueText: String? { get set }
    var buttonAlpha: CGFloat { get set }
    var menu: NSMenu? { get set }
    var isInstalled: Bool { get }
    func remove()
}

/// Production AppKit status-item owner that strongly retains `NSStatusItem` for the controller's lifetime.
final class SystemStatusItemHost: StatusItemPresenting {
    private let statusBar: NSStatusBar
    private var statusItem: NSStatusItem?

    init(statusBar: NSStatusBar = .system) {
        self.statusBar = statusBar
        let item = statusBar.statusItem(withLength: NSStatusItem.squareLength)
        item.isVisible = true
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.setAccessibilityRole(.menuButton)
        }
        self.statusItem = item
    }

    var isInstalled: Bool {
        statusItem != nil
    }

    var image: NSImage? {
        get { statusItem?.button?.image }
        set {
            statusItem?.button?.image = newValue
            if let img = newValue {
                statusItem?.button?.imagePosition = .imageOnly
                if let desc = img.accessibilityDescription {
                    statusItem?.button?.setAccessibilityLabel(desc)
                }
            }
        }
    }

    var toolTip: String? {
        get { statusItem?.button?.toolTip }
        set { statusItem?.button?.toolTip = newValue }
    }

    var accessibilityLabelText: String? {
        get { statusItem?.button?.accessibilityLabel() }
        set {
            statusItem?.button?.setAccessibilityLabel(newValue)
            if let newValue {
                statusItem?.button?.image?.accessibilityDescription = newValue
            }
        }
    }

    var accessibilityValueText: String? {
        get { statusItem?.button?.accessibilityValue() as? String }
        set { statusItem?.button?.setAccessibilityValue(newValue) }
    }

    var buttonAlpha: CGFloat {
        get { statusItem?.button?.alphaValue ?? 1.0 }
        set { statusItem?.button?.alphaValue = min(max(newValue, 0.2), 1.0) }
    }

    var menu: NSMenu? {
        get { statusItem?.menu }
        set { statusItem?.menu = newValue }
    }

    func remove() {
        guard let item = statusItem else { return }
        item.menu = nil
        statusBar.removeStatusItem(item)
        statusItem = nil
    }

    deinit {
        remove()
    }
}

/// Main-thread AppKit controller for the persistent menu bar avatar and unified pet right-click context menu.
///
/// Architectural guarantees:
/// - Strongly retains its `StatusItemPresenting` (`NSStatusItem`) and root `NSMenu` until `uninstall()` / `deinit`.
/// - Emits typed `StageAction` values strictly through `onAction`; never writes `config.json` or guesses host apps.
/// - Reuses `UnifiedMenuModel` verbatim for both the status-bar menu and pet right-click context menus.
final class StatusMenuController: NSObject, NSMenuDelegate {
    /// Invoked on the main thread when the user selects any menu item.
    /// Callers (StageController) are responsible for persisting changes and live-verifying host focus.
    var onAction: ((StageAction) -> Void)?

    /// Optional custom icon generator for tests or live avatar overrides (defaults to `StatusMenuIconRenderer`).
    var customIconCGImageProvider: ((StatusMenuIconState, Bool) -> CGImage?)?

    private var statusItemHost: StatusItemPresenting?
    private let statusItemHostFactory: () -> StatusItemPresenting
    private let isDarkModeProvider: () -> Bool
    private let assertMainThread: () -> Void
    private let rootMenu: NSMenu

    private var statusActionsByTag: [Int: StageAction] = [:]
    private var contextActionsByTag: [Int: StageAction] = [:]
    private(set) var currentSnapshot: Snapshot?
    private(set) var currentOptions: MenuBuildOptions = .default
    private(set) var lastSummary: StatusItemSummary?
    private(set) var lastStatusMenuEntries: [UnifiedMenuEntry] = []
    private(set) var lastContextMenuEntries: [UnifiedMenuEntry] = []
    private(set) var isInstalled: Bool = false

    private var appearanceObservation: NSKeyValueObservation?

    init(
        statusItemHostFactory: @escaping () -> StatusItemPresenting = { SystemStatusItemHost() },
        isDarkModeProvider: @escaping () -> Bool = { PixelBubbleRenderer.isSystemDarkMode() },
        assertMainThread: @escaping () -> Void = {
            dispatchPrecondition(condition: .onQueue(.main))
        }
    ) {
        self.statusItemHostFactory = statusItemHostFactory
        self.isDarkModeProvider = isDarkModeProvider
        self.assertMainThread = assertMainThread
        self.rootMenu = NSMenu(title: "AI Pet Stage")
        super.init()
        self.rootMenu.autoenablesItems = false
        self.rootMenu.delegate = self
    }

    convenience init(
        statusItemHost: StatusItemPresenting,
        isDarkModeProvider: @escaping () -> Bool = { false },
        assertMainThread: @escaping () -> Void = {
            dispatchPrecondition(condition: .onQueue(.main))
        }
    ) {
        self.init(
            statusItemHostFactory: { statusItemHost },
            isDarkModeProvider: isDarkModeProvider,
            assertMainThread: assertMainThread
        )
    }

    deinit {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        rootMenu.delegate = nil
        statusItemHost?.remove()
        statusItemHost = nil
    }

    func install(initialSnapshot: Snapshot? = nil, options: MenuBuildOptions = .default) {
        assertMainThread()
        guard !isInstalled else {
            if let initialSnapshot {
                update(snapshot: initialSnapshot, options: options)
            }
            return
        }
        let host = statusItemHostFactory()
        host.menu = rootMenu
        self.statusItemHost = host
        self.isInstalled = host.isInstalled

        if let app = NSApp {
            appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    self?.refreshIconAndAccessibility()
                }
            }
        }

        if let initialSnapshot {
            update(snapshot: initialSnapshot, options: options)
        } else {
            let empty = Snapshot(
                generatedAtMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
                runtimeState: .running,
                visible: false,
                visibilityReason: "starting",
                language: StageLanguage.systemPreferred(),
                harnesses: [],
                diagnostics: DiagnosticsSummary(
                    tokenHealth: .missing,
                    uptimeSec: 0.0,
                    configPathDisplay: "~/.config/orca-pet-stage/config.json",
                    petAssetsCount: 0,
                    usingProceduralFallback: true
                )
            )
            update(snapshot: empty, options: options)
        }
    }

    func uninstall() {
        assertMainThread()
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        rootMenu.delegate = nil
        rootMenu.removeAllItems()
        statusActionsByTag.removeAll()
        contextActionsByTag.removeAll()
        statusItemHost?.remove()
        statusItemHost = nil
        isInstalled = false
    }

    /// Refreshes status icon, asking amber/exclamation indicator, accessibility description, and menu model.
    func update(snapshot: Snapshot, options: MenuBuildOptions = .default) {
        assertMainThread()
        self.currentSnapshot = snapshot
        self.currentOptions = options
        refreshIconAndAccessibility()
        rebuildStatusMenu()
    }

    /// Re-renders only the menu bar icon and accessibility metadata from the latest snapshot (e.g. appearance change).
    func refreshIconAndAccessibility() {
        assertMainThread()
        guard let snapshot = currentSnapshot else { return }
        let summary = UnifiedMenuModel.buildStatusItemSummary(snapshot: snapshot, nowMs: currentOptions.nowMs)
        self.lastSummary = summary

        let isDark = isDarkModeProvider()
        let cgIcon = customIconCGImageProvider?(summary.iconState, isDark)
            ?? StatusMenuIconRenderer.renderCGImage(state: summary.iconState, isDark: isDark)

        let image = Self.makeNSImage(
            cgImage: cgIcon,
            state: summary.iconState,
            accessibilityDescription: summary.accessibilityLabel
        )
        statusItemHost?.image = image
        statusItemHost?.toolTip = summary.toolTip
        statusItemHost?.accessibilityLabelText = summary.accessibilityLabel
        statusItemHost?.accessibilityValueText = summary.accessibilityValue
        statusItemHost?.buttonAlpha = summary.isPaused ? 0.68 : 1.0
    }

    /// Returns the live status bar `NSMenu` (retained strongly by this controller).
    var statusMenu: NSMenu {
        rootMenu
    }

    /// Builds a pet right-click context menu reusing the exact same `UnifiedMenuModel` and `NSMenu` materializer.
    /// Action tags are stored on this controller until the next `buildContextMenu` call so weak `NSMenuItem.target`
    /// remains valid through macOS menu-close action delivery.
    func buildContextMenu(
        for target: PetTarget,
        snapshot: Snapshot? = nil,
        options: MenuBuildOptions? = nil
    ) -> NSMenu {
        assertMainThread()
        let activeSnapshot = snapshot ?? currentSnapshot ?? Snapshot(
            generatedAtMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
            runtimeState: .running,
            visible: true,
            visibilityReason: "active",
            language: StageLanguage.systemPreferred(),
            harnesses: [],
            diagnostics: DiagnosticsSummary(
                tokenHealth: .missing,
                uptimeSec: 0.0,
                configPathDisplay: "~/.config/orca-pet-stage/config.json",
                petAssetsCount: 0,
                usingProceduralFallback: true
            )
        )
        let activeOptions = options ?? currentOptions
        let entries = UnifiedMenuModel.buildMenu(
            snapshot: activeSnapshot,
            presentation: .contextMenu(target: target),
            options: activeOptions
        )
        self.lastContextMenuEntries = entries

        let menu = NSMenu(title: target.identifier)
        menu.autoenablesItems = false
        contextActionsByTag.removeAll()
        var nextTag = 10_000
        populate(
            menu: menu,
            entries: entries,
            actionMap: &contextActionsByTag,
            nextTag: &nextTag,
            selector: #selector(handleContextMenuItem(_:))
        )
        return menu
    }

    /// Programmatically triggers a previously built status-bar menu item by tag (useful for tests & automation).
    @discardableResult
    func triggerStatusMenuAction(tag: Int) -> Bool {
        assertMainThread()
        guard let action = statusActionsByTag[tag] else { return false }
        onAction?(action)
        return true
    }

    /// Programmatically triggers a previously built context menu item by tag (useful for tests & automation).
    @discardableResult
    func triggerContextMenuAction(tag: Int) -> Bool {
        assertMainThread()
        guard let action = contextActionsByTag[tag] else { return false }
        onAction?(action)
        return true
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        assertMainThread()
        if menu === rootMenu {
            refreshIconAndAccessibility()
            rebuildStatusMenu()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        assertMainThread()
        if menu === rootMenu {
            refreshIconAndAccessibility()
            rebuildStatusMenu()
        }
    }

    // MARK: - Materialization

    static func makeNSImage(
        cgImage: CGImage?,
        state: StatusMenuIconState,
        sizePt: CGFloat = StatusMenuIconRenderer.defaultPointSize,
        accessibilityDescription: String? = nil
    ) -> NSImage? {
        guard let cgImage else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: sizePt, height: sizePt))
        // Asking state renders an amber pixel avatar + exclamation badge, so template tinting MUST be disabled.
        image.isTemplate = (state != .asking)
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private func rebuildStatusMenu() {
        guard let snapshot = currentSnapshot else { return }
        // Rebuild using live wall clock when caller did not pin `nowMs` so pause countdowns stay fresh.
        var effectiveOptions = currentOptions
        if effectiveOptions.nowMs == nil {
            effectiveOptions.nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        }
        let entries = UnifiedMenuModel.buildMenu(
            snapshot: snapshot,
            presentation: .statusBar,
            options: effectiveOptions
        )
        self.lastStatusMenuEntries = entries

        rootMenu.removeAllItems()
        statusActionsByTag.removeAll()
        var nextTag = 1
        populate(
            menu: rootMenu,
            entries: entries,
            actionMap: &statusActionsByTag,
            nextTag: &nextTag,
            selector: #selector(handleStatusMenuItem(_:))
        )
    }

    private func populate(
        menu: NSMenu,
        entries: [UnifiedMenuEntry],
        actionMap: inout [Int: StageAction],
        nextTag: inout Int,
        selector: Selector
    ) {
        for entry in entries {
            switch entry {
            case .separator:
                if let last = menu.items.last, last.isSeparatorItem {
                    continue
                }
                menu.addItem(.separator())

            case .header(_, let title, let subtitle, let urgency, let isEnabled):
                let display = subtitle.flatMap { $0.isEmpty ? nil : "\(title) — \($0)" } ?? title
                let item = NSMenuItem(title: display, action: nil, keyEquivalent: "")
                item.isEnabled = isEnabled
                if urgency == .asking {
                    item.attributedTitle = NSAttributedString(
                        string: display,
                        attributes: [
                            .font: NSFont.menuFont(ofSize: 0),
                            .foregroundColor: NSColor.systemOrange
                        ]
                    )
                }
                item.setAccessibilityLabel(display)
                menu.addItem(item)

            case .action(_, let title, let action, let shortcut, let isEnabled, let isChecked, let urgency, let accessibilityDescription):
                let item = NSMenuItem(
                    title: title,
                    action: isEnabled ? selector : nil,
                    keyEquivalent: shortcut?.key ?? ""
                )
                if let shortcut, shortcut.command {
                    item.keyEquivalentModifierMask = [.command]
                } else {
                    item.keyEquivalentModifierMask = []
                }
                item.target = isEnabled ? self : nil
                item.isEnabled = isEnabled
                item.state = isChecked ? .on : .off
                item.tag = nextTag
                actionMap[nextTag] = action
                nextTag += 1

                if urgency == .asking && isEnabled {
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [
                            .font: NSFont.menuFont(ofSize: 0),
                            .foregroundColor: NSColor.systemOrange
                        ]
                    )
                }
                if let accessibilityDescription {
                    item.setAccessibilityLabel(accessibilityDescription)
                    item.toolTip = accessibilityDescription
                }
                menu.addItem(item)

            case .submenu(_, let title, let urgency, let badgeText, let accessibilityDescription, let children):
                let displayTitle = badgeText.flatMap { $0.isEmpty ? nil : "\(title)  \($0)" } ?? title
                let item = NSMenuItem(title: displayTitle, action: nil, keyEquivalent: "")
                item.isEnabled = !children.isEmpty
                if urgency == .asking {
                    item.attributedTitle = NSAttributedString(
                        string: displayTitle,
                        attributes: [
                            .font: NSFont.menuFont(ofSize: 0),
                            .foregroundColor: NSColor.systemOrange
                        ]
                    )
                }
                if let accessibilityDescription {
                    item.setAccessibilityLabel(accessibilityDescription)
                }
                let sub = NSMenu(title: title)
                sub.autoenablesItems = false
                populate(
                    menu: sub,
                    entries: children,
                    actionMap: &actionMap,
                    nextTag: &nextTag,
                    selector: selector
                )
                item.submenu = sub
                menu.addItem(item)
            }
        }
        // Trim trailing separator if any.
        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(last)
        }
    }

    @objc private func handleStatusMenuItem(_ sender: NSMenuItem) {
        assertMainThread()
        guard let action = statusActionsByTag[sender.tag] else { return }
        onAction?(action)
    }

    @objc private func handleContextMenuItem(_ sender: NSMenuItem) {
        assertMainThread()
        guard let action = contextActionsByTag[sender.tag] else { return }
        onAction?(action)
    }
}
