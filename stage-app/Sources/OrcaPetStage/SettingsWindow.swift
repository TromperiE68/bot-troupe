import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore
import SwiftUI

// MARK: - Single-Window AppKit Host Controller

@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public nonisolated static let defaultWindowSize = CGSize(width: 760, height: 620)
    public nonisolated static let minWindowSize = CGSize(width: 480, height: 420)

    public let model: SettingsModel
    /// Optional hook invoked from `windowShouldClose(_:)` so the app lifecycle can stay synchronized.
    public var onShouldClose: (() -> Bool)?
    private let presenceUIState = PresenceUIState()
    private let hostingController: NSHostingController<SettingsRootView>
    private var keyMonitor: Any?

    public init(model: SettingsModel) {
        self.model = model
        let rootView = SettingsRootView(model: model, presenceUIState: presenceUIState)
        let hosting = NSHostingController(rootView: rootView)
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = [.minSize]
        }
        self.hostingController = hosting

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultWindowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hosting
        window.title = SettingsStrings.windowTitle(model.state.language)
        window.minSize = NSSize(width: Self.minWindowSize.width, height: Self.minWindowSize.height)
        window.setContentSize(Self.defaultWindowSize)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    /// Shows and focuses the single settings window on the requested tab (never spawns duplicate windows).
    public func show(tab: SettingsTab = .pets, focusHarness: HarnessID? = nil) {
        model.openWindowState(tab: tab, focusHarness: focusHarness)
        if let window {
            window.title = SettingsStrings.windowTitle(model.state.language)
            if !window.isVisible {
                window.center()
            }
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        installKeyboardShortcutsIfNeeded()
    }

    public func hide() {
        model.setWindowVisible(false)
        cancelActiveSkinPreviewIfNeeded()
        removeKeyboardShortcutsMonitor()
        window?.orderOut(nil)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        let decision = SettingsWindowClosePolicy.evaluate(
            windowIsVisible: { sender.isVisible },
            onShouldClose: onShouldClose
        )
        if decision.shouldRemoveKeyMonitor {
            model.setWindowVisible(false)
            cancelActiveSkinPreviewIfNeeded()
            removeKeyboardShortcutsMonitor()
        }
        return decision.shouldClose
    }

    public func windowWillClose(_ notification: Notification) {
        model.setWindowVisible(false)
        cancelActiveSkinPreviewIfNeeded()
        removeKeyboardShortcutsMonitor()
    }

    private func cancelActiveSkinPreviewIfNeeded() {
        presenceUIState.activePopoverEntityId = nil
        if model.state.skinPicker != nil {
            model.dispatch(.cancelSkinPicker)
        }
    }

    private func removeKeyboardShortcutsMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func installKeyboardShortcutsIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window,
                  window.isKeyWindow || window.attachedSheet?.isKeyWindow == true else {
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "1":
                    self.model.dispatch(.selectTab(.pets))
                    return nil
                case "2":
                    self.model.dispatch(.selectTab(.behavior))
                    return nil
                case "3":
                    self.model.dispatch(.selectTab(.advanced))
                    return nil
                case "w":
                    window.performClose(nil)
                    return nil
                default:
                    break
                }
            }
            if event.keyCode == 53 { // Escape
                if self.presenceUIState.activePopoverEntityId != nil {
                    self.presenceUIState.activePopoverEntityId = nil
                    return nil
                }
                if self.model.state.integrationPreview != nil {
                    self.model.dispatch(.cancelIntegrationPreview)
                    return nil
                }
                if self.model.state.skinPicker != nil {
                    self.model.dispatch(.cancelSkinPicker)
                    return nil
                }
                if self.model.state.confirmationDialog != nil {
                    self.model.dispatch(.cancelConfirmationDialog)
                    return nil
                }
            }
            return event
        }
    }
}

// MARK: - Offscreen Preview Renderer (No Window Shown, No Focus Stolen)

@MainActor
public enum SettingsOffscreenRenderer {
    public static func renderImage(
        model: SettingsModel,
        tab: SettingsTab,
        appearance: NSAppearance.Name = .aqua,
        size: CGSize = SettingsWindowController.defaultWindowSize
    ) -> CGImage? {
        let originalTab = model.state.selectedTab
        if originalTab != tab {
            model.dispatch(.selectTab(tab))
        }
        defer {
            if originalTab != tab {
                model.dispatch(.selectTab(originalTab))
            }
        }

        let scheme: ColorScheme = (appearance == .darkAqua) ? .dark : .light
        let rootView = SettingsRootView(model: model, presenceUIState: PresenceUIState())
            .environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.layoutSubtreeIfNeeded()

        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            return nil
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        return rep.cgImage
    }

    public static func renderPNG(
        model: SettingsModel,
        tab: SettingsTab,
        appearance: NSAppearance.Name = .aqua,
        size: CGSize = SettingsWindowController.defaultWindowSize
    ) -> Data? {
        guard let cgImage = renderImage(model: model, tab: tab, appearance: appearance, size: size) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    public static func renderSkinPickerImage(
        model: SettingsModel,
        session: SkinPickerSession,
        appearance: NSAppearance.Name = .aqua,
        size: CGSize = CGSize(width: 520, height: 460)
    ) -> CGImage? {
        let scheme: ColorScheme = (appearance == .darkAqua) ? .dark : .light
        let sheetView = SkinPickerSheet(model: model, session: session)
            .environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))

        let hostingView = NSHostingView(rootView: sheetView)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.layoutSubtreeIfNeeded()

        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            return nil
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        return rep.cgImage
    }

    public static func renderSkinPickerPNG(
        model: SettingsModel,
        session: SkinPickerSession,
        appearance: NSAppearance.Name = .aqua,
        size: CGSize = CGSize(width: 520, height: 460)
    ) -> Data? {
        guard let cgImage = renderSkinPickerImage(model: model, session: session, appearance: appearance, size: size) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    public static func renderBotPresencePopoverPNG(
        model: SettingsModel,
        entityId: String,
        displayName: String,
        appearance: NSAppearance.Name = .aqua,
        size: CGSize = CGSize(width: 320, height: 270)
    ) -> Data? {
        let scheme: ColorScheme = (appearance == .darkAqua) ? .dark : .light
        let popoverView = BotPresencePopover(
            model: model,
            uiState: PresenceUIState(),
            entityId: entityId,
            displayName: displayName,
            onDismiss: {}
        )
        .environment(\.colorScheme, scheme)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))

        let hostingView = NSHostingView(rootView: popoverView)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.layoutSubtreeIfNeeded()

        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            return nil
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        guard let cgImage = rep.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }
}

// MARK: - Semantic High-Contrast Palette Helpers

private enum SettingsPalette {
    static let secondaryText = Color.primary.opacity(0.72)
    static let headerDivider = Color(nsColor: .separatorColor).opacity(0.95)
    static let cardBorder = Color(nsColor: .separatorColor).opacity(0.72)
    static let headerBackground = Color(nsColor: .controlBackgroundColor)
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let cardBackground = Color(nsColor: .controlBackgroundColor)
}

private enum SettingsControlMetrics {
    static let rowActionMinWidth: CGFloat = 64
    static let cardActionMinWidth: CGFloat = 56
}

private extension View {
    func settingsPrimaryButton(minWidth: CGFloat? = nil) -> some View {
        self
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .frame(minWidth: minWidth)
            .fixedSize()
    }

    func settingsSecondaryButton(minWidth: CGFloat? = nil) -> some View {
        self
            .buttonStyle(.bordered)
            .controlSize(.small)
            .frame(minWidth: minWidth)
            .fixedSize()
    }

    func settingsDestructiveButton(minWidth: CGFloat? = nil) -> some View {
        self
            .buttonStyle(.bordered)
            .tint(.red)
            .controlSize(.small)
            .frame(minWidth: minWidth)
            .fixedSize()
    }
}

// MARK: - Root SwiftUI View

@MainActor
final class PresenceUIState: ObservableObject {
    @Published var activePopoverEntityId: String? = nil
    @Published var lingerDraftByKey: [String: String] = [:]
}

struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState

    var body: some View {
        let lang = model.state.language
        GeometryReader { proxy in
            let contentWidth = max(320, proxy.size.width)
            VStack(spacing: 0) {
                tabHeader(lang: lang)

                Rectangle()
                    .fill(SettingsPalette.headerDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.state.isPausedOrDisabled {
                            pausedBanner(lang: lang)
                        }
                        if !model.state.persistentErrors.isEmpty {
                            persistentErrorsSection(lang: lang)
                        }

                        switch model.state.selectedTab {
                        case .pets:
                            PetsTabView(model: model, presenceUIState: presenceUIState, availableWidth: contentWidth - 32)
                        case .behavior:
                            BehaviorTabView(model: model, presenceUIState: presenceUIState, availableWidth: contentWidth - 32)
                        case .advanced:
                            AdvancedTabView(model: model)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(SettingsPalette.windowBackground)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(
            minWidth: SettingsWindowController.minWindowSize.width,
            minHeight: SettingsWindowController.minWindowSize.height
        )
        .sheet(
            isPresented: Binding(
                get: { model.state.integrationPreview != nil },
                set: { presented in
                    if !presented { model.dispatch(.cancelIntegrationPreview) }
                }
            )
        ) {
            if let preview = model.state.integrationPreview {
                IntegrationPreviewSheet(model: model, preview: preview)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { model.state.skinPicker != nil },
                set: { presented in
                    if !presented, model.state.skinPicker != nil {
                        model.dispatch(.cancelSkinPicker)
                    }
                }
            )
        ) {
            if let session = model.state.skinPicker {
                SkinPickerSheet(model: model, session: session)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { model.state.confirmationDialog != nil },
                set: { presented in
                    if !presented { model.dispatch(.cancelConfirmationDialog) }
                }
            )
        ) {
            if let dialog = model.state.confirmationDialog {
                ConfirmationSheet(model: model, dialog: dialog)
            }
        }
    }

    private func tabHeader(lang: StageLanguage) -> some View {
        HStack {
            Spacer()
            Picker(
                SettingsStrings.windowTitle(lang),
                selection: Binding(
                    get: { model.state.selectedTab },
                    set: { model.dispatch(.selectTab($0)) }
                )
            ) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    Text(SettingsStrings.tabTitle(tab, lang: lang)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(SettingsStrings.windowTitle(lang))
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(SettingsPalette.headerBackground)
    }

    private func pausedBanner(lang: StageLanguage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle.fill")
                .foregroundColor(.orange)
                .accessibilityHidden(true)
            Text(SettingsStrings.pausedBanner(lang))
                .font(.callout)
                .foregroundColor(.primary)
            Spacer()
            Button(SettingsStrings.resume(lang)) {
                model.dispatch(.resumeStage)
            }
            .settingsSecondaryButton(minWidth: SettingsControlMetrics.cardActionMinWidth)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .combine)
    }

    private func persistentErrorsSection(lang: StageLanguage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.state.persistentErrors) { banner in
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .accessibilityHidden(true)
                    Text(banner.message)
                        .font(.callout)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let action = banner.recoveryAction {
                        recoveryButton(action, lang: lang)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.red.opacity(0.38), lineWidth: 1)
                        )
                )
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(SettingsStrings.errorLabel(lang)): \(banner.message)")
            }
        }
    }

    @ViewBuilder
    private func recoveryButton(_ action: SettingsErrorBanner.RecoveryAction, lang: StageLanguage) -> some View {
        switch action {
        case .openConfig:
            Button(SettingsStrings.openConfig(lang)) {
                model.dispatch(.openConfigFile)
            }
            .settingsSecondaryButton()
        case .copyDiagnostics:
            Button(SettingsStrings.copyDiagnostics(lang)) {
                model.dispatch(.copyDiagnostics)
            }
            .settingsSecondaryButton()
        case .recheckIntegration(let harness):
            Button(SettingsStrings.recheck(lang)) {
                model.dispatch(.requestIntegrationPreview(harness: harness, operation: .install))
            }
            .settingsSecondaryButton()
        case .retryLoginItem:
            Button(SettingsStrings.recheck(lang)) {
                model.refresh()
            }
            .settingsSecondaryButton()
        case .reviewPendingTTS:
            Button(SettingsStrings.ttsConfirmTitle(lang)) {
                model.dispatch(.selectTab(.behavior))
            }
            .settingsSecondaryButton()
        }
    }
}

// MARK: - Tab 1: Pets (Orca Full Bot Roster First, Other Tools Below)

private struct PetsTabView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let availableWidth: CGFloat

    private var useTwoColumns: Bool {
        availableWidth >= 560
    }

    var body: some View {
        let lang = model.state.language
        let cards = model.state.harnessCards
        let firstDetectedUnconnected = cards.first { $0.detected && $0.connection.state == .notConnected }
        let onboardingHasPrimary = model.state.showOnboardingBanner && (firstDetectedUnconnected != nil)
        let prominentCardHarness: HarnessID? = onboardingHasPrimary ? nil : firstDetectedUnconnected?.harness

        VStack(alignment: .leading, spacing: 12) {
            if model.state.showOnboardingBanner {
                onboardingCard(lang: lang, suggestedTool: firstDetectedUnconnected)
            } else if model.state.onboardingCompletedJustNow {
                completedBanner(lang: lang)
            }

            if let orca = model.state.orcaCard {
                OrcaRosterCard(model: model, presenceUIState: presenceUIState, orca: orca, isCompactWidth: !useTwoColumns)
            }

            if model.state.orcaCard != nil {
                Text(SettingsStrings.otherToolsSectionTitle(lang))
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(SettingsPalette.secondaryText)
                    .padding(.top, 2)
                    .accessibilityAddTraits(.isHeader)
            }

            if useTwoColumns {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 10) {
                    ForEach(0..<((cards.count + 1) / 2), id: \.self) { rowIndex in
                        let leftIdx = rowIndex * 2
                        let rightIdx = leftIdx + 1
                        GridRow {
                            HarnessToolCard(
                                model: model,
                                presenceUIState: presenceUIState,
                                card: cards[leftIdx],
                                isProminentAction: cards[leftIdx].harness == prominentCardHarness
                            )
                            if rightIdx < cards.count {
                                HarnessToolCard(
                                    model: model,
                                    presenceUIState: presenceUIState,
                                    card: cards[rightIdx],
                                    isProminentAction: cards[rightIdx].harness == prominentCardHarness
                                )
                            } else {
                                Color.clear
                                    .frame(maxWidth: .infinity, minHeight: 1)
                                    .gridCellUnsizedAxes(.vertical)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(cards) { card in
                        HarnessToolCard(
                            model: model,
                            presenceUIState: presenceUIState,
                            card: card,
                            isProminentAction: card.harness == prominentCardHarness
                        )
                    }
                }
            }
        }
    }

    private func onboardingCard(lang: StageLanguage, suggestedTool: HarnessCardViewState?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundColor(.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(SettingsStrings.onboardingTitle(lang))
                    .font(.headline)
                Text(SettingsStrings.onboardingSubtitle(lang))
                    .font(.caption)
                    .foregroundColor(SettingsPalette.secondaryText)
            }
            Spacer()
            if let suggestedTool {
                Button(SettingsStrings.connect(lang) + " " + suggestedTool.displayName) {
                    model.dispatch(.requestIntegrationPreview(harness: suggestedTool.harness, operation: .install))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
            }
            Button(SettingsStrings.onboardingSkip(lang)) {
                model.dispatch(.dismissOnboarding)
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 1)
                )
        )
    }

    private func completedBanner(lang: StageLanguage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .accessibilityHidden(true)
            Text(SettingsStrings.onboardingCompleted(lang))
                .font(.callout)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.green.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
                )
        )
    }
}

