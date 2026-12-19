import AppKit
import KeyStreamASR
import KeyStreamCore
import KeyStreamHUD
import SwiftUI

@main
@MainActor
final class KeyStreamAppDelegate: NSObject, NSApplicationDelegate {
    private let preferencesStore = PreferencesStore()
    private let permissionsService = MacPermissionsService()
    private let clipboardService = MacClipboardService()
    private let keyStatePoller = MacKeyStatePoller()

    private var engine: MoonshineEngine!
    private var audioCapture: MacAudioCaptureService!
    private var hotkeyMonitor: HotkeyMonitor!
    private var coordinator: DictationCoordinator!
    private var hudController: CaptionPanelController!
    private var menuBarController: MenuBarController!
    private var onboardingWindow: NSWindow?

    private var inputLoopTask: Task<Void, Never>?
    private var hudLoopTask: Task<Void, Never>?
    private var secureInputTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    static func main() {
        let app = NSApplication.shared
        let delegate = KeyStreamAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // LSUIElement: menu-bar-only, zero Dock icon
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = preferencesStore.load()

        engine = MoonshineEngine()
        audioCapture = MacAudioCaptureService(preference: settings.micPreference)
        hotkeyMonitor = HotkeyMonitor(binding: settings.pttKey)
        hudController = CaptionPanelController()

        coordinator = DictationCoordinator(
            engine: engine,
            audioCapture: audioCapture,
            clipboard: clipboardService,
            permissions: permissionsService,
            keyStatePoller: keyStatePoller,
            settings: settings,
            onHistoryChanged: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.menuBarController?.refreshAsyncCaches()
                }
            }
        )

        menuBarController = MenuBarController(
            permissions: permissionsService,
            coordinator: coordinator,
            engine: engine,
            audioCapture: audioCapture,
            hotkeyMonitor: hotkeyMonitor,
            preferencesStore: preferencesStore,
            initialSettings: settings,
            onOpenOnboarding: { [weak self] in
                self?.showOnboardingWindow()
            },
            onQuit: { [weak self] in
                self?.performCleanQuit()
            }
        )

        // Start serial FIFO input consumer -> DictationCoordinator
        let inputEvents = hotkeyMonitor.events
        let coord = coordinator!
        inputLoopTask = Task {
            for await event in inputEvents {
                await coord.handle(event)
            }
        }

        // Start reactive HUD state consumer on MainActor
        let hudStream = coordinator.hudStates
        hudLoopTask = Task { @MainActor [weak self] in
            for await hudState in hudStream {
                self?.hudController.update(hudState)
            }
        }

        // Start listen-only CGEventTap (succeeds immediately if Input Monitoring is granted)
        _ = hotkeyMonitor.start()

        // Register sleep/wake and memory-pressure observers
        registerSystemObservers()

        // Start lightweight 5s Secure Input monitor
        startSecureInputMonitor()

        // First-launch onboarding check
        Task {
            let modelInstalled = await engine.isModelInstalled
            let perm = permissionsService.snapshot()
            menuBarController.refreshAsyncCaches()
            if !settings.hasCompletedOnboarding || !perm.microphoneGranted || !perm.inputMonitoringGranted || !modelInstalled {
                showOnboardingWindow()
            } else {
                // Prepare stopped audio graph quietly so first PTT press is fast.
                try? await audioCapture.prepareIfNeeded()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupSync()
    }

    private func performCleanQuit() {
        Task {
            await coordinator.shutdown()
            cleanupSync()
            NSApp.terminate(nil)
        }
    }

    private func cleanupSync() {
        inputLoopTask?.cancel()
        hudLoopTask?.cancel()
        secureInputTask?.cancel()
        memoryPressureSource?.cancel()
        hotkeyMonitor?.stop()
    }

    private func registerSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.coordinator.handleWillSleep()
            }
        }

        wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.coordinator.handleDidWake()
                await MainActor.run {
                    _ = self?.hotkeyMonitor.start()
                    self?.menuBarController.refreshStatusIcon()
                }
            }
        }

        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        pressure.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.coordinator.handleMemoryPressure()
            }
        }
        pressure.resume()
        self.memoryPressureSource = pressure
    }

    private func startSecureInputMonitor() {
        let permService = permissionsService
        secureInputTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let secure = permService.isSecureEventInputEnabled()
                self?.menuBarController.updateSecureInputStatus(secure)
                // Re-attempt tap start automatically if user just granted Input Monitoring in System Settings.
                if permService.inputMonitoringAuthorized() {
                    _ = self?.hotkeyMonitor.start()
                }
                try? await Task.sleep(nanoseconds: KeyStreamConstants.secureInputPollSeconds * 1_000_000_000)
            }
        }
    }

    private func showOnboardingWindow() {
        if let existing = onboardingWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let current = preferencesStore.load()
        let vm = OnboardingViewModel(
            permissionsService: permissionsService,
            engine: engine,
            initialKey: current.pttKey,
            onSelectKey: { [weak self] binding in
                guard let self else { return }
                var updated = self.preferencesStore.load()
                updated.pttKey = binding
                self.preferencesStore.save(updated)
                self.hotkeyMonitor.updateBinding(binding)
                self.menuBarController.updateSettings(updated)
                Task { await self.coordinator.updateSettings(updated) }
            },
            onStartCaptureKey: { [weak self] completion in
                self?.hotkeyMonitor.setOneShotCaptureHandler(completion)
            },
            onComplete: { [weak self] in
                guard let self else { return }
                var updated = self.preferencesStore.load()
                updated.hasCompletedOnboarding = true
                self.preferencesStore.save(updated)
                _ = self.hotkeyMonitor.start()
                self.menuBarController.updateSettings(updated)
                self.menuBarController.refreshAsyncCaches()
                Task { try? await self.audioCapture.prepareIfNeeded() }
                self.onboardingWindow?.close()
                self.onboardingWindow = nil
            }
        )

        let hosting = NSHostingController(rootView: OnboardingView(viewModel: vm))
        let window = NSWindow(contentViewController: hosting)
        window.title = "KeyStream Setup"
        window.styleMask = [.titled, .closable]
        window.center()
        window.isReleasedWhenClosed = false
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.onboardingWindow = window
    }
}
