import AppKit
import Defaults
import KeyboardShortcuts
import os

/// Handles app lifecycle, permission checks, and global shortcut registration.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let migrationLogger = Logger(subsystem: "com.nahida.MoePeek", category: "Migration")
    // registry must be available before applicationDidFinishLaunching because
    // SwiftUI evaluates MoePeekApp.body (which reads registry) during app init.
    lazy var registry = TranslationProviderRegistry.builtIn()
    lazy var ttsRegistry = TTSProviderRegistry.builtIn()
    lazy var ttsCoordinator = TTSCoordinator(registry: ttsRegistry)
    var coordinator: TranslationCoordinator!
    var panelController: PopupPanelController!
    var permissionManager: PermissionManager!
    var onboardingController: OnboardingWindowController!
    var selectionMonitor: SelectionMonitor!
    var triggerIconController: TriggerIconController!
    var screenshotOverlayCoordinator: ScreenshotTranslationOverlayCoordinator!
    lazy var screenshotOverlayController = TranslationOverlayController()
    lazy var capturePanelController = CapturePanelController()
    lazy var copyToastController = CopyToastController()
    lazy var updaterController = UpdaterController()
    var settingsController: SettingsWindowController!
    private var smartTranslationTask: Task<Void, Never>?
    private var smartTranslationTaskID: UUID?
    private var screenshotOCRTask: Task<Void, Never>?
    private var screenshotOCRTaskID: UUID?

    func applicationDidFinishLaunching(_: Notification) {
        applyLanguageOverride()

        // Migrate old settings to new namespaced keys (one-time)
        migrateDefaults()

        // Vision's first recognition loads its model; do it now rather than during a capture.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            ScreenCaptureOCR.warmUp()
        }

        permissionManager = PermissionManager()
        coordinator = TranslationCoordinator(permissionManager: permissionManager, registry: registry)
        screenshotOverlayCoordinator = ScreenshotTranslationOverlayCoordinator(
            permissionManager: permissionManager,
            registry: registry
        )
        screenshotOverlayController.onFeedback = { [weak self] feedback in
            self?.copyToastController.show(message: feedback.message)
        }
        screenshotOverlayController.onDismiss = { [weak self] in
            self?.cancelScreenshotOCR()
        }
        settingsController = SettingsWindowController(
            registry: registry,
            ttsRegistry: ttsRegistry,
            ttsCoordinator: ttsCoordinator,
            updaterController: updaterController
        )
        panelController = PopupPanelController(
            coordinator: coordinator,
            ttsCoordinator: ttsCoordinator,
            settingsController: settingsController
        )
        onboardingController = OnboardingWindowController(permissionManager: permissionManager, registry: registry)
        selectionMonitor = SelectionMonitor()
        triggerIconController = TriggerIconController()
        // Apply dock visibility — always set explicitly because macOS may cache
        // .regular from a previous session, ignoring LSUIElement on relaunch.
        NSApp.setActivationPolicy(Defaults[.showInDock] ? .regular : .accessory)

        setupShortcuts()
        setupSelectionMonitor()

        // Show onboarding on first launch; returning users start silently as a menu bar app.
        if !Defaults[.hasCompletedOnboarding] {
            // Delay to let SwiftUI finish scene setup; async alone is insufficient.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.onboardingController.showWindow()
            }
        } else if !permissionManager.allPermissionsGranted {
            // Permissions lost after update — show a simplified recovery prompt.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.onboardingController.showPermissionRecovery()
            }
        }
        if !permissionManager.allPermissionsGranted {
            permissionManager.startPolling()
        }
    }

    // MARK: - URL Scheme Handler

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme == "mopeek", url.host == "translate" else { continue }
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let text = components.queryItems?.first(where: { $0.name == "text" })?.value,
                  !text.isEmpty
            else { continue }

            cancelSmartTranslation()
            coordinator.translate(text)
            if case .idle = coordinator.phase { continue }
            panelController.showAtCursor()
        }
    }

    // MARK: - Language Override

    private func applyLanguageOverride() {
        let language = Defaults[.appLanguage]
        if language == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    // MARK: - Migration

    private func migrateDefaults() {
        migrateV1ProviderSettings()
        migrateV2KeychainToDefaults()
        migrateV3RemovedProviders()
        migrateV4PopupPositionKeys()
    }

    /// V4: Earlier builds of the remember-position feature stored the panel's bottom-left
    /// origin under `popupLastOriginX/Y`. We now persist the top-left corner under
    /// `popupLastTopLeftX/Y` so the visual position survives size changes. Convert any
    /// existing bottom-left value to top-left using the current default panel height as
    /// the best available approximation, then clear the legacy keys. If the saved flag is
    /// set but neither new nor old keys carry data, clear the flag so the panel falls back
    /// to cursor/center instead of opening at (0,0).
    private func migrateV4PopupPositionKeys() {
        let migrationKey = "hasMigratedPopupPositionToTopLeft"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        let ud = UserDefaults.standard
        let oldX = ud.object(forKey: "popupLastOriginX") as? Double
        let oldY = ud.object(forKey: "popupLastOriginY") as? Double

        if let oldX, let oldY {
            let height = Double(Defaults[.popupDefaultHeight])
            Defaults[.popupLastTopLeftX] = oldX
            Defaults[.popupLastTopLeftY] = oldY + height
            ud.removeObject(forKey: "popupLastOriginX")
            ud.removeObject(forKey: "popupLastOriginY")
        } else if Defaults[.popupHasSavedPosition],
                  Defaults[.popupLastTopLeftX] == 0,
                  Defaults[.popupLastTopLeftY] == 0 {
            Defaults[.popupHasSavedPosition] = false
        }

        UserDefaults.standard.set(true, forKey: migrationKey)
    }

    /// V1: Migrate old flat keys to namespaced provider keys.
    private func migrateV1ProviderSettings() {
        let migrationKey = "hasCompletedProviderMigration"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        // Migrate OpenAI settings to namespaced keys
        let oldBaseURL = Defaults.Key<String>("openAIBaseURL", default: "https://api.openai.com/v1")
        let oldModel = Defaults.Key<String>("openAIModel", default: "gpt-4o-mini")
        let oldPrompt = Defaults.Key<String>(
            "systemPromptTemplate",
            default: "Translate the following text to {targetLang}. Only output the translation, nothing else."
        )

        let newBaseURL = Defaults.Key<String>("provider_openai_baseURL", default: "https://api.openai.com/v1")
        let newModel = Defaults.Key<String>("provider_openai_model", default: "gpt-4o-mini")
        let newPrompt = Defaults.Key<String>(
            "provider_openai_systemPrompt",
            default: "Translate the following text to {targetLang}. Only output the translation, nothing else."
        )
        let newApiKey = Defaults.Key<String>("provider_openai_apiKey", default: "")

        // Only migrate if old keys have non-default values
        if UserDefaults.standard.object(forKey: "openAIBaseURL") != nil {
            Defaults[newBaseURL] = Defaults[oldBaseURL]
        }
        if UserDefaults.standard.object(forKey: "openAIModel") != nil {
            Defaults[newModel] = Defaults[oldModel]
        }
        if UserDefaults.standard.object(forKey: "systemPromptTemplate") != nil {
            Defaults[newPrompt] = Defaults[oldPrompt]
        }

        // Migrate Keychain API key directly to Defaults. A read failure must not delete the old key
        // or mark the migration complete; otherwise a transient keychain error loses the credential.
        var keychainReadyToDelete = true
        switch KeychainHelper.loadResult(key: "openai_api_key") {
        case let .value(oldApiKey):
            if !oldApiKey.isEmpty, Defaults[newApiKey].isEmpty {
                Defaults[newApiKey] = oldApiKey
            }
        case .notFound:
            break
        case let .failure(status):
            keychainReadyToDelete = false
            Self.migrationLogger.error("V1 keychain read failed status=\(status)")
        }

        // Migrate preferredService to enabledProviders
        if let preferred = UserDefaults.standard.string(forKey: "preferredService") {
            var enabled: Set<String> = []
            if preferred == "apple" {
                enabled = ["apple"]
            } else {
                enabled = ["openai"]
            }
            Defaults[.enabledProviders] = enabled
        }

        // Clean up migrated preferences; the keychain item is removed only after a successful read.
        for oldKey in ["openAIBaseURL", "openAIModel", "systemPromptTemplate", "preferredService"] {
            UserDefaults.standard.removeObject(forKey: oldKey)
        }
        if keychainReadyToDelete, KeychainHelper.delete(key: "openai_api_key") {
            UserDefaults.standard.set(true, forKey: migrationKey)
        } else {
            Self.migrationLogger.error("V1 migration deferred: keychain cleanup not confirmed")
        }
    }

    /// V2: Migrate API keys from Keychain to Defaults for users who already completed V1 migration.
    private func migrateV2KeychainToDefaults() {
        let migrationKey = "hasCompletedKeychainToDefaultsMigration"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        let keychainKey = "provider.openai.apiKey"
        let defaultsKey = Defaults.Key<String>("provider_openai_apiKey", default: "")

        switch KeychainHelper.loadResult(key: keychainKey) {
        case let .value(apiKey):
            if !apiKey.isEmpty, Defaults[defaultsKey].isEmpty {
                Defaults[defaultsKey] = apiKey
            }
            if KeychainHelper.delete(key: keychainKey) {
                UserDefaults.standard.set(true, forKey: migrationKey)
            } else {
                Self.migrationLogger.error("V2 migration deferred: keychain delete failed")
            }
        case .notFound:
            UserDefaults.standard.set(true, forKey: migrationKey)
        case let .failure(status):
            Self.migrationLogger.error("V2 keychain read failed status=\(status)")
        }
    }

    /// V3: Remove provider IDs that no longer exist; fall back to default if none remain.
    private func migrateV3RemovedProviders() {
        let removedIDs: Set<String> = ["groq", "github-models"]
        var enabled = Defaults[.enabledProviders]
        let needsMigration = !enabled.isDisjoint(with: removedIDs)
        if needsMigration {
            enabled.subtract(removedIDs)
            if enabled.isEmpty {
                enabled = ["google"]
            }
            Defaults[.enabledProviders] = enabled
        }

        // Clean up orphaned Defaults keys for removed providers
        let suffixes = ["baseURL", "model", "systemPrompt", "apiKey"]
        for id in removedIDs {
            for suffix in suffixes {
                UserDefaults.standard.removeObject(forKey: "provider_\(id)_\(suffix)")
            }
        }
    }

    // MARK: - Shortcuts

    func performSmartTranslation() {
        let previousTask = smartTranslationTask
        previousTask?.cancel()

        let taskID = UUID()
        smartTranslationTaskID = taskID
        smartTranslationTask = Task { @MainActor [weak self] in
            // ClipboardGrabber restores the pasteboard during cancellation cleanup, so the next
            // invocation must not capture its snapshot until that cleanup has fully completed.
            if let previousTask {
                await previousTask.value
            }

            guard let self else { return }
            defer {
                if self.smartTranslationTaskID == taskID {
                    self.smartTranslationTask = nil
                    self.smartTranslationTaskID = nil
                }
            }

            guard !Task.isCancelled else { return }
            let result = await self.coordinator.translateSmart()
            guard !Task.isCancelled else { return }
            switch result {
            case .selection, .clipboard:
                self.panelController.showAtCursor()
            case .manualInput:
                self.panelController.showAtScreenCenter()
            case .cancelled:
                break
            }
        }
    }

    func cancelSmartTranslation() {
        smartTranslationTask?.cancel()
    }

    /// Screenshot OCR entry used by the global shortcut and the menu bar item.
    /// Defaults to in-place overlay (translations painted on the shot); the classic
    /// multi-provider popup remains available when the overlay preference is off.
    func performScreenshotOCR() {
        let previousTask = screenshotOCRTask
        previousTask?.cancel()
        let taskID = UUID()
        screenshotOCRTaskID = taskID
        screenshotOCRTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.cancelSmartTranslationAndWait()
            if let previousTask { await previousTask.value }
            defer {
                if self.screenshotOCRTaskID == taskID {
                    self.screenshotOCRTask = nil
                    self.screenshotOCRTaskID = nil
                }
            }
            guard !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
            if Defaults[.ocrInPlaceOverlay] {
                await self.runInPlaceScreenshotOCR(taskID: taskID)
            } else {
                let outcome = await self.coordinator.ocrAndTranslate()
                guard !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                if outcome.shouldPresent {
                    self.panelController.showAtCursor()
                }
            }
        }
    }

    /// Closing the overlay cancels the OCR/translation task that owns it.
    private func cancelScreenshotOCR() {
        screenshotOCRTask?.cancel()
        screenshotOCRTaskID = nil
    }

    private func runInPlaceScreenshotOCR(taskID: UUID) async {
        // Overlay owns the screen after capture; clear any existing popup first.
        if panelController.isVisible {
            panelController.dismiss()
        }

        let outcome = await screenshotOverlayCoordinator.run(
            onPlacement: { [weak self] rect in
                guard let self, !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                self.screenshotOverlayController.setPlacement(rect)
            },
            onOriginal: { [weak self] image in
                guard let self, !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                self.screenshotOverlayController.showOriginal(
                    image: image,
                    statusText: String(localized: "Translating…")
                )
            },
            onLayout: { [weak self] spans in
                guard let self, !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                self.screenshotOverlayController.setSpans(spans)
            },
            onTranslated: { [weak self] image in
                guard let self, !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                // Progressive paints: replace the bitmap, keep the toolbar and annotations.
                self.screenshotOverlayController.updateImage(image, keepStatus: true)
            },
            onStatus: { [weak self] status, isComplete in
                guard let self, !Task.isCancelled, self.screenshotOCRTaskID == taskID else { return }
                self.screenshotOverlayController.updateStatus(status, isComplete: isComplete)
            }
        )

        guard !Task.isCancelled, screenshotOCRTaskID == taskID else { return }
        switch outcome {
        case .shown:
            break
        case .cancelled:
            screenshotOverlayController.dismiss()
        case let .failed(message):
            screenshotOverlayController.dismiss()
            copyToastController.show(message: message)
        }
    }

    /// Capture a region and do what the user chose: recognize the text, or copy the image itself.
    func performQuickCapture() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.cancelSmartTranslationAndWait()
            guard !Task.isCancelled else { return }

            switch Defaults[.captureAction] {
            case .panel:
                await self.showCapturePanel()
            case .ocrToClipboard:
                await self.captureTextToClipboard()
            case .imageToClipboard:
                await self.captureImageToClipboard()
            }
        }
    }

    private func showCapturePanel() async {
        do {
            let shot = try await ScreenCaptureOCR.captureRegion()
            capturePanelController.onFeedback = { [weak self] feedback in
                self?.copyToastController.show(message: feedback.message)
            }
            capturePanelController.present(image: shot.image, at: shot.rect)
        } catch OCRError.captureCancelled {
            // The user backed out of the selection.
        } catch {
            copyToastController.show(message: error.localizedDescription)
        }
    }

    private func captureTextToClipboard() async {
        switch await coordinator.ocrToClipboard() {
        case .copied:
            copyToastController.show(message: String(localized: "Copied"))
        case .failed:
            if let message = coordinator.globalError, !message.isEmpty {
                copyToastController.show(message: message)
            }
        case .cancelled:
            break
        }
    }

    private func captureImageToClipboard() async {
        do {
            let shot = try await ScreenCaptureOCR.captureRegion()
            let rep = NSBitmapImageRep(cgImage: shot.image)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                copyToastController.show(message: String(localized: "Could not encode the image"))
                return
            }
            guard ClipboardWriter.writeData(data, type: .png) else {
                copyToastController.show(message: String(localized: "Could not copy to clipboard"))
                return
            }
            copyToastController.show(message: String(localized: "Copied image"))
        } catch OCRError.captureCancelled {
            // The user backed out of the selection.
        } catch {
            copyToastController.show(message: error.localizedDescription)
        }
    }

    /// Silent OCR: copy recognized text to the clipboard; confirm with a small toast.
    func performSilentOCR() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.cancelSmartTranslationAndWait()
            guard !Task.isCancelled else { return }
            switch await self.coordinator.ocrToClipboard() {
            case .copied:
                self.copyToastController.show(message: String(localized: "Copied"))
            case .failed:
                self.panelController.showAtCursor()
            case .cancelled:
                break
            }
        }
    }

    @discardableResult
    func cancelSmartTranslationAndWait() async -> Bool {
        await SmartTranslationTaskCleanup.cancelAndWait(smartTranslationTask)
    }

    private func setupShortcuts() {
        KeyboardShortcuts.onKeyUp(for: .smartTranslation) { [weak self] in
            self?.performSmartTranslation()
        }

        KeyboardShortcuts.onKeyUp(for: .translateSelection) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.cancelSmartTranslationAndWait()
                let outcome = await self.coordinator.translateSelection()
                if outcome.shouldPresent {
                    self.panelController.showAtCursor()
                }
            }
        }

        KeyboardShortcuts.onKeyUp(for: .ocrScreenshot) { [weak self] in
            self?.performScreenshotOCR()
        }

        KeyboardShortcuts.onKeyUp(for: .silentOCR) { [weak self] in
            self?.performSilentOCR()
        }

        KeyboardShortcuts.onKeyUp(for: .quickCapture) { [weak self] in
            self?.performQuickCapture()
        }

        KeyboardShortcuts.onKeyUp(for: .inputTranslation) { [weak self] in
            guard let self else { return }
            self.cancelSmartTranslation()
            Task { @MainActor in
                self.coordinator.prepareInputMode()
                self.panelController.showAtScreenCenter()
            }
        }

        KeyboardShortcuts.onKeyUp(for: .clipboardTranslation) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.cancelSmartTranslationAndWait()
                await self.coordinator.translateClipboard()
                self.panelController.showAtCursor()
            }
        }
    }

    // MARK: - Selection Monitor

    private func setupSelectionMonitor() {
        selectionMonitor.shouldSkipClipboardAccess = { [weak self] in
            self?.smartTranslationTask != nil
        }

        selectionMonitor.onTextSelected = { [weak self] text, point in
            guard let self, !self.panelController.isVisible else { return }
            self.triggerIconController.show(text: text, near: point)
        }

        selectionMonitor.onMouseDown = { [weak self] _ in
            guard let self, self.triggerIconController.isVisible else { return }
            self.triggerIconController.dismissSilently()
        }

        triggerIconController.onTranslateRequested = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                await self.cancelSmartTranslationAndWait()
                await self.coordinator.translateTriggeredSelection(text)
                if case .idle = self.coordinator.phase { return }
                self.panelController.showAtCursor()
            }
        }

        triggerIconController.onDismissed = { [weak self] in
            self?.selectionMonitor.suppressBriefly()
        }

        panelController.onDismiss = { [weak self] in
            self?.selectionMonitor.suppressBriefly()
            if self?.triggerIconController.isVisible == true {
                self?.triggerIconController.dismiss()
            }
        }

        selectionMonitor.start()
    }
}