private struct HarnessToolCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let card: HarnessCardViewState
    let isProminentAction: Bool

    private var entityId: String { card.harness.rawValue }
    private var showPresencePopover: Binding<Bool> {
        Binding(
            get: { presenceUIState.activePopoverEntityId == entityId },
            set: { presented in
                if presented {
                    presenceUIState.activePopoverEntityId = entityId
                } else if presenceUIState.activePopoverEntityId == entityId {
                    presenceUIState.activePopoverEntityId = nil
                }
            }
        )
    }
    private var hasPresenceOverride: Bool {
        PresenceSettingsFormatter.hasOverride(model: model, entityId: entityId)
    }

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                toolIconView

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(card.displayName)
                            .font(.headline)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if card.pinnedAlwaysVisible {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundColor(SettingsPalette.secondaryText)
                                .accessibilityLabel(SettingsStrings.pinAlwaysVisible(lang))
                        }
                        if hasPresenceOverride {
                            let summary = PresenceSettingsFormatter.overrideBadge(model: model, entityId: entityId, lang: lang) ?? ""
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption2)
                                .foregroundColor(.accentColor)
                                .help(summary)
                                .accessibilityLabel("\(PresenceSettingsCopy.presenceMenuTitle(lang)): \(summary)")
                        }
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        Text(card.statusText)
                            .font(.caption)
                            .foregroundColor(SettingsPalette.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
            }

            if let hint = card.cardInlineHint {
                let hintColor: Color = card.harness == .codex
                    ? (colorScheme == .dark
                        ? Color(red: 1.0, green: 0.70, blue: 0.25)
                        : Color(red: 0.60, green: 0.29, blue: 0.0))
                    : SettingsPalette.secondaryText
                Text(hint)
                    .font(.caption2)
                    .foregroundColor(hintColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                    .help(hint)
            }

            Spacer(minLength: 10)

            HStack(alignment: .center, spacing: 8) {
                primaryButton

                Spacer(minLength: 2)
                if card.assignedPetName != card.displayName {
                    Text(card.assignedPetName)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(card.assignedPetName)
                }
                Button(SettingsStrings.skinButton(lang)) {
                    model.openSkinPicker(for: card.harness)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .accessibilityLabel("\(card.displayName) \(SettingsStrings.skinButton(lang))")
                .accessibilityValue(card.assignedPetName)

                overflowMenu(lang: lang)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsPalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(borderColor, lineWidth: isFocused ? 1.5 : 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.displayName)
    }

    private var isFocused: Bool {
        model.state.focusedHarness == card.harness
    }

    private var borderColor: Color {
        if isFocused { return .accentColor }
        if card.connection.state == .error { return Color.red.opacity(0.50) }
        return SettingsPalette.cardBorder
    }

    private var statusColor: Color {
        switch card.connection.state {
        case .connected where card.isHandshakeVerified:
            return .green
        case .pendingHandshake, .connected:
            return .orange
        case .error:
            return .red
        case .notConnected:
            return card.detected ? Color.primary.opacity(0.55) : Color.primary.opacity(0.35)
        }
    }

    @ViewBuilder
    private var toolIconView: some View {
        if let appIcon = model.nativeAppIcon(for: card.harness, pointSize: 36) {
            Image(nsImage: appIcon)
                .resizable()
                .scaledToFit()
                .frame(width: 36, height: 36)
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
        } else {
            HarnessFallbackIconTile(
                icon: HarnessAppIconCatalog.fallbackIcon(for: card.harness),
                tileSize: 32,
                containerSize: 38
            )
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        if card.connection.state == .error {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .settingsDestructiveButton(minWidth: SettingsControlMetrics.cardActionMinWidth)
        } else if isProminentAction {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .settingsPrimaryButton(minWidth: SettingsControlMetrics.cardActionMinWidth)
        } else {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .settingsSecondaryButton(minWidth: SettingsControlMetrics.cardActionMinWidth)
        }
    }

    private func overflowMenu(lang: StageLanguage) -> some View {
        Menu {
            Toggle(
                SettingsStrings.pinAlwaysVisible(lang),
                isOn: Binding(
                    get: { card.pinnedAlwaysVisible },
                    set: { model.dispatch(.setPinnedAlwaysVisible(harness: card.harness, pinned: $0)) }
                )
            )

            Button {
                presenceUIState.activePopoverEntityId = entityId
            } label: {
                if hasPresenceOverride {
                    Label(PresenceSettingsCopy.presenceMenuTitleCustom(lang), systemImage: "slider.horizontal.3")
                } else {
                    Text(PresenceSettingsCopy.presenceMenuTitle(lang))
                }
            }

            // Only show Stand-in (proxy bot) when Orca named bots exist or a proxy is already set.
            if !model.state.availableProxyBots.isEmpty || card.proxyBotId != nil {
                Menu(SettingsStrings.proxyBotMenu(lang)) {
                    Button {
                        model.dispatch(.setProxyBot(harness: card.harness, botId: nil))
                    } label: {
                        if card.proxyBotId == nil {
                            Label(SettingsStrings.proxyNone(lang), systemImage: "checkmark")
                        } else {
                            Text(SettingsStrings.proxyNone(lang))
                        }
                    }
                    if !model.state.availableProxyBots.isEmpty {
                        Divider()
                        ForEach(model.state.availableProxyBots) { bot in
                            let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: bot.id) ?? bot.id
                            let active = (card.proxyBotId == slug || card.proxyBotId == bot.id)
                            Button {
                                model.dispatch(.setProxyBot(harness: card.harness, botId: slug))
                            } label: {
                                if active {
                                    Label(bot.displayName, systemImage: "checkmark")
                                } else {
                                    Text(bot.displayName)
                                }
                            }
                        }
                    }
                }
            }

            if card.canJumpToApp {
                Button(SettingsStrings.jumpToApp(lang)) {
                    model.dispatch(.jumpToApp(harness: card.harness))
                }
            }

            if card.canUninstallHook {
                Divider()
                Button(SettingsStrings.uninstallHook(lang), role: .destructive) {
                    model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .uninstall))
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(SettingsPalette.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("\(card.displayName) more options")
        .popover(isPresented: showPresencePopover, arrowEdge: .bottom) {
            BotPresencePopover(
                model: model,
                uiState: presenceUIState,
                entityId: entityId,
                displayName: card.displayName,
                onDismiss: { presenceUIState.activePopoverEntityId = nil }
            )
        }
    }
}

private struct OrcaRosterCard: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let orca: OrcaCardViewState
    let isCompactWidth: Bool

    private static let maxUnscrolledRows = 6
    private static let rosterScrollMaxHeight: CGFloat = 296

    var body: some View {
        let lang = model.state.language
        let bots = orca.roster
        VStack(alignment: .leading, spacing: 0) {
            header(lang: lang)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Divider()

            DisclosureGroup(isExpanded: Binding(
                get: { model.state.orcaExpanded },
                set: { if $0 != model.state.orcaExpanded { model.dispatch(.toggleOrcaExpanded) } }
            )) {
                if bots.isEmpty {
                    Text(SettingsStrings.orcaNamedBotsEmpty(lang))
                        .font(.callout)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                } else if bots.count > Self.maxUnscrolledRows {
                    ScrollView(.vertical, showsIndicators: true) {
                        botList(bots: bots, lang: lang)
                    }
                    .frame(maxHeight: Self.rosterScrollMaxHeight)
                } else {
                    botList(bots: bots, lang: lang)
                }
            } label: {
                Text(lang == .zh ? "宠物（\(bots.count)）" : "Pets (\(bots.count))")
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsPalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Orca")
    }

    @ViewBuilder
    private func header(lang: StageLanguage) -> some View {
        if isCompactWidth {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    orcaIconView
                    Circle()
                        .fill(orcaStatusColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Orca")
                        .font(.headline)
                    Spacer()
                }
                HStack(spacing: 8) {
                    Text(orca.statusText)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    splitToggle(lang: lang)
                }
            }
        } else {
            HStack(spacing: 8) {
                orcaIconView
                Circle()
                    .fill(orcaStatusColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text("Orca")
                    .font(.headline)
                Text(orca.statusText)
                    .font(.caption)
                    .foregroundColor(SettingsPalette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                splitToggle(lang: lang)
            }
        }
    }

    private func splitToggle(lang: StageLanguage) -> some View {
        Toggle(
            SettingsStrings.orcaSplitBots(lang),
            isOn: Binding(
                get: { model.state.orcaSplitNamedBots },
                set: { model.dispatch(.setOrcaSplitNamedBots($0)) }
            )
        )
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .fixedSize()
    }

    private func botList(bots: [OrcaBotRosterItem], lang: StageLanguage) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(bots.enumerated()), id: \.element.id) { index, bot in
                OrcaBotRow(model: model, presenceUIState: presenceUIState, bot: bot, lang: lang)
                if index < bots.count - 1 {
                    Divider()
                        .padding(.leading, 54)
                }
            }
        }
    }

    @ViewBuilder
    private var orcaIconView: some View {
        if let appIcon = model.nativeAppIcon(for: .orca, pointSize: 22) {
            Image(nsImage: appIcon)
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
        } else {
            HarnessFallbackIconTile(
                icon: HarnessAppIconCatalog.fallbackIcon(for: .orca),
                tileSize: 19,
                containerSize: 22
            )
            .accessibilityHidden(true)
        }
    }

    private var orcaStatusColor: Color {
        switch orca.connection.state {
        case .connected where orca.connection.isHandshakeVerified:
            return .green
        case .pendingHandshake, .connected:
            return .orange
        case .error:
            return .red
        case .notConnected:
            if orca.activeSessionCount > 0 { return .green }
            return orca.detected ? Color.primary.opacity(0.55) : Color.primary.opacity(0.35)
        }
    }
}

private struct OrcaBotRow: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let bot: OrcaBotRosterItem
    let lang: StageLanguage

    private var showPresencePopover: Binding<Bool> {
        Binding(
            get: { presenceUIState.activePopoverEntityId == bot.entityId },
            set: { presented in
                if presented {
                    presenceUIState.activePopoverEntityId = bot.entityId
                } else if presenceUIState.activePopoverEntityId == bot.entityId {
                    presenceUIState.activePopoverEntityId = nil
                }
            }
        )
    }

    private var overrideSummary: String? {
        PresenceSettingsFormatter.overrideBadge(model: model, entityId: bot.entityId, lang: lang)
    }

    var body: some View {
        let skinName = SettingsStrings.sanitizeSkinDisplayName(
            bot.assignedPetName,
            isProcedural: bot.isProcedural,
            lang: lang
        )
        let usesAuto = (bot.selectedPetPackId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let baseSkinSummary: String = {
            if bot.isSelectedPackMissing {
                return SettingsStrings.orcaBotMissingPackHint(fallbackName: skinName, lang: lang)
            }
            if usesAuto {
                return SettingsStrings.orcaBotAutoSkinLabel(resolvedName: skinName, lang: lang)
            }
            return skinName
        }()
        let subtitle = overrideSummary.map { "\(baseSkinSummary) · \($0)" } ?? baseSkinSummary

        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(SettingsPalette.windowBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    )
                if let avatar = model.botRowThumbnail(for: bot) {
                    Image(nsImage: avatar)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 26, height: 26)
                } else {
                    Circle()
                        .fill(Color(hexString: bot.accentColorHex) ?? Color.accentColor)
                        .frame(width: 14, height: 14)
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(bot.displayName)
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if bot.isActive {
                        Circle()
                            .fill(bot.urgency == .asking ? Color.orange : Color.green)
                            .frame(width: 6, height: 6)
                            .help(SettingsStrings.orcaBotActiveStatus(lang))
                            .accessibilityLabel(SettingsStrings.orcaBotActiveStatus(lang))
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(bot.isSelectedPackMissing ? .orange : SettingsPalette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(subtitle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    presenceUIState.activePopoverEntityId = bot.entityId
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundColor(overrideSummary != nil ? .accentColor : SettingsPalette.secondaryText)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(PresenceSettingsCopy.presenceButtonHelp(overrideSummary: overrideSummary, lang: lang))
                .accessibilityLabel("\(bot.displayName) \(PresenceSettingsCopy.presenceMenuTitle(lang))")
                .accessibilityValue(overrideSummary ?? PresenceSettingsCopy.followGlobalLabel(lang))
                .popover(isPresented: showPresencePopover, arrowEdge: .trailing) {
                    BotPresencePopover(
                        model: model,
                        uiState: presenceUIState,
                        entityId: bot.entityId,
                        displayName: bot.displayName,
                        onDismiss: { presenceUIState.activePopoverEntityId = nil }
                    )
                }

                Button(SettingsStrings.skinButton(lang)) {
                    model.openSkinPicker(for: bot)
                }
                .settingsSecondaryButton()
                .accessibilityLabel("\(bot.displayName) \(SettingsStrings.skinButton(lang))")
                .accessibilityValue(baseSkinSummary)
                .accessibilityHint(SettingsStrings.skinPickerPreviewHint(lang))
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(bot.displayName)
    }
}

private extension Color {
    init?(hexString: String) {
        guard let rgb = BotRGB(hexString: hexString) else { return nil }
        self.init(red: rgb.r, green: rgb.g, blue: rgb.b)
    }
}

// MARK: - Harness Fallback Vector Tiles (Includes lobe-icons MIT Paths; See HarnessBrandIcons.swift)

private struct HarnessFallbackIconTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: HarnessFallbackIcon
    let tileSize: CGFloat
    let containerSize: CGFloat

    var body: some View {
        let cornerRadius = tileSize * 0.235
        let tileShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderColor: Color = colorScheme == .dark
            ? Color.white.opacity(0.20)
            : Color.black.opacity(0.10)

        ZStack {
            tileShape
                .fill(backgroundGradient)
                .overlay(
                    tileShape
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.26), Color.white.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: max(0.5, tileSize * 0.024)
                        )
                )
                .overlay(
                    tileShape
                        .strokeBorder(borderColor, lineWidth: max(0.5, tileSize * 0.02))
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                    radius: max(0.8, tileSize * 0.055),
                    x: 0,
                    y: max(0.5, tileSize * 0.03)
                )

            glyphView
                .frame(width: tileSize, height: tileSize)
        }
        .frame(width: tileSize, height: tileSize)
        .frame(width: containerSize, height: containerSize)
    }

    private var backgroundGradient: LinearGradient {
        let isDark = (colorScheme == .dark)
        switch icon {
        case .claudeCode, .cursor, .geminiCLI, .openCode:
            return isDark
                ? LinearGradient(
                    colors: [
                        Color(red: 0.16, green: 0.17, blue: 0.20),
                        Color(red: 0.11, green: 0.12, blue: 0.15)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                : LinearGradient(
                    colors: [
                        Color.white,
                        Color(red: 0.97, green: 0.97, blue: 0.98)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
        case .codex:
            return LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.24, blue: 0.21),
                    Color(red: 0.06, green: 0.13, blue: 0.12)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .deepseekHarness:
            return LinearGradient(
                colors: [
                    Color(red: 0.20, green: 0.44, blue: 0.94),
                    Color(red: 0.13, green: 0.27, blue: 0.72)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .antigravity:
            return LinearGradient(
                colors: [
                    Color(red: 0.20, green: 0.16, blue: 0.36),
                    Color(red: 0.10, green: 0.08, blue: 0.20)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .orca:
            return LinearGradient(
                colors: [
                    Color(red: 0.13, green: 0.18, blue: 0.25),
                    Color(red: 0.05, green: 0.07, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .external:
            return LinearGradient(
                colors: [
                    Color(red: 0.27, green: 0.30, blue: 0.35),
                    Color(red: 0.15, green: 0.17, blue: 0.21)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    @ViewBuilder
    private var glyphView: some View {
        let brandSize = tileSize * 0.64
        let monoBrandColor = colorScheme == .dark
            ? Color.white
            : Color(red: 0.10, green: 0.11, blue: 0.13)
        switch icon {
        case .claudeCode:
            ClaudeColorShape()
                .fill(Color(red: 0.851, green: 0.467, blue: 0.341))
                .frame(width: brandSize, height: brandSize)
        case .cursor:
            CursorBrandShape()
                .fill(monoBrandColor, style: FillStyle(eoFill: true))
                .frame(width: brandSize, height: brandSize)
        case .geminiCLI:
            ZStack {
                GeminiColorShape()
                    .fill(Color(red: 0x31 / 255.0, green: 0x86 / 255.0, blue: 0xFF / 255.0))
                GeminiColorShape()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 0x08 / 255.0, green: 0xB9 / 255.0, blue: 0x62 / 255.0), location: 0.0),
                                .init(color: Color(red: 0x08 / 255.0, green: 0xB9 / 255.0, blue: 0x62 / 255.0).opacity(0.0), location: 1.0)
                            ],
                            startPoint: UnitPoint(x: 7.0 / 24.0, y: 15.5 / 24.0),
                            endPoint: UnitPoint(x: 11.0 / 24.0, y: 12.0 / 24.0)
                        )
                    )
                GeminiColorShape()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 0xF9 / 255.0, green: 0x45 / 255.0, blue: 0x43 / 255.0), location: 0.0),
                                .init(color: Color(red: 0xF9 / 255.0, green: 0x45 / 255.0, blue: 0x43 / 255.0).opacity(0.0), location: 1.0)
                            ],
                            startPoint: UnitPoint(x: 8.0 / 24.0, y: 5.5 / 24.0),
                            endPoint: UnitPoint(x: 11.5 / 24.0, y: 11.0 / 24.0)
                        )
                    )
                GeminiColorShape()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 0xFA / 255.0, green: 0xBC / 255.0, blue: 0x12 / 255.0), location: 0.0),
                                .init(color: Color(red: 0xFA / 255.0, green: 0xBC / 255.0, blue: 0x12 / 255.0).opacity(0.0), location: 0.46)
                            ],
                            startPoint: UnitPoint(x: 3.5 / 24.0, y: 13.5 / 24.0),
                            endPoint: UnitPoint(x: 17.5 / 24.0, y: 12.0 / 24.0)
                        )
                    )
            }
            .frame(width: brandSize, height: brandSize)
        case .openCode:
            OpenCodeBrandShape()
                .fill(monoBrandColor, style: FillStyle(eoFill: true))
                .frame(width: brandSize, height: brandSize)
        case .codex:
            ZStack {
                RoundedRectangle(cornerRadius: tileSize * 0.18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.95), lineWidth: max(1.4, tileSize * 0.085))
                    .frame(width: tileSize * 0.52, height: tileSize * 0.52)
                RoundedRectangle(cornerRadius: tileSize * 0.18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.72), lineWidth: max(1.2, tileSize * 0.07))
                    .frame(width: tileSize * 0.52, height: tileSize * 0.52)
                    .rotationEffect(.degrees(45))
            }
        case .deepseekHarness:
            WaveArcShape()
                .stroke(
                    Color.white,
                    style: StrokeStyle(
                        lineWidth: max(1.5, tileSize * 0.095),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
        case .antigravity:
            LevitateArchShape()
                .stroke(
                    Color.white,
                    style: StrokeStyle(
                        lineWidth: max(1.6, tileSize * 0.10),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
        case .orca:
            ZStack {
                OrcaFinShape()
                    .fill(Color.white)
                OrcaHorizonShape()
                    .stroke(
                        Color.white.opacity(0.65),
                        style: StrokeStyle(lineWidth: max(1.0, tileSize * 0.055), lineCap: .round)
                    )
            }
        case .external:
            ZStack {
                PromptChevronShape()
                    .stroke(
                        Color.white.opacity(0.92),
                        style: StrokeStyle(
                            lineWidth: max(1.4, tileSize * 0.08),
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    .frame(width: tileSize * 0.24, height: tileSize * 0.30)
                    .offset(x: -tileSize * 0.12, y: 0)
                Capsule()
                    .fill(Color.white.opacity(0.78))
                    .frame(width: tileSize * 0.22, height: max(1.4, tileSize * 0.08))
                    .offset(x: tileSize * 0.14, y: tileSize * 0.14)
            }
        }
    }
}

private struct PromptChevronShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return p
    }
}

private struct WaveArcShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let ox = rect.midX - s * 0.5
        let oy = rect.midY - s * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + s * x, y: oy + s * y) }
        var p = Path()
        p.move(to: pt(0.20, 0.60))
        p.addCurve(to: pt(0.56, 0.34), control1: pt(0.32, 0.30), control2: pt(0.46, 0.26))
        p.addCurve(to: pt(0.80, 0.56), control1: pt(0.65, 0.42), control2: pt(0.71, 0.62))
        p.move(to: pt(0.24, 0.72))
        p.addQuadCurve(to: pt(0.76, 0.72), control: pt(0.50, 0.56))
        return p
    }
}

