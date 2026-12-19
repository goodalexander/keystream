import AppKit
import KeyStreamASR
import KeyStreamCore
import ServiceManagement

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu: NSMenu

    private let permissions: MacPermissionsService
    private let coordinator: DictationCoordinator
    private let engine: MoonshineEngine
    private let audioCapture: MacAudioCaptureService
    private let hotkeyMonitor: HotkeyMonitor
    private let preferencesStore: PreferencesStore

    private var settings: KeyStreamSettings
    private var cachedHistory: [TranscriptHistoryEntry] = []
    private var cachedDevices: [AudioInputDevice] = []
    private var cachedModelInstalled: Bool = false
    private var cachedModelLoaded: Bool = false
    private var isSecureInputActive: Bool = false
    private var isDownloadingModel: Bool = false

    private let onOpenOnboarding: () -> Void
    private let onQuit: () -> Void

    init(
        permissions: MacPermissionsService,
        coordinator: DictationCoordinator,
        engine: MoonshineEngine,
        audioCapture: MacAudioCaptureService,
        hotkeyMonitor: HotkeyMonitor,
        preferencesStore: PreferencesStore,
        initialSettings: KeyStreamSettings,
        onOpenOnboarding: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.menu = NSMenu()
        self.permissions = permissions
        self.coordinator = coordinator
        self.engine = engine
        self.audioCapture = audioCapture
        self.hotkeyMonitor = hotkeyMonitor
        self.preferencesStore = preferencesStore
        self.settings = initialSettings
        self.onOpenOnboarding = onOpenOnboarding
        self.onQuit = onQuit
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        refreshStatusIcon()
    }

    func updateSecureInputStatus(_ active: Bool) {
        if isSecureInputActive != active {
            isSecureInputActive = active
            refreshStatusIcon()
        }
    }

    func updateSettings(_ newSettings: KeyStreamSettings) {
        self.settings = newSettings
        refreshStatusIcon()
    }

    func refreshStatusIcon() {
        let perm = permissions.snapshot()
        let symbolName: String
        let tooltip: String
        if !perm.microphoneGranted || !perm.inputMonitoringGranted {
            symbolName = "exclamationmark.triangle"
            tooltip = "KeyStream — Permissions required"
        } else if isSecureInputActive {
            symbolName = "pause.circle"
            tooltip = "KeyStream — Paused (macOS Secure Input active)"
        } else {
            symbolName = "waveform"
            tooltip = "KeyStream — Hold \(settings.pttKey.shortSymbol) to dictate"
        }

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
            image?.isTemplate = true
            button.image = image
            button.toolTip = tooltip
        }
    }

    func refreshAsyncCaches() {
        Task {
            cachedHistory = await coordinator.history.allEntries()
            cachedDevices = await audioCapture.availableInputDevices()
            cachedModelInstalled = await engine.isModelInstalled
            cachedModelLoaded = await engine.isLoaded
            refreshStatusIcon()
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        let perm = permissions.snapshot()
        isSecureInputActive = perm.secureInputActive
        refreshStatusIcon()
        rebuildMenu(permissions: perm)
        refreshAsyncCaches()
    }

    private func rebuildMenu(permissions perm: PermissionSnapshot) {
        menu.removeAllItems()

        // Status Header
        let statusText: String
        if !perm.inputMonitoringGranted {
            statusText = "Input Monitoring required (open Setup)"
        } else if !perm.microphoneGranted {
            statusText = "Microphone permission required"
        } else if !cachedModelInstalled {
            statusText = isDownloadingModel ? "Downloading Moonshine v2 Small…" : "Model not downloaded"
        } else if perm.secureInputActive {
            statusText = "Paused · Secure Input active (disable Secure Keyboard Entry in Terminal)"
        } else {
            let memTag = cachedModelLoaded ? "loaded" : "idle, unloaded"
            statusText = "Ready · Hold \(settings.pttKey.shortSymbol) · Moonshine Small (\(memTag))"
        }
        let headerItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        // Recent Session Transcripts (RAM Only)
        let historyMenu = NSMenu()
        if cachedHistory.isEmpty {
            let emptyItem = NSMenuItem(title: "No dictations this session", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            historyMenu.addItem(emptyItem)
        } else {
            for entry in cachedHistory {
                let item = NSMenuItem(
                    title: "\(entry.preview) (\(entry.wordCount)w)",
                    action: #selector(copyHistoryItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.id
                historyMenu.addItem(item)
            }
            historyMenu.addItem(.separator())
            let clearItem = NSMenuItem(title: "Clear Session History", action: #selector(clearHistory), keyEquivalent: "")
            clearItem.target = self
            historyMenu.addItem(clearItem)
        }
        let historyParent = NSMenuItem(title: "Recent Session Transcripts (Memory Only)", action: nil, keyEquivalent: "")
        historyParent.submenu = historyMenu
        menu.addItem(historyParent)
        menu.addItem(.separator())

        // Push-to-Talk Key submenu
        let keyMenu = NSMenu()
        let bindItem = NSMenuItem(title: "Press Modifier Key to Bind…", action: #selector(startInteractiveBind), keyEquivalent: "")
        bindItem.target = self
        keyMenu.addItem(bindItem)
        keyMenu.addItem(.separator())
        for binding in PTTKeyBinding.allCases {
            let item = NSMenuItem(title: binding.displayName, action: #selector(selectPTTKey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = binding.rawValue
            item.state = (settings.pttKey == binding) ? .on : .off
            keyMenu.addItem(item)
        }
        let keyParent = NSMenuItem(title: "Push-to-Talk Key: \(settings.pttKey.shortSymbol)", action: nil, keyEquivalent: "")
        keyParent.submenu = keyMenu
        menu.addItem(keyParent)

        // Microphone Input submenu
        let micMenu = NSMenu()
        let btItem = NSMenuItem(
            title: MicPreference.builtInWhenBluetoothOutput.displayName,
            action: #selector(selectBuiltInWhenBT),
            keyEquivalent: ""
        )
        btItem.target = self
        btItem.state = (settings.micPreference == .builtInWhenBluetoothOutput) ? .on : .off
        micMenu.addItem(btItem)

        let sysItem = NSMenuItem(
            title: MicPreference.systemDefault.displayName,
            action: #selector(selectSystemDefaultMic),
            keyEquivalent: ""
        )
        sysItem.target = self
        sysItem.state = (settings.micPreference == .systemDefault) ? .on : .off
        micMenu.addItem(sysItem)

        if !cachedDevices.isEmpty {
            micMenu.addItem(.separator())
            for dev in cachedDevices {
                let item = NSMenuItem(title: dev.name, action: #selector(selectSpecificMic(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dev
                if case let .deviceUID(uid, _) = settings.micPreference, uid == dev.id {
                    item.state = .on
                }
                micMenu.addItem(item)
            }
        }
        let micParent = NSMenuItem(title: "Microphone Input", action: nil, keyEquivalent: "")
        micParent.submenu = micMenu
        menu.addItem(micParent)

        // Clipboard Privacy submenu
        let clipMenu = NSMenu()
        let localOnlyItem = NSMenuItem(
            title: "Local Mac Only (Block Universal Clipboard)",
            action: #selector(toggleLocalClipboardOnly),
            keyEquivalent: ""
        )
        localOnlyItem.target = self
        localOnlyItem.state = settings.localClipboardOnly ? .on : .off
        clipMenu.addItem(localOnlyItem)

        let concealItem = NSMenuItem(
            title: "Conceal From Clipboard Managers",
            action: #selector(toggleConcealClipboard),
            keyEquivalent: ""
        )
        concealItem.target = self
        concealItem.state = settings.concealFromClipboardManagers ? .on : .off
        clipMenu.addItem(concealItem)

        let clipParent = NSMenuItem(title: "Clipboard Privacy", action: nil, keyEquivalent: "")
        clipParent.submenu = clipMenu
        menu.addItem(clipParent)

        // Idle Unload submenu
        let unloadMenu = NSMenu()
        for option in IdleUnloadOption.allCases {
            let item = NSMenuItem(title: option.displayName, action: #selector(selectIdleUnload(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.rawValue
            item.state = (settings.idleUnload == option) ? .on : .off
            unloadMenu.addItem(item)
        }
        let unloadParent = NSMenuItem(title: "Idle Memory Unload", action: nil, keyEquivalent: "")
        unloadParent.submenu = unloadMenu
        menu.addItem(unloadParent)

        // Launch at Login
        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())

        // Setup / Model management
        let setupItem = NSMenuItem(title: "Setup & Permissions…", action: #selector(openSetup), keyEquivalent: ",")
        setupItem.target = self
        menu.addItem(setupItem)

        if !cachedModelInstalled && !isDownloadingModel {
            let dlItem = NSMenuItem(title: "Download Speech Model (~136 MB)", action: #selector(downloadModelNow), keyEquivalent: "")
            dlItem.target = self
            menu.addItem(dlItem)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit KeyStream", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        Task {
            _ = await coordinator.copyHistoryEntry(id: id)
        }
    }

    @objc private func clearHistory() {
        Task {
            await coordinator.history.clear()
            cachedHistory = []
        }
    }

    @objc private func startInteractiveBind() {
        hotkeyMonitor.setOneShotCaptureHandler { [weak self] bound in
            Task { @MainActor [weak self] in
                self?.applyPTTBinding(bound)
            }
        }
    }

    @objc private func selectPTTKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let binding = PTTKeyBinding(rawValue: raw) else { return }
        applyPTTBinding(binding)
    }

    private func applyPTTBinding(_ binding: PTTKeyBinding) {
        settings.pttKey = binding
        persistAndPropagate()
        hotkeyMonitor.updateBinding(binding)
        if binding == .fnGlobe {
            MacPermissionsService.openKeyboardSettings()
        }
    }

    @objc private func selectBuiltInWhenBT() {
        settings.micPreference = .builtInWhenBluetoothOutput
        persistAndPropagate()
    }

    @objc private func selectSystemDefaultMic() {
        settings.micPreference = .systemDefault
        persistAndPropagate()
    }

    @objc private func selectSpecificMic(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? AudioInputDevice else { return }
        settings.micPreference = .deviceUID(device.id, name: device.name)
        persistAndPropagate()
    }

    @objc private func toggleLocalClipboardOnly() {
        settings.localClipboardOnly.toggle()
        persistAndPropagate()
    }

    @objc private func toggleConcealClipboard() {
        settings.concealFromClipboardManagers.toggle()
        persistAndPropagate()
    }

    @objc private func selectIdleUnload(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt64,
              let option = IdleUnloadOption(rawValue: raw) else { return }
        settings.idleUnload = option
        persistAndPropagate()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
    }

    @objc private func openSetup() {
        onOpenOnboarding()
    }

    @objc private func downloadModelNow() {
        guard !isDownloadingModel else { return }
        isDownloadingModel = true
        Task {
            defer {
                isDownloadingModel = false
                refreshAsyncCaches()
            }
            try? await engine.downloadModel()
        }
    }

    @objc private func quitApp() {
        onQuit()
    }

    private func persistAndPropagate() {
        preferencesStore.save(settings)
        refreshStatusIcon()
        Task {
            await coordinator.updateSettings(settings)
        }
    }
}
