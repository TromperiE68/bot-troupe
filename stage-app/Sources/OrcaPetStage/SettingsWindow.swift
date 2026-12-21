import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore
import SwiftUI

// MARK: - Single-Window AppKit Host Controller

@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public nonisolated static let defaultWindowSize = CGSize(width: 760, height: 590)

    public let model: SettingsModel
    /// Optional hook invoked from `windowShouldClose(_:)` so the app lifecycle can stay synchronized.
    public var onShouldClose: (() -> Bool)?
    private let hostingController: NSHostingController<SettingsRootView>
    private var keyMonitor: Any?

    public init(model: SettingsModel) {
        self.model = model
        let rootView = SettingsRootView(model: model)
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
        window.minSize = NSSize(width: 680, height: 420)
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
        removeKeyboardShortcutsMonitor()
        window?.orderOut(nil)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        let decision = SettingsWindowClosePolicy.evaluate(
            windowIsVisible: { sender.isVisible },
            onShouldClose: onShouldClose
        )
        if decision.shouldRemoveKeyMonitor {
            removeKeyboardShortcutsMonitor()
        }
        return decision.shouldClose
    }

    public func windowWillClose(_ notification: Notification) {
        removeKeyboardShortcutsMonitor()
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
            guard let self, let window = self.window, window.isKeyWindow else {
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
                if self.model.state.integrationPreview != nil {
                    self.model.dispatch(.cancelIntegrationPreview)
                    return nil
                }
                if self.model.state.skinPickerHarness != nil {
                    self.model.dispatch(.closeSkinPicker)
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
        let rootView = SettingsRootView(model: model)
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

// MARK: - Root SwiftUI View

struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let lang = model.state.language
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
                        PetsTabView(model: model)
                    case .behavior:
                        BehaviorTabView(model: model)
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
        .frame(minWidth: 680, minHeight: 420)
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
                get: { model.state.skinPickerHarness != nil },
                set: { presented in
                    if !presented { model.dispatch(.closeSkinPicker) }
                }
            )
        ) {
            if let harness = model.state.skinPickerHarness {
                SkinPickerSheet(model: model, harness: harness)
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
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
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
            .controlSize(.small)
            .fixedSize()
        case .copyDiagnostics:
            Button(SettingsStrings.copyDiagnostics(lang)) {
                model.dispatch(.copyDiagnostics)
            }
            .controlSize(.small)
            .fixedSize()
        case .recheckIntegration(let harness):
            Button(SettingsStrings.recheck(lang)) {
                model.dispatch(.requestIntegrationPreview(harness: harness, operation: .install))
            }
            .controlSize(.small)
            .fixedSize()
        case .retryLoginItem:
            Button(SettingsStrings.recheck(lang)) {
                model.refresh()
            }
            .controlSize(.small)
            .fixedSize()
        case .reviewPendingTTS:
            Button(SettingsStrings.ttsConfirmTitle(lang)) {
                model.dispatch(.selectTab(.behavior))
            }
            .controlSize(.small)
            .fixedSize()
        }
    }
}

// MARK: - Tab 1: Pets (Detected-First, Equal-Height Grid, Single Prominent Action, Inline Orca)