private struct LevitateArchShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let ox = rect.midX - s * 0.5
        let oy = rect.midY - s * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + s * x, y: oy + s * y) }
        var p = Path()
        p.move(to: pt(0.24, 0.72))
        p.addQuadCurve(to: pt(0.50, 0.24), control: pt(0.38, 0.28))
        p.addQuadCurve(to: pt(0.76, 0.72), control: pt(0.62, 0.28))
        p.move(to: pt(0.34, 0.58))
        p.addQuadCurve(to: pt(0.66, 0.58), control: pt(0.50, 0.48))
        return p
    }
}

private struct OrcaFinShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let ox = rect.midX - s * 0.5
        let oy = rect.midY - s * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + s * x, y: oy + s * y) }
        var p = Path()
        p.move(to: pt(0.24, 0.66))
        p.addCurve(to: pt(0.66, 0.24), control1: pt(0.28, 0.42), control2: pt(0.46, 0.26))
        p.addCurve(to: pt(0.60, 0.66), control1: pt(0.60, 0.40), control2: pt(0.62, 0.54))
        p.closeSubpath()
        return p
    }
}

private struct OrcaHorizonShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let ox = rect.midX - s * 0.5
        let oy = rect.midY - s * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + s * x, y: oy + s * y) }
        var p = Path()
        p.move(to: pt(0.18, 0.72))
        p.addQuadCurve(to: pt(0.82, 0.72), control: pt(0.50, 0.60))
        return p
    }
}

// MARK: - Tab 2: Behavior (Strictly 4 Controls, Razor-Aligned Left Edges)

