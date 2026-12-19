import AppKit
import KeyStreamASR
import KeyStreamCore
import SwiftUI

@MainActor
final class OnboardingViewModel: ObservableObject {
    @Published var permissions: PermissionSnapshot
    @Published var selectedKey: PTTKeyBinding
    @Published var isCapturingKey: Bool = false
    @Published var isModelInstalled: Bool = false
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0
    @Published var downloadStatusText: String = ""
    @Published var errorMessage: String?

    private let permissionsService: MacPermissionsService
    private let engine: MoonshineEngine
    private let onSelectKey: (PTTKeyBinding) -> Void
    private let onStartCaptureKey: (@escaping @Sendable (PTTKeyBinding) -> Void) -> Void
    private let onComplete: () -> Void
    nonisolated(unsafe) private var pollTimer: Timer?

    init(
        permissionsService: MacPermissionsService,
        engine: MoonshineEngine,
        initialKey: PTTKeyBinding,
        onSelectKey: @escaping (PTTKeyBinding) -> Void,
        onStartCaptureKey: @escaping (@escaping @Sendable (PTTKeyBinding) -> Void) -> Void,
        onComplete: @escaping () -> Void
    ) {
        self.permissionsService = permissionsService
        self.engine = engine
        self.permissions = permissionsService.snapshot()
        self.selectedKey = initialKey
        self.onSelectKey = onSelectKey
        self.onStartCaptureKey = onStartCaptureKey
        self.onComplete = onComplete

        Task { await refreshState() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshState()
            }
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    func refreshState() async {
        permissions = permissionsService.snapshot()
        isModelInstalled = await engine.isModelInstalled
    }

    func requestMicrophone() {
        Task {
            let granted = await permissionsService.requestMicrophone()
            await refreshState()
            if !granted {
                MacPermissionsService.openMicrophoneSettings()
            }
        }
    }

    func requestInputMonitoring() {
        let granted = permissionsService.requestInputMonitoring()
        permissions = permissionsService.snapshot()
        if !granted {
            MacPermissionsService.openInputMonitoringSettings()
        }
    }

    func chooseKey(_ binding: PTTKeyBinding) {
        isCapturingKey = false
        selectedKey = binding
        onSelectKey(binding)
    }

    func startOnePressBind() {
        isCapturingKey = true
        onStartCaptureKey { [weak self] bound in
            Task { @MainActor [weak self] in
                self?.isCapturingKey = false
                self?.selectedKey = bound
                self?.onSelectKey(bound)
            }
        }
    }

    func downloadModel() {
        guard !isDownloading else { return }
        isDownloading = true
        errorMessage = nil
        downloadProgress = 0
        downloadStatusText = "Starting download (~136 MB)…"

        Task {
            do {
                try await engine.downloadModel { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.downloadProgress = progress.overallFraction
                        self?.downloadStatusText = "Downloading \(progress.fileName) (\(progress.fileIndex + 1)/\(progress.totalFiles))…"
                    }
                }
                await refreshState()
                isDownloading = false
                downloadStatusText = "Moonshine v2 Small ready (100% local)."
            } catch {
                isDownloading = false
                errorMessage = error.localizedDescription
                downloadStatusText = ""
            }
        }
    }

    var canFinish: Bool {
        permissions.microphoneGranted && permissions.inputMonitoringGranted && isModelInstalled
    }

    func finish() {
        pollTimer?.invalidate()
        pollTimer = nil
        onComplete()
    }
}

struct OnboardingView: View {
    @ObservedObject var viewModel: OnboardingViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("KeyStream Setup")
                    .font(.title2.weight(.semibold))
                Text("Local push-to-talk dictation. Hold a modifier key, watch words stream at the bottom of your screen, release, and press ⌘V. Zero cloud calls. Zero Accessibility permission.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            // Step 1: Permissions
            VStack(alignment: .leading, spacing: 10) {
                Text("1. Permissions (Microphone + Input Monitoring only)")
                    .font(.headline)

                permissionRow(
                    title: "Microphone",
                    detail: "Captures speech only while your push-to-talk key is held.",
                    granted: viewModel.permissions.microphoneGranted,
                    actionTitle: "Grant / Open Settings",
                    action: viewModel.requestMicrophone
                )

                permissionRow(
                    title: "Input Monitoring",
                    detail: "Read-only listener for your push-to-talk key. Accessibility is never requested.",
                    granted: viewModel.permissions.inputMonitoringGranted,
                    actionTitle: "Grant / Open Settings",
                    action: viewModel.requestInputMonitoring
                )
            }

            Divider()

            // Step 2: Push-to-Talk Key
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("2. Push-to-Talk Key")
                        .font(.headline)
                    Spacer()
                    Button(viewModel.isCapturingKey ? "Press modifier now…" : "Press Key to Bind…") {
                        viewModel.startOnePressBind()
                    }
                    .disabled(!viewModel.permissions.inputMonitoringGranted)
                }

                Picker("Key", selection: Binding(
                    get: { viewModel.selectedKey },
                    set: { viewModel.chooseKey($0) }
                )) {
                    ForEach(PTTKeyBinding.allCases) { binding in
                        Text(binding.displayName).tag(binding)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text("Built-in MacBook keyboards lack a physical Right Control key; choose Right Option or Right Command there, or Right Control on external keyboards / Karabiner.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if viewModel.selectedKey == .fnGlobe {
                    HStack {
                        Text("For Fn/Globe, set Keyboard Settings → \"Press 🌐 key to\" → Do Nothing.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Keyboard Settings") {
                            MacPermissionsService.openKeyboardSettings()
                        }
                        .font(.caption)
                    }
                }
            }

            Divider()

            // Step 3: Local Model Download
            VStack(alignment: .leading, spacing: 10) {
                Text("3. Local Speech Model (Moonshine v2 Small · MIT · ~136 MB)")
                    .font(.headline)

                HStack {
                    if viewModel.isModelInstalled {
                        Label("Installed locally — works 100% offline", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if viewModel.isDownloading {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: viewModel.downloadProgress)
                            Text(viewModel.downloadStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Downloaded once into Application Support. Never transmits audio.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Download Model") {
                            viewModel.downloadModel()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer(minLength: 4)

            HStack {
                if !viewModel.canFinish {
                    Text("Complete all 3 steps to start dictating.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Start Using KeyStream") {
                    viewModel.finish()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canFinish)
            }
        }
        .padding(24)
        .frame(width: 540, height: 500)
    }

    private func permissionRow(
        title: String,
        detail: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button(actionTitle, action: action)
            }
        }
    }
}