private struct PetsTabView: View {
    @ObservedObject var model: SettingsModel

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

            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 10) {
                ForEach(0..<((cards.count + 1) / 2), id: \.self) { rowIndex in
                    let leftIdx = rowIndex * 2
                    let rightIdx = leftIdx + 1
                    GridRow {
                        HarnessToolCard(
                            model: model,
                            card: cards[leftIdx],
                            isProminentAction: cards[leftIdx].harness == prominentCardHarness
                        )
                        if rightIdx < cards.count {
                            HarnessToolCard(
                                model: model,
                                card: cards[rightIdx],
                                isProminentAction: cards[rightIdx].harness == prominentCardHarness
                            )
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity, minHeight: 1)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }

            if let orca = model.state.orcaCard {
                OrcaInlineCard(model: model, orca: orca)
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
    @ObservedObject var model: SettingsModel
    let card: HarnessCardViewState
    let isProminentAction: Bool

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    model.openSkinPicker(for: card.harness)
                } label: {
                    thumbnailView
                }
                .buttonStyle(.plain)
                .help(SettingsStrings.skinButton(lang))
                .accessibilityLabel("\(card.displayName) \(SettingsStrings.skinButton(lang))")
                .accessibilityValue(card.assignedPetName)

                VStack(alignment: .leading, spacing: 3) {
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

            if let hint = inlineHint {
                Text(hint)
                    .font(.caption2)
                    .foregroundColor(card.harness == .codex ? .orange : SettingsPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 2)

            HStack(alignment: .center, spacing: 8) {
                primaryButton

                Button(SettingsStrings.skinButton(lang)) {
                    model.openSkinPicker(for: card.harness)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .accessibilityValue(card.assignedPetName)

                Spacer()

                overflowMenu(lang: lang)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, minHeight: 98, maxHeight: .infinity, alignment: .topLeading)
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

    /// Only surface Codex `/hooks` after writing (waiting for handshake) and DSH bridge only when action is needed.
    private var inlineHint: String? {
        if card.harness == .codex {
            return card.trustInstruction
        }
        if card.harness == .deepseekHarness, card.bridgeDetected != true {
            return card.bridgeNote
        }
        return nil
    }

    @ViewBuilder
    private var thumbnailView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(SettingsPalette.windowBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                )
            if let nsImage = model.currentThumbnail(for: card.harness) {
                Image(nsImage: nsImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 38, height: 38)
            } else {
                Circle()
                    .fill(Color.accentColor.opacity(0.25))
                    .frame(width: 24, height: 24)
            }
        }
        .frame(width: 44, height: 44)
    }

    @ViewBuilder
    private var primaryButton: some View {
        if card.connection.state == .error {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .controlSize(.small)
            .fixedSize()
        } else if isProminentAction {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
        } else {
            Button(card.primaryActionTitle) {
                model.dispatch(.requestIntegrationPreview(harness: card.harness, operation: .install))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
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
    }
}

private struct OrcaInlineCard: View {
    @ObservedObject var model: SettingsModel
    let orca: OrcaCardViewState

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(
                isExpanded: Binding(
                    get: { model.state.orcaExpanded },
                    set: { expanded in
                        if expanded != model.state.orcaExpanded {
                            model.dispatch(.toggleOrcaExpanded)
                        }
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    Divider()
                    Toggle(
                        SettingsStrings.orcaSplitBots(lang),
                        isOn: Binding(
                            get: { model.state.orcaSplitNamedBots },
                            set: { model.dispatch(.setOrcaSplitNamedBots($0)) }
                        )
                    )
                    if orca.namedBots.isEmpty {
                        Text(SettingsStrings.orcaNamedBotsEmpty(lang))
                            .font(.caption)
                            .foregroundColor(SettingsPalette.secondaryText)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(orca.namedBots, id: \.botId) { bot in
                                HStack {
                                    Text(bot.displayName)
                                        .font(.callout)
                                    Spacer()
                                    Text(bot.assignedPetName)
                                        .font(.caption)
                                        .foregroundColor(SettingsPalette.secondaryText)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(orca.connection.isHandshakeVerified ? Color.green : SettingsPalette.secondaryText)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Orca")
                        .font(.headline)
                    Text(orca.statusText)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                    Spacer()
                }
            }
        }
        .padding(12)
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

// MARK: - Tab 2: Behavior (Strictly 4 Controls, Razor-Aligned Left Edges)

private struct BehaviorTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let lang = model.state.language
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 14) {
            // 1. Appear: follow AI apps vs always on desktop
            GridRow(alignment: .center) {
                Text(SettingsStrings.displayLabel(lang))
                    .font(.body)
                    .frame(minWidth: 112, alignment: .trailing)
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
                    .frame(minWidth: 112, alignment: .trailing)
                HStack(spacing: 16) {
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
                    .frame(minWidth: 112, alignment: .trailing)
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
                                .frame(minWidth: 260, maxWidth: 420)
                                .onSubmit {
                                    model.dispatch(.saveCustomVoice)
                                }
                                .accessibilityLabel(SettingsStrings.customVoicePlaceholder(lang))

                                Button(SettingsStrings.saveCustomVoice(lang)) {
                                    model.dispatch(.saveCustomVoice)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .fixedSize()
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

            // 4. Launch at login
            GridRow(alignment: .top) {
                Text(SettingsStrings.launchAtLoginLabel(lang))
                    .font(.body)
                    .frame(minWidth: 112, alignment: .trailing)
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
                        Text(SettingsStrings.launchAtLoginNotFound(lang))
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
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(pending.validationError != nil || pending.displayedRevision == nil)

                Button(SettingsStrings.ttsRemoveCommand(lang), role: .destructive) {
                    model.dispatch(.removePendingTTSCommand)
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(12)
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

// MARK: - Tab 3: Advanced (5 Compact Rows + Built-in Bilingual Field Reference)

private struct AdvancedTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let lang = model.state.language
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingsStrings.openConfig(lang))
                        .font(.body)
                    Text(model.state.configPathDisplay)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
                Button(SettingsStrings.configFieldDocs(lang)) {
                    model.dispatch(.openConfigFieldDocs)
                }
                .controlSize(.small)
                .fixedSize()

                Button(lang == .zh ? "打开" : "Open") {
                    model.dispatch(.openConfigFile)
                }
                .controlSize(.small)
                .frame(minWidth: 56)
                .fixedSize()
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

    private func actionRow(
        title: String,
        subtitle: String?,
        buttonTitle: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(SettingsPalette.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button(buttonTitle, role: isDestructive ? .destructive : nil, action: action)
                .controlSize(.small)
                .frame(minWidth: 56)
                .fixedSize()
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
    let harness: HarnessID

    private let gridColumns = [
        GridItem(.adaptive(minimum: 112), spacing: 10)
    ]

    var body: some View {
        let lang = model.state.language
        VStack(alignment: .leading, spacing: 14) {
            Text(SettingsStrings.skinPickerTitle(harnessName: harness.displayName, lang: lang))
                .font(.title3.weight(.semibold))

            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(model.state.skinOptions) { option in
                        Button {
                            model.dispatch(.selectSkin(harness: harness, packId: option.packIdForIntent))
                        } label: {
                            VStack(spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(SettingsPalette.windowBackground)
                                        .frame(width: 72, height: 72)
                                    if let img = model.skinOptionThumbnail(for: option, harness: harness) {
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
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(SettingsPalette.cardBackground)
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
                        .accessibilityLabel(option.displayName)
                        .accessibilityAddTraits(option.isSelected ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 200, maxHeight: 340)

            HStack {
                Spacer()
                Button(SettingsStrings.done(lang)) {
                    model.dispatch(.closeSkinPicker)
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 520)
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