private struct BehaviorTabView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let availableWidth: CGFloat

    private var labelMinWidth: CGFloat {
        availableWidth < 540 ? 84 : 112
    }

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 12) {
            generalBehaviorCard(lang: lang)
            GlobalPresenceCard(model: model, presenceUIState: presenceUIState, labelMinWidth: labelMinWidth, lang: lang)
        }
    }

    private func generalBehaviorCard(lang: StageLanguage) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            // 1. Appear: follow AI apps vs always on desktop
            GridRow(alignment: .center) {
                Text(SettingsStrings.displayLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                    .gridColumnAlignment(.trailing)
                Picker(
                    SettingsStrings.displayLabel(lang),
                    selection: Binding(
                        get: { model.state.followHostApps },
                        set: { model.dispatch(.setFollowHostApps($0)) }
                    )
                ) {
                    Text(SettingsStrings.displayFollow(lang)).tag(true)
                    Text(SettingsStrings.displayDesktop(lang)).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .gridColumnAlignment(.leading)
            }

            // 2. Alert sounds: waiting + done
            GridRow(alignment: .center) {
                Text(SettingsStrings.alertsLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                HStack(spacing: 14) {
                    Toggle(
                        SettingsStrings.alertAsking(lang),
                        isOn: Binding(
                            get: { model.state.askingSoundEnabled },
                            set: { model.dispatch(.setAlerts(askingSound: $0, doneSound: model.state.doneSoundEnabled)) }
                        )
                    )
                    .fixedSize()
                    Toggle(
                        SettingsStrings.alertDone(lang),
                        isOn: Binding(
                            get: { model.state.doneSoundEnabled },
                            set: { model.dispatch(.setAlerts(askingSound: model.state.askingSoundEnabled, doneSound: $0)) }
                        )
                    )
                    .fixedSize()
                }
            }

            // 3. Voice: off / system / custom…
            GridRow(alignment: .top) {
                Text(SettingsStrings.voiceLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                    .padding(.top, 3)

                VStack(alignment: .leading, spacing: 8) {
                    Picker(
                        SettingsStrings.voiceLabel(lang),
                        selection: Binding(
                            get: { model.state.voiceMode },
                            set: { model.dispatch(.setVoiceMode($0)) }
                        )
                    ) {
                        ForEach(VoiceMode.allCases, id: \.self) { mode in
                            Text(SettingsStrings.voiceOption(mode, lang: lang)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()

                    if model.state.voiceMode == .custom {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                TextField(
                                    SettingsStrings.customVoicePlaceholder(lang),
                                    text: Binding(
                                        get: { model.state.customVoiceDraft },
                                        set: { model.dispatch(.updateCustomVoiceDraft($0)) }
                                    )
                                )
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 150, maxWidth: 420)
                                .onSubmit {
                                    model.dispatch(.saveCustomVoice)
                                }
                                .accessibilityLabel(SettingsStrings.customVoicePlaceholder(lang))

                                Button(SettingsStrings.saveCustomVoice(lang)) {
                                    model.dispatch(.saveCustomVoice)
                                }
                                .settingsPrimaryButton(minWidth: SettingsControlMetrics.cardActionMinWidth)
                            }
                            Text(SettingsStrings.ttsNoShellNote(lang))
                                .font(.caption2)
                                .foregroundColor(SettingsPalette.secondaryText)
                            if let summary = model.state.customVoiceSavedSummary {
                                Text(summary)
                                    .font(.caption2)
                                    .foregroundColor(SettingsPalette.secondaryText)
                            }
                            if let err = model.state.customVoiceValidationError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    if let pending = model.state.pendingTTSConfirmation {
                        pendingTTSConfirmationCard(pending, lang: lang)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 4. Animation Activity (Off / Static, Low, Medium default calm, High)
            GridRow(alignment: .top) {
                Text(SettingsStrings.animationActivityLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                    .padding(.top, 3)

                VStack(alignment: .leading, spacing: 5) {
                    Picker(
                        SettingsStrings.animationActivityLabel(lang),
                        selection: Binding(
                            get: { model.state.animationActivity },
                            set: { model.dispatch(.setAnimationActivity($0)) }
                        )
                    ) {
                        ForEach(AnimationActivityLevel.allCases, id: \.self) { level in
                            Text(SettingsStrings.animationActivityOption(level, lang: lang)).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel(SettingsStrings.animationActivityLabel(lang))

                    Text(SettingsStrings.animationActivityCaption(model.state.animationActivity, lang: lang))
                        .font(.caption2)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 5. Stage Effects (Stardew Valley VFX & particles, respects Reduce Motion & Animation Activity)
            GridRow(alignment: .top) {
                Text(SettingsStrings.stageEffectsLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                    .padding(.top, 2)

                let effectsPausedByOff = model.state.animationActivity.isStaticOff
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        SettingsStrings.stageEffectsLabel(lang),
                        isOn: Binding(
                            get: { !effectsPausedByOff && model.state.pixelParticlesEnabled },
                            set: { model.dispatch(.setPixelParticlesEnabled($0)) }
                        )
                    )
                    .labelsHidden()
                    .fixedSize()
                    .disabled(effectsPausedByOff)
                    .accessibilityLabel(SettingsStrings.stageEffectsLabel(lang))
                    .accessibilityValue(
                        effectsPausedByOff
                            ? (lang == .zh ? "随关闭动画停用" : "Paused (Static)")
                            : (model.state.pixelParticlesEnabled
                                ? (lang == .zh ? "已开启" : "On")
                                : (lang == .zh ? "已关闭" : "Off"))
                    )

                    Text(
                        effectsPausedByOff
                            ? SettingsStrings.stageEffectsPausedByOffCaption(lang)
                            : SettingsStrings.stageEffectsCaption(lang)
                    )
                    .font(.caption2)
                    .foregroundColor(SettingsPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // 6. Launch at login
            GridRow(alignment: .top) {
                Text(SettingsStrings.launchAtLoginLabel(lang))
                    .font(.body)
                    .frame(minWidth: labelMinWidth, alignment: .trailing)
                    .padding(.top, 2)

                let loginState = model.state.launchAtLoginState
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        SettingsStrings.launchAtLoginLabel(lang),
                        isOn: Binding(
                            get: { loginState.isToggleOn },
                            set: { newValue in
                                guard loginState.canToggle else { return }
                                model.dispatch(.setLaunchAtLogin(newValue))
                            }
                        )
                    )
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!loginState.canToggle)
                    .accessibilityLabel(SettingsStrings.launchAtLoginLabel(lang))
                    .accessibilityValue(
                        loginState.isManagedByLaunchAgent
                            ? SettingsStrings.launchAtLoginManagedByLaunchAgent(lang)
                            : (loginState.isToggleOn ? (lang == .zh ? "已开启" : "On") : (lang == .zh ? "已关闭" : "Off"))
                    )

                    if loginState == .managedByLaunchAgent {
                        Text(SettingsStrings.launchAtLoginManagedByLaunchAgent(lang))
                            .font(.caption2)
                            .foregroundColor(SettingsPalette.secondaryText)
                    } else if loginState == .requiresApproval {
                        Text(SettingsStrings.launchAtLoginNeedsApproval(lang))
                            .font(.caption2)
                            .foregroundColor(.orange)
                    } else if loginState == .notFound {
                        let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
                        Text(SettingsStrings.launchAtLoginNotFound(lang, isAppBundle: isAppBundle))
                            .font(.caption2)
                            .foregroundColor(SettingsPalette.secondaryText)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsPalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                )
        )
    }

    private func pendingTTSConfirmationCard(_ pending: PendingTTSConfirmation, lang: StageLanguage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundColor(.orange)
                    .accessibilityHidden(true)
                Text(SettingsStrings.ttsConfirmTitle(lang))
                    .font(.headline)
            }
            Text(pending.command)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(SettingsPalette.windowBackground)
                )
            Text("\(pending.configPathDisplay) · \(pending.revisionSummary)")
                .font(.caption2)
                .foregroundColor(SettingsPalette.secondaryText)
            if pending.selfReportedHashMatched {
                Text(SettingsStrings.ttsSelfReportedWarning(lang))
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
            if let validationErr = pending.validationError {
                Text(validationErr.message(language: lang))
                    .font(.caption)
                    .foregroundColor(.red)
            } else if let err = pending.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }
            HStack(spacing: 8) {
                Button(SettingsStrings.ttsConfirmButton(lang)) {
                    model.dispatch(.confirmPendingTTSCommand)
                }
                .settingsPrimaryButton()
                .disabled(pending.validationError != nil || pending.displayedRevision == nil)

                Button(SettingsStrings.ttsRemoveCommand(lang), role: .destructive) {
                    model.dispatch(.removePendingTTSCommand)
                }
                .settingsDestructiveButton()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.40), lineWidth: 1)
                )
        )
    }
}

// MARK: - Global & Per-Bot Presence / Linger Controls (UI-Only, Zero Persistence)

internal enum PresenceSettingsCopy {
    static func sectionTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "出场与停留" : "Presence & Linger"
    }

    static func maxVisiblePetsLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "同时显示上限" : "Max visible pets"
    }

    static func maxVisiblePetsValue(_ count: Int, lang: StageLanguage) -> String {
        lang == .zh ? "\(count) 只" : "\(count)"
    }

    static func maxVisiblePetsCaption(_ range: ClosedRange<Int>, lang: StageLanguage) -> String {
        lang == .zh
            ? "\(range.lowerBound)–\(range.upperBound) 只"
            : "\(range.lowerBound)–\(range.upperBound) pets"
    }

    static func appearanceModeLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "出场方式" : "Appearance"
    }

    static func appearanceOnDemand(_ lang: StageLanguage) -> String {
        lang == .zh ? "按需出场" : "On demand"
    }

    static func appearanceKeepWorking(_ lang: StageLanguage) -> String {
        lang == .zh ? "工作时常驻" : "Stay while working"
    }

    static func appearanceShortLabel(_ keepWhileWorking: Bool, lang: StageLanguage) -> String {
        keepWhileWorking ? appearanceKeepWorking(lang) : appearanceOnDemand(lang)
    }

    static func appearanceCaption(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "工作时持续显示，切应用不隐藏；手动隐藏优先。"
            : "Stays visible across app switches while working. Manual hide wins."
    }

    static func lingerLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "结束后停留" : "Linger after task"
    }

    static func secondsUnit(_ lang: StageLanguage) -> String {
        lang == .zh ? "秒" : "s"
    }

    static func immediateBadge(_ lang: StageLanguage) -> String {
        lang == .zh ? "立即退出" : "Exit now"
    }

    static func lingerCaption(_ range: ClosedRange<Double>, lang: StageLanguage) -> String {
        let maxText = PresenceSettingsFormatter.formatNumber(range.upperBound)
        let minText = PresenceSettingsFormatter.formatNumber(range.lowerBound)
        return lang == .zh
            ? "任务结束后计时，0 为立即退出（\(minText)–\(maxText) 秒）。"
            : "Counts after task ends. 0 exits immediately (\(minText)–\(maxText) s)."
    }

    static func lingerShortCaption(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "任务结束后计时，0 为立即退出。"
            : "Counts after task ends. 0 exits immediately."
    }

    static func presenceMenuTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "出场与停留" : "Presence & Linger"
    }

    static func presenceMenuTitleCustom(_ lang: StageLanguage) -> String {
        lang == .zh ? "出场与停留（已自定义）" : "Presence & Linger (Custom)"
    }

    static func presenceButtonHelp(overrideSummary: String?, lang: StageLanguage) -> String {
        if let overrideSummary {
            return lang == .zh
                ? "当前覆盖：\(overrideSummary)（点击调整或恢复继承）"
                : "Custom: \(overrideSummary) (click to edit or reset)"
        }
        return lang == .zh
            ? "跟随全局出场与停留设置（点击单独覆盖）"
            : "Following global presence & linger (click to override)"
    }

    static func followGlobalLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "跟随全局" : "Follow global"
    }

    static func followGlobalOption(current: String, lang: StageLanguage) -> String {
        lang == .zh ? "跟随全局（\(current)）" : "Follow global (\(current))"
    }

    static func customLingerOption(_ lang: StageLanguage) -> String {
        lang == .zh ? "自定义停留时长" : "Custom linger"
    }

    static func popoverSubtitle(hasOverride: Bool, lang: StageLanguage) -> String {
        if hasOverride {
            return lang == .zh ? "已单独覆盖全局设置" : "Overriding global defaults"
        }
        return lang == .zh ? "当前跟随全局设置" : "Following global defaults"
    }

    static func resetToGlobal(_ lang: StageLanguage) -> String {
        lang == .zh ? "恢复继承" : "Reset to global"
    }

    static func done(_ lang: StageLanguage) -> String {
        lang == .zh ? "完成" : "Done"
    }
}

internal enum PresenceSettingsFormatter {
    static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Formats seconds without discarding meaningful fractional precision (e.g. `7.5` stays `"7.5"`, `10.0` becomes `"10"`).
    static func formatNumber(_ value: Double) -> String {
        let safe = value.isFinite ? value : 0
        if abs(safe.rounded() - safe) < 0.0001 {
            return String(Int(safe.rounded()))
        }
        let rounded = (safe * 100.0).rounded() / 100.0
        var text = String(format: "%.2f", rounded)
        while text.contains(".") && text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }

    static func formatDuration(_ seconds: Double, lang: StageLanguage) -> String {
        let safe = max(0, seconds.isFinite ? seconds : 0)
        if safe == 0 {
            return lang == .zh ? "0 秒（立即）" : "0 s (now)"
        }
        return "\(formatNumber(safe)) \(PresenceSettingsCopy.secondsUnit(lang))"
    }

    static func formatDurationInline(_ seconds: Double, lang: StageLanguage) -> String {
        let safe = max(0, seconds.isFinite ? seconds : 0)
        if safe == 0 {
            return lang == .zh ? "0 秒 · 立即" : "0 s · now"
        }
        return "\(formatNumber(safe)) \(PresenceSettingsCopy.secondsUnit(lang))"
    }

    static func parseSeconds(_ raw: String, range: ClosedRange<Double>) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = Double(trimmed),
              parsed.isFinite else {
            return nil
        }
        return clamp(parsed, to: range)
    }

    @MainActor
    static func hasOverride(model: SettingsModel, entityId: String) -> Bool {
        model.botKeepVisibleWhileWorking(entityId) != nil || model.botLingerSeconds(entityId) != nil
    }

    @MainActor
    static func overrideBadge(model: SettingsModel, entityId: String, lang: StageLanguage) -> String? {
        var parts: [String] = []
        if let keep = model.botKeepVisibleWhileWorking(entityId) {
            parts.append(PresenceSettingsCopy.appearanceShortLabel(keep, lang: lang))
        }
        if let linger = model.botLingerSeconds(entityId) {
            parts.append(formatDuration(linger, lang: lang))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct LingerSecondsField: View {
    @ObservedObject var uiState: PresenceUIState
    let draftKey: String
    let seconds: Double
    let range: ClosedRange<Double>
    let lang: StageLanguage
    let accessibilityLabel: String
    let onCommit: (Double) -> Void

    private var textBinding: Binding<String> {
        Binding(
            get: {
                uiState.lingerDraftByKey[draftKey] ?? PresenceSettingsFormatter.formatNumber(seconds)
            },
            set: { next in
                uiState.lingerDraftByKey[draftKey] = next
            }
        )
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField(
                PresenceSettingsCopy.secondsUnit(lang),
                text: textBinding,
                onEditingChanged: { editing in
                    if editing {
                        uiState.lingerDraftByKey[draftKey] = PresenceSettingsFormatter.formatNumber(seconds)
                    } else {
                        commitDraft()
                    }
                },
                onCommit: { commitDraft() }
            )
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .font(.body.monospacedDigit())
            .frame(width: 62)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(PresenceSettingsFormatter.formatDuration(seconds, lang: lang))

            Text(PresenceSettingsCopy.secondsUnit(lang))
                .font(.callout)
                .foregroundColor(SettingsPalette.secondaryText)

            Stepper(
                "",
                value: Binding(
                    get: { PresenceSettingsFormatter.clamp(seconds, to: range) },
                    set: { next in
                        let clamped = PresenceSettingsFormatter.clamp(next, to: range)
                        uiState.lingerDraftByKey[draftKey] = PresenceSettingsFormatter.formatNumber(clamped)
                        onCommit(clamped)
                    }
                ),
                in: range,
                step: 1.0
            )
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(accessibilityLabel)

            if seconds == 0 {
                Text(PresenceSettingsCopy.immediateBadge(lang))
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.orange.opacity(0.12))
                    )
                    .fixedSize()
            }
        }
    }

    private func commitDraft() {
        let raw = uiState.lingerDraftByKey[draftKey] ?? PresenceSettingsFormatter.formatNumber(seconds)
        if let parsed = PresenceSettingsFormatter.parseSeconds(raw, range: range) {
            uiState.lingerDraftByKey.removeValue(forKey: draftKey)
            if abs(parsed - seconds) > 0.0001 {
                onCommit(parsed)
            }
        } else {
            uiState.lingerDraftByKey.removeValue(forKey: draftKey)
        }
    }
}

private struct GlobalPresenceCard: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var presenceUIState: PresenceUIState
    let labelMinWidth: CGFloat
    let lang: StageLanguage

    var body: some View {
        let countRange = model.maxVisiblePetsRange
        let lingerRange = model.lingerSecondsRange
        let clampedCount = PresenceSettingsFormatter.clamp(model.maxVisiblePets, to: countRange)

        VStack(alignment: .leading, spacing: 12) {
            Text(PresenceSettingsCopy.sectionTitle(lang))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(SettingsPalette.secondaryText)
                .accessibilityAddTraits(.isHeader)

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                // 1. Max visible pets
                GridRow(alignment: .center) {
                    Text(PresenceSettingsCopy.maxVisiblePetsLabel(lang))
                        .font(.body)
                        .frame(minWidth: labelMinWidth, alignment: .trailing)
                        .gridColumnAlignment(.trailing)

                    HStack(spacing: 8) {
                        Text(PresenceSettingsCopy.maxVisiblePetsValue(clampedCount, lang: lang))
                            .font(.body.monospacedDigit())
                            .frame(minWidth: 28, alignment: .trailing)
                        Stepper(
                            "",
                            value: Binding(
                                get: { clampedCount },
                                set: { _ = model.setMaxVisiblePets(PresenceSettingsFormatter.clamp($0, to: countRange)) }
                            ),
                            in: countRange
                        )
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel(PresenceSettingsCopy.maxVisiblePetsLabel(lang))
                        .accessibilityValue(PresenceSettingsCopy.maxVisiblePetsValue(clampedCount, lang: lang))

                        Text(PresenceSettingsCopy.maxVisiblePetsCaption(countRange, lang: lang))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(SettingsPalette.secondaryText)
                            .lineLimit(1)
                    }
                    .gridColumnAlignment(.leading)
                }

                // 2. Global appearance mode
                GridRow(alignment: .top) {
                    Text(PresenceSettingsCopy.appearanceModeLabel(lang))
                        .font(.body)
                        .frame(minWidth: labelMinWidth, alignment: .trailing)
                        .padding(.top, 3)

                    VStack(alignment: .leading, spacing: 4) {
                        Picker(
                            PresenceSettingsCopy.appearanceModeLabel(lang),
                            selection: Binding(
                                get: { model.keepVisibleWhileWorking },
                                set: { _ = model.setKeepVisibleWhileWorking($0) }
                            )
                        ) {
                            Text(PresenceSettingsCopy.appearanceOnDemand(lang)).tag(false)
                            Text(PresenceSettingsCopy.appearanceKeepWorking(lang)).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel(PresenceSettingsCopy.appearanceModeLabel(lang))

                        Text(PresenceSettingsCopy.appearanceCaption(lang))
                            .font(.caption2)
                            .foregroundColor(SettingsPalette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // 3. Global linger duration after task ends (0 = immediate exit)
                GridRow(alignment: .top) {
                    Text(PresenceSettingsCopy.lingerLabel(lang))
                        .font(.body)
                        .frame(minWidth: labelMinWidth, alignment: .trailing)
                        .padding(.top, 3)

                    VStack(alignment: .leading, spacing: 4) {
                        LingerSecondsField(
                            uiState: presenceUIState,
                            draftKey: "global",
                            seconds: model.lingerSeconds,
                            range: lingerRange,
                            lang: lang,
                            accessibilityLabel: PresenceSettingsCopy.lingerLabel(lang),
                            onCommit: { _ = model.setLingerSeconds($0) }
                        )
                        Text(PresenceSettingsCopy.lingerCaption(lingerRange, lang: lang))
                            .font(.caption2)
                            .foregroundColor(SettingsPalette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsPalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                )
        )
    }
}

private struct BotPresencePopover: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var uiState: PresenceUIState
    let entityId: String
    let displayName: String
    let onDismiss: () -> Void

    private enum AppearanceChoice: Hashable {
        case inherit
        case onDemand
        case keepWorking
    }

    private var appearanceSelection: Binding<AppearanceChoice> {
        Binding(
            get: {
                switch model.botKeepVisibleWhileWorking(entityId) {
                case nil: return .inherit
                case .some(false): return .onDemand
                case .some(true): return .keepWorking
                }
            },
            set: { choice in
                switch choice {
                case .inherit:
                    _ = model.setBotKeepVisibleWhileWorking(nil, for: entityId)
                case .onDemand:
                    _ = model.setBotKeepVisibleWhileWorking(false, for: entityId)
                case .keepWorking:
                    _ = model.setBotKeepVisibleWhileWorking(true, for: entityId)
                }
            }
        )
    }

    private var lingerUsesCustom: Binding<Bool> {
        Binding(
            get: { model.botLingerSeconds(entityId) != nil },
            set: { custom in
                if custom {
                    let seed = model.botLingerSeconds(entityId) ?? model.lingerSeconds
                    _ = model.setBotLingerSeconds(
                        PresenceSettingsFormatter.clamp(seed, to: model.lingerSecondsRange),
                        for: entityId
                    )
                } else {
                    _ = model.setBotLingerSeconds(nil, for: entityId)
                }
            }
        )
    }

    var body: some View {
        let lang = model.state.language
        let hasOverride = PresenceSettingsFormatter.hasOverride(model: model, entityId: entityId)
        let globalAppearance = PresenceSettingsCopy.appearanceShortLabel(model.keepVisibleWhileWorking, lang: lang)
        let globalLinger = PresenceSettingsFormatter.formatDurationInline(model.lingerSeconds, lang: lang)

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(PresenceSettingsCopy.popoverSubtitle(hasOverride: hasOverride, lang: lang))
                    .font(.caption)
                    .foregroundColor(SettingsPalette.secondaryText)
            }

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                Text(PresenceSettingsCopy.appearanceModeLabel(lang))
                    .font(.caption.weight(.medium))
                    .foregroundColor(SettingsPalette.secondaryText)
                Picker(PresenceSettingsCopy.appearanceModeLabel(lang), selection: appearanceSelection) {
                    Text(PresenceSettingsCopy.followGlobalOption(current: globalAppearance, lang: lang))
                        .tag(AppearanceChoice.inherit)
                    Text(PresenceSettingsCopy.appearanceOnDemand(lang))
                        .tag(AppearanceChoice.onDemand)
                    Text(PresenceSettingsCopy.appearanceKeepWorking(lang))
                        .tag(AppearanceChoice.keepWorking)
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(PresenceSettingsCopy.appearanceModeLabel(lang))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(PresenceSettingsCopy.lingerLabel(lang))
                    .font(.caption.weight(.medium))
                    .foregroundColor(SettingsPalette.secondaryText)
                Picker(PresenceSettingsCopy.lingerLabel(lang), selection: lingerUsesCustom) {
                    Text(PresenceSettingsCopy.followGlobalOption(current: globalLinger, lang: lang))
                        .tag(false)
                    Text(PresenceSettingsCopy.customLingerOption(lang))
                        .tag(true)
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(PresenceSettingsCopy.lingerLabel(lang))

                if let customSeconds = model.botLingerSeconds(entityId) {
                    LingerSecondsField(
                        uiState: uiState,
                        draftKey: "bot:\(entityId)",
                        seconds: customSeconds,
                        range: model.lingerSecondsRange,
                        lang: lang,
                        accessibilityLabel: "\(displayName) \(PresenceSettingsCopy.lingerLabel(lang))",
                        onCommit: { _ = model.setBotLingerSeconds($0, for: entityId) }
                    )
                    Text(PresenceSettingsCopy.lingerShortCaption(lang))
                        .font(.caption2)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            HStack {
                Button(PresenceSettingsCopy.resetToGlobal(lang)) {
                    uiState.lingerDraftByKey.removeValue(forKey: "bot:\(entityId)")
                    _ = model.setBotKeepVisibleWhileWorking(nil, for: entityId)
                    _ = model.setBotLingerSeconds(nil, for: entityId)
                }
                .controlSize(.small)
                .disabled(!hasOverride)

                Spacer()

                Button(PresenceSettingsCopy.done(lang)) {
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 292)
    }
}

// MARK: - Tab 3: Advanced (Imported Skin Packs + 5 Compact Rows + Built-in Bilingual Field Reference)

private struct AdvancedTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 12) {
            managedPacksCard(lang: lang)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SettingsStrings.openConfig(lang))
                            .font(.body)
                        Text(model.state.configPathDisplay)
                            .font(.caption)
                            .foregroundColor(SettingsPalette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button(SettingsStrings.configFieldDocs(lang)) {
                        model.dispatch(.openConfigFieldDocs)
                    }
                    .settingsSecondaryButton()

                    Button(lang == .zh ? "打开" : "Open") {
                        model.dispatch(.openConfigFile)
                    }
                    .settingsSecondaryButton(minWidth: SettingsControlMetrics.rowActionMinWidth)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                Divider().padding(.leading, 14)

                actionRow(
                    title: SettingsStrings.openPetsDir(lang),
                    subtitle: model.state.petsDirectoryDisplay,
                    buttonTitle: lang == .zh ? "打开" : "Open"
                ) {
                    model.dispatch(.openPetsDirectory)
                }
                Divider().padding(.leading, 14)

                actionRow(
                    title: SettingsStrings.copyDiagnostics(lang),
                    subtitle: nil,
                    buttonTitle: model.state.diagnosticsCopiedFeedback
                        ? SettingsStrings.copied(lang)
                        : (lang == .zh ? "复制" : "Copy")
                ) {
                    model.dispatch(.copyDiagnostics)
                }
                Divider().padding(.leading, 14)

                actionRow(
                    title: SettingsStrings.uninstallAll(lang),
                    subtitle: nil,
                    buttonTitle: lang == .zh ? "卸载…" : "Uninstall…",
                    isDestructive: true
                ) {
                    model.requestUninstallAllConfirmation()
                }
                Divider().padding(.leading, 14)

                actionRow(
                    title: SettingsStrings.resetState(lang),
                    subtitle: nil,
                    buttonTitle: lang == .zh ? "重置…" : "Reset…",
                    isDestructive: true
                ) {
                    model.dispatch(.requestResetAllState)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(SettingsPalette.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                    )
            )
        }
        .alert(
            model.state.pendingDeletePack.map {
                SettingsStrings.confirmDeletePetPackTitle(name: $0.displayName, lang: lang)
            } ?? "",
            isPresented: Binding(
                get: { model.state.pendingDeletePack != nil && !model.state.isDeletingPetPack },
                set: { presented in
                    if !presented && !model.state.isDeletingPetPack {
                        model.cancelDeletePetPack()
                    }
                }
            ),
            presenting: model.state.pendingDeletePack
        ) { pack in
            Button(SettingsStrings.deletePetPack(lang), role: .destructive) {
                guard model.state.selectedPackID == pack.stableID,
                      model.state.managedPetPacks.filter({ $0.stableID == pack.stableID }) == [pack] else {
                    model.dispatch(.setActionError(lang == .zh ? "宠物包已变化，请重新选择。" : "Pack changed. Select again."))
                    return
                }
                model.confirmAndDeletePetPack(pack)
            }
            Button(SettingsStrings.cancel(lang), role: .cancel) {
                model.cancelDeletePetPack()
            }
            .keyboardShortcut(.cancelAction)
        } message: { pack in
            Text(confirmDeleteMessage(for: pack, lang: lang))
        }
    }

    private func managedPacksCard(lang: StageLanguage) -> some View {
        let packs = model.state.managedPetPacks
        return DisclosureGroup(isExpanded: Binding(
            get: { model.state.managedPacksExpanded },
            set: { if $0 != model.state.managedPacksExpanded { model.dispatch(.toggleManagedPacksExpanded) } }
        )) {
            if packs.isEmpty {
                Text(SettingsStrings.managedPacksEmpty(lang))
                    .font(.caption)
                    .foregroundColor(SettingsPalette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            } else {
                ForEach(packs, id: \.stableID) { row in
                    Divider()
                    let selected = model.state.selectedPackID == row.stableID
                    Button {
                        model.dispatch(.selectManagedPack(row.stableID))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selected ? Color.accentColor : .secondary)
                                .accessibilityHidden(true)
                            managedPackRow(row, lang: lang)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                    .disabled(model.state.isDeletingPetPack)
                    if selected {
                        if row.isDeletable && row.managedIdentity != nil && !row.hasAmbiguousBindings {
                            Button(SettingsStrings.deletePetPack(lang), role: .destructive) {
                                model.requestDeletePetPack(row)
                            }
                            .disabled(model.state.isDeletingPetPack)
                            .accessibilityLabel("\(SettingsStrings.deletePetPack(lang)) · \(row.displayName)")
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        } else {
                            if !row.isDeletable {
                                Button(lang == .zh ? "在访达中显示" : "Show in Finder") {
                                    model.revealPetPackInFinder(row: row)
                                }
                                .settingsSecondaryButton()
                            }
                            Group {
                                if row.hasAmbiguousBindings {
                                    Text(SettingsStrings.deletePetPackAmbiguousHint(lang))
                                } else if row.isDeletable {
                                    Text(lang == .zh ? "无法验证文件夹，暂不能移除。" : "Cannot verify this folder for removal.")
                                } else {
                                    Text(SettingsStrings.deletePetPackReadOnlyHint(lang))
                                }
                            }
                            .font(.caption)
                            .foregroundColor(SettingsPalette.secondaryText)
                        }
                    }
                }
            }
        } label: {
            Text(lang == .zh ? "已安装宠物（\(packs.count)）" : "Installed pets (\(packs.count))")
                .font(.subheadline.weight(.semibold))
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsPalette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                )
        )
    }

    private func managedPackRow(_ row: ManagedPetPackRow, lang: StageLanguage) -> some View {
        let originLabel: String = {
            switch row.originKind {
            case .managedUserImported:
                return lang == .zh ? "已导入" : "Imported"
            case .externalReadOnly:
                return lang == .zh ? "外部目录（只读）" : "External (read-only)"
            default:
                return SettingsStrings.petPackOriginLabel(row.originKind, lang: lang)
            }
        }()
        let subtitle: String = {
            if row.boundBotNames.isEmpty {
                return row.bundlePathDisplay
            }
            let joined = row.boundBotNames.joined(separator: lang == .zh ? "、" : ", ")
            let boundText = lang == .zh
                ? "已绑定 \(row.boundBotNames.count)：\(joined)"
                : "\(row.boundBotNames.count) bound: \(joined)"
            return "\(row.bundlePathDisplay) · \(boundText)"
        }()

        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(SettingsPalette.windowBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    )
                if let img = model.managedPackThumbnail(for: row) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    Text(row.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(originLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(row.isDeletable ? Color.accentColor : SettingsPalette.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(row.isDeletable ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.12))
                        )
                        .fixedSize()
                }
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(SettingsPalette.secondaryText)
                    .lineLimit(model.state.selectedPackID == row.stableID ? nil : 1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)
        }
        .padding(.vertical, 6)
        .help("\(row.displayName) · \(subtitle)")
    }

    private func confirmDeleteMessage(for pack: ManagedPetPackRow, lang: StageLanguage) -> String {
        SettingsStrings.confirmMovePetPackBody(
            name: pack.displayName,
            directoryName: pack.directoryName,
            bindings: pack.bindings,
            lang: lang
        )
    }

    private func actionRow(
        title: String,
        subtitle: String?,
        buttonTitle: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            if isDestructive {
                Button(buttonTitle, role: .destructive, action: action)
                    .settingsDestructiveButton(minWidth: SettingsControlMetrics.rowActionMinWidth)
            } else {
                Button(buttonTitle, action: action)
                    .settingsSecondaryButton(minWidth: SettingsControlMetrics.rowActionMinWidth)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

// MARK: - Sheets

private struct IntegrationPreviewSheet: View {
    @ObservedObject var model: SettingsModel
    let preview: IntegrationPreviewModalState

    var body: some View {
        let lang = model.state.language
        let plan = preview.plan
        VStack(alignment: .leading, spacing: 12) {
            Text(
                plan.operation == .install
                    ? SettingsStrings.previewInstallTitle(harnessName: plan.harness.displayName, lang: lang)
                    : SettingsStrings.previewUninstallTitle(harnessName: plan.harness.displayName, lang: lang)
            )
            .font(.title3.weight(.semibold))

            if let error = preview.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(error)
                        .font(.callout)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.10)))
            }

            if plan.requiresUserTrustStep && plan.operation == .install {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundColor(.orange)
                    Text(SettingsStrings.codexTrustHint(lang))
                        .font(.callout)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.10)))
            }

            if plan.harness == .deepseekHarness && plan.operation == .install {
                HStack(spacing: 8) {
                    Image(systemName: "puzzlepiece.extension")
                        .foregroundColor(SettingsPalette.secondaryText)
                    Text(
                        preview.bridgeDetected == true
                            ? SettingsStrings.dshBridgeDetectedHint(lang)
                            : SettingsStrings.dshBridgeMissingHint(lang)
                    )
                    .font(.callout)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
            }

            if !plan.hasFileChanges {
                Text(SettingsStrings.noChangesNeeded(lang))
                    .font(.callout)
                    .foregroundColor(SettingsPalette.secondaryText)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(plan.files.enumerated()), id: \.offset) { _, file in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(file.targetPath)
                                    .font(.caption.monospaced())
                                    .foregroundColor(SettingsPalette.secondaryText)
                                Text(file.unifiedDiff)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(Color(nsColor: .textBackgroundColor))
                                    )
                            }
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 280)
            }

            ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in
                Text(warning)
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            Text(SettingsStrings.backupNotice(lang))
                .font(.caption2)
                .foregroundColor(SettingsPalette.secondaryText)

            HStack {
                Button(SettingsStrings.cancel(lang)) {
                    model.dispatch(.cancelIntegrationPreview)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(SettingsStrings.recheck(lang)) {
                    model.dispatch(.recheckIntegrationPreview)
                }
                .disabled(preview.isApplying || preview.isRechecking)

                if plan.hasFileChanges {
                    Button(
                        plan.operation == .install
                            ? SettingsStrings.backupAndApply(lang)
                            : SettingsStrings.backupAndUninstall(lang)
                    ) {
                        model.dispatch(.confirmApplyIntegration)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(preview.isApplying || preview.isRechecking)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 580)
    }
}

private struct SkinPickerSheet: View {
    @ObservedObject var model: SettingsModel
    let session: SkinPickerSession

    private let gridColumns = [
        GridItem(.adaptive(minimum: 108), spacing: 10, alignment: .top)
    ]

    var body: some View {
        let lang = model.state.language
        let selectedOption = model.state.skinOptions.first(where: \.isSelected)
        let selectedName = selectedOption?.displayName ?? SettingsStrings.builtInPixelLabel(lang)

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsStrings.skinPickerTitle(targetName: session.displayName, lang: lang))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(SettingsStrings.skinPickerPreviewHint(lang))
                    .font(.caption)
                    .foregroundColor(SettingsPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(model.state.skinOptions) { option in
                        Button {
                            model.dispatch(.previewSkinOption(packId: option.packIdForIntent))
                        } label: {
                            VStack(spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(SettingsPalette.windowBackground)
                                        .frame(width: 72, height: 72)
                                    if let img = thumbnail(for: option) {
                                        Image(nsImage: img)
                                            .interpolation(.none)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 56, height: 56)
                                            .frame(width: 72, height: 72)
                                    }
                                    if option.isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.accentColor)
                                            .padding(4)
                                            .accessibilityHidden(true)
                                    }
                                }
                                Text(option.displayName)
                                    .font(.caption)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                if let badge = option.badgeText {
                                    Text(badge)
                                        .font(.caption2)
                                        .foregroundColor(SettingsPalette.secondaryText)
                                }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, minHeight: 124, maxHeight: .infinity, alignment: .top)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(option.isSelected ? Color.accentColor.opacity(0.08) : SettingsPalette.cardBackground)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .strokeBorder(
                                                option.isSelected ? Color.accentColor : SettingsPalette.cardBorder,
                                                lineWidth: option.isSelected ? 1.5 : 1
                                            )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(session.isSaving)
                        .accessibilityLabel(option.displayName)
                        .accessibilityHint(SettingsStrings.skinOptionAccessibilityHint(lang))
                        .accessibilityAddTraits(option.isSelected ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: model.state.skinOptions.count > 4 ? 276 : 148, maxHeight: 340)

            if let errorMessage = session.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
                        )
                )
            }

            Divider()

            HStack(spacing: 10) {
                Text(SettingsStrings.skinPickerDraftLabel(name: selectedName, isDirty: session.hasChanged, lang: lang))
                    .font(.caption)
                    .foregroundColor(session.hasChanged ? .primary : SettingsPalette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Button(SettingsStrings.cancel(lang)) {
                    model.dispatch(.cancelSkinPicker)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(session.isSaving)

                Button(SettingsStrings.saveSkin(lang)) {
                    model.dispatch(.confirmSkinPicker)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!session.hasChanged || session.isSaving)
            }
        }
        .padding(18)
        .frame(minWidth: 380, idealWidth: 520, maxWidth: 580)
    }

    private func thumbnail(for option: SkinOptionItem) -> NSImage? {
        switch session.target {
        case .harness(let harness):
            return model.skinOptionThumbnail(for: option, harness: harness)
        case .orcaBot(let botId):
            return model.skinOptionThumbnail(for: option, orcaBotId: botId)
        }
    }
}

private struct ConfirmationSheet: View {
    @ObservedObject var model: SettingsModel
    let dialog: ConfirmationDialogKind

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 12) {
            switch dialog {
            case .uninstallAllIntegrations(let affectedPaths):
                Text(SettingsStrings.confirmUninstallAllTitle(lang))
                    .font(.title3.weight(.semibold))
                Text(SettingsStrings.confirmUninstallAllBody(lang))
                    .font(.callout)
                    .foregroundColor(SettingsPalette.secondaryText)
                if !affectedPaths.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(affectedPaths, id: \.self) { path in
                            Text(path)
                                .font(.caption.monospaced())
                                .foregroundColor(SettingsPalette.secondaryText)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                }
                HStack {
                    Button(SettingsStrings.cancel(lang)) {
                        model.dispatch(.cancelConfirmationDialog)
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(SettingsStrings.uninstallAll(lang), role: .destructive) {
                        model.dispatch(.confirmUninstallAll)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

            case .resetAllState:
                Text(SettingsStrings.confirmResetTitle(lang))
                    .font(.title3.weight(.semibold))
                Text(SettingsStrings.confirmResetBody(lang))
                    .font(.callout)
                    .foregroundColor(SettingsPalette.secondaryText)
                HStack {
                    Button(SettingsStrings.cancel(lang)) {
                        model.dispatch(.cancelConfirmationDialog)
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(SettingsStrings.resetState(lang), role: .destructive) {
                        model.dispatch(.confirmResetAllState)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

            case .configFieldDocs:
                Text(SettingsStrings.configFieldDocsTitle(lang))
                    .font(.title3.weight(.semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(SettingsConfigFieldDoc.allFields(language: lang)) { field in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(field.key)
                                        .font(.system(.callout, design: .monospaced).weight(.medium))
                                    Text(field.typeText)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(SettingsPalette.secondaryText)
                                    Spacer()
                                    Text(field.defaultText)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(SettingsPalette.secondaryText)
                                }
                                Text(field.description)
                                    .font(.caption)
                                    .foregroundColor(SettingsPalette.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 7)
                            Divider()
                        }
                    }
                }
                .frame(minHeight: 240, maxHeight: 360)

                HStack {
                    if let openDocs = model.dependencies.onOpenConfigDocs {
                        Button(SettingsStrings.openLocalConfigDocs(lang)) {
                            _ = openDocs()
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                    Button(SettingsStrings.done(lang)) {
                        model.dispatch(.cancelConfirmationDialog)
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(18)
        .frame(width: dialog == .configFieldDocs ? 620 : 440)
    }
}
