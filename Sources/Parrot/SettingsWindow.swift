import AppKit
import AVFoundation
import ParrotCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case history = "History"
    case dictionary = "Dictionary"
    case models = "Models"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .history: return "clock.arrow.circlepath"
        case .dictionary: return "character.book.closed"
        case .models: return "cpu"
        }
    }
}

final class SettingsStore: ObservableObject {
    @Published var config: AppConfig
    @Published var selectedTab: SettingsTab = .general
    @Published var asrStatusText: String = "Initializing..."
    @Published var polishStatusText: String = "Idle"
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var sampleStats: SampleStore.Stats = .init(total: 0, verified: 0)
    @Published var accessibilityGranted: Bool = false
    @Published var microphoneGranted: Bool = false
    @Published var systemConflict: String?

    weak var delegate: AppDelegate?

    init(delegate: AppDelegate) {
        self.delegate = delegate
        self.config = delegate.currentConfig
        refresh()
    }

    func refresh() {
        guard let delegate else { return }
        config = delegate.currentConfig
        asrStatusText = delegate.asrStatusSummary
        polishStatusText = delegate.polishStatusSummary
        inputDevices = AudioRecorder.availableInputDevices()
        sampleStats = SampleStore.stats()
        accessibilityGranted = AXIsProcessTrusted()
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        systemConflict = delegate.systemShortcutConflict
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    let store: SettingsStore

    init(delegate: AppDelegate) {
        self.store = SettingsStore(delegate: delegate)
        super.init()
    }

    func show(tab: SettingsTab) {
        store.selectedTab = tab
        store.refresh()

        if window == nil {
            let rootView = SettingsRootView(store: store)
            let hosting = NSHostingController(rootView: rootView)
            let win = NSWindow(contentViewController: hosting)
            win.title = "Parrot Settings"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.setContentSize(NSSize(width: 720, height: 540))
            win.minSize = NSSize(width: 640, height: 460)
            win.center()
            win.isReleasedWhenClosed = false
            win.delegate = self
            window = win
        }

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshIfVisible() {
        guard window?.isVisible == true else { return }
        store.refresh()
    }
}

// MARK: - Root View

private struct SettingsRootView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(SettingsTab.allCases) { tab in
                    Button {
                        store.selectedTab = tab
                        store.refresh()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                            Text(tab.rawValue)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(store.selectedTab == tab ? Color.accentColor.opacity(0.18) : Color.clear)
                        )
                        .foregroundColor(store.selectedTab == tab ? .accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            Group {
                switch store.selectedTab {
                case .general:
                    GeneralSettingsTab(store: store)
                case .history:
                    HistorySettingsTab(store: store)
                case .dictionary:
                    DictionarySettingsTab(store: store)
                case .models:
                    ModelsSettingsTab(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - General Tab

private struct GeneralSettingsTab: View {
    @ObservedObject var store: SettingsStore
    @State private var isCapturingHotkey = false
    @State private var captureMonitor: Any?

    var body: some View {
        Form {
            Section("Hotkey") {
                HStack {
                    Text("Dictation Hotkey")
                    Spacer()
                    Button(isCapturingHotkey ? "Press any key…" : store.config.hotkeyDisplayString) {
                        if isCapturingHotkey {
                            stopHotkeyCapture()
                        } else {
                            startHotkeyCapture()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isCapturingHotkey ? .orange : .accentColor)

                    Button("Reset") {
                        stopHotkeyCapture()
                        store.delegate?.updateHotkey(keyCode: 0x36, modifiers: 0, isMediaKey: false)
                    }
                }

                Picker("Trigger Mode", selection: Binding(
                    get: { store.config.hotkeyMode },
                    set: { store.delegate?.selectHotkeyMode($0) }
                )) {
                    Text("Smart (Tap to toggle + Hold to talk)").tag("smart")
                    Text("Toggle (Tap start / Tap stop)").tag("toggle")
                    Text("Hold (Push-to-talk)").tag("hold")
                }

                if let conflict = store.systemConflict {
                    Label(conflict, systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                }
            }

            Section("Audio & Language") {
                HStack {
                    Picker("Microphone", selection: Binding(
                        get: { store.config.preferredInputDeviceUID },
                        set: { store.delegate?.selectMicrophone($0) }
                    )) {
                        Text("System Default").tag("")
                        ForEach(store.inputDevices) { dev in
                            Text(dev.isDefault ? "\(dev.name) (Default)" : dev.name).tag(dev.uid)
                        }
                    }
                    Button {
                        store.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh audio input devices")
                }
                Text("Pinning your Mac built-in or desk microphone avoids Bluetooth HFP quality drops when wearing headphones.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Recognition Language", selection: Binding(
                    get: { store.config.language },
                    set: { store.delegate?.selectLanguage($0) }
                )) {
                    ForEach(AppConfig.languageOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }

                Picker("Idle Model Offload", selection: Binding(
                    get: { store.config.idleOffloadMinutes },
                    set: { store.delegate?.setIdleOffloadMinutes($0) }
                )) {
                    Text("Never").tag(0)
                    Text("2 minutes").tag(2)
                    Text("5 minutes").tag(5)
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                }
            }

            Section("Experience & Accuracy") {
                Toggle("Live streaming preview in HUD", isOn: Binding(
                    get: { store.config.streamingEnabled },
                    set: { _ in store.delegate?.toggleStreaming() }
                ))
                Toggle("Subtle sound cues (start / stop / cancel)", isOn: Binding(
                    get: { store.config.soundFeedbackEnabled },
                    set: { store.delegate?.setSoundFeedback($0) }
                ))
                Toggle("Dynamic window & cursor context biasing", isOn: Binding(
                    get: { store.config.contextBiasingEnabled },
                    set: { store.delegate?.setContextBiasing($0) }
                ))
                Toggle("Auto-learn from manual edits after paste (8s window)", isOn: Binding(
                    get: { store.config.autoLearnEnabled },
                    set: { store.delegate?.setAutoLearn($0) }
                ))
                Toggle("Copy to clipboard only (never auto-paste)", isOn: Binding(
                    get: { store.config.copyToClipboard },
                    set: { store.delegate?.setCopyToClipboard($0) }
                ))
            }

            Section("Output Formatting") {
                Toggle("Insert CJK–Latin spacing", isOn: Binding(
                    get: { store.config.cjkLatinSpacing },
                    set: { _ in store.delegate?.toggleCJKSpacing() }
                ))
                Toggle("Omit trailing period (。 / .)", isOn: Binding(
                    get: { store.config.omitFinalStop },
                    set: { _ in store.delegate?.toggleOmitFinalStop() }
                ))
                Toggle("Wrap output in <voice> tag", isOn: Binding(
                    get: { store.config.voiceTagEnabled },
                    set: { _ in store.delegate?.toggleVoiceTag() }
                ))
            }

            Section("Permissions") {
                HStack {
                    Label(
                        store.accessibilityGranted ? "Accessibility: Granted" : "Accessibility: Not Granted",
                        systemImage: store.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundColor(store.accessibilityGranted ? .green : .orange)
                    Spacer()
                    if !store.accessibilityGranted {
                        Button("Open Accessibility Settings") {
                            PasteService.ensureAccessibility()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                HStack {
                    Label(
                        store.microphoneGranted ? "Microphone: Granted" : "Microphone: Permission Required",
                        systemImage: store.microphoneGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundColor(store.microphoneGranted ? .green : .orange)
                    Spacer()
                    if !store.microphoneGranted {
                        Button("Request Microphone") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                DispatchQueue.main.async { store.refresh() }
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { stopHotkeyCapture() }
    }

    private func startHotkeyCapture() {
        stopHotkeyCapture()
        isCapturingHotkey = true
        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .systemDefined]) { event in
            if event.type == .keyDown {
                if event.keyCode == 0x35 { // Esc cancels capture
                    stopHotkeyCapture()
                    return nil
                }
                let mods = carbonModifiers(from: event.modifierFlags)
                store.delegate?.updateHotkey(keyCode: Int(event.keyCode), modifiers: mods, isMediaKey: false)
                stopHotkeyCapture()
                return nil
            }
            if event.type == .flagsChanged {
                let code = event.keyCode
                if kModifierKeyCodes.contains(code),
                   let flag = modifierFlag(for: code),
                   event.modifierFlags.contains(flag) {
                    store.delegate?.updateHotkey(keyCode: Int(code), modifiers: 0, isMediaKey: false)
                    stopHotkeyCapture()
                    return nil
                }
            }
            if event.type == .systemDefined, event.subtype.rawValue == 8 {
                let nxKey = Int((event.data1 & 0x7FFF_0000) >> 16)
                let state = (event.data1 & 0x0000_FF00) >> 8
                if state == 0x0A {
                    store.delegate?.updateHotkey(keyCode: nxKey, modifiers: 0, isMediaKey: true)
                    stopHotkeyCapture()
                    return nil
                }
            }
            return event
        }
    }

    private func stopHotkeyCapture() {
        if let monitor = captureMonitor {
            NSEvent.removeMonitor(monitor)
            captureMonitor = nil
        }
        isCapturingHotkey = false
    }
}

// MARK: - History Tab

private struct HistorySettingsTab: View {
    @ObservedObject var store: SettingsStore
    @State private var query = ""
    @State private var editingID: UUID?
    @State private var draftText = ""
    @State private var pendingLessons: [Correction] = []
    @State private var pendingLessonEntryID: UUID?

    private var filtered: [HistoryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.config.history }
        return store.config.history.filter {
            $0.text.localizedCaseInsensitiveContains(q) || $0.raw.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Search history…", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Clear All", role: .destructive) {
                    store.delegate?.clearHistory()
                }
                .disabled(store.config.history.isEmpty)
            }
            .padding(12)

            Divider()

            if filtered.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    Text(store.config.history.isEmpty ? "No dictations yet." : "No matching entries.")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered, id: \.id) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(entry.timestamp, style: .time)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("Copy") {
                                store.delegate?.copyHistoryEntry(entry)
                            }
                            .controlSize(.small)

                            if editingID == entry.id {
                                Button("Cancel") {
                                    editingID = nil
                                }
                                .controlSize(.small)
                            } else {
                                Button("Edit & Learn") {
                                    editingID = entry.id
                                    draftText = entry.text
                                    pendingLessons = []
                                    pendingLessonEntryID = nil
                                }
                                .controlSize(.small)
                            }
                        }

                        if editingID == entry.id {
                            HStack {
                                TextField("Corrected text", text: $draftText)
                                    .textFieldStyle(.roundedBorder)
                                Button("Save & Copy") {
                                    let lessons = store.delegate?.saveEditedHistoryEntry(entry, editedText: draftText) ?? []
                                    editingID = nil
                                    if !lessons.isEmpty {
                                        pendingLessons = lessons
                                        pendingLessonEntryID = entry.id
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        } else {
                            Text(entry.text)
                                .textSelection(.enabled)
                        }

                        if entry.raw != entry.text && !entry.raw.isEmpty {
                            Text("Raw ASR: \(entry.raw)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }

                        if pendingLessonEntryID == entry.id && !pendingLessons.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "lightbulb.fill").foregroundColor(.yellow)
                                Text(pendingLessons.map { "\"\($0.heard)\" → \"\($0.meant)\"" }.joined(separator: ", "))
                                    .font(.caption)
                                Spacer()
                                Button("Remember") {
                                    store.delegate?.rememberCorrections(pendingLessons)
                                    pendingLessons = []
                                    pendingLessonEntryID = nil
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                Button("Skip") {
                                    pendingLessons = []
                                    pendingLessonEntryID = nil
                                }
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.12)))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

// MARK: - Dictionary Tab

private struct DictionarySettingsTab: View {
    @ObservedObject var store: SettingsStore
    @State private var vocabInput = ""
    @State private var vocabSearch = ""
    @State private var heardInput = ""
    @State private var meantInput = ""

    private var filteredVocab: [String] {
        let q = vocabSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.config.vocabulary }
        return store.config.vocabulary.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        HSplitView {
            // Left: Vocabulary
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Vocabulary (\(store.config.vocabulary.count))")
                        .font(.headline)
                    Spacer()
                }
                Text("Biases Qwen3-ASR decoding and phonetic post-matching for names & technical terms.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    TextField("Add words (comma-separated, e.g. Sunra, Higgsfield)", text: $vocabInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addVocab() }
                    Button("Add") { addVocab() }
                        .disabled(vocabInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Filter vocabulary…", text: $vocabSearch)
                        .textFieldStyle(.plain)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))

                List(filteredVocab, id: \.self) { word in
                    HStack {
                        Text(word)
                        Spacer()
                        Button {
                            store.delegate?.removeVocabulary(word)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.inset)
            }
            .padding(14)
            .frame(minWidth: 280)

            // Right: Correction Rules
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Correction Rules (\(store.config.corrections.count))")
                        .font(.headline)
                    Spacer()
                }
                Text("Deterministic word-boundary replacements applied automatically after transcription.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack(spacing: 6) {
                    TextField("Misheard", text: $heardInput)
                        .textFieldStyle(.roundedBorder)
                    Text("→").foregroundColor(.secondary)
                    TextField("Meant", text: $meantInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addRule() }
                    Button("Add") { addRule() }
                        .disabled(
                            heardInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            meantInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                }

                List(store.config.corrections, id: \.self) { rule in
                    HStack {
                        Text(rule.heard).foregroundColor(.secondary)
                        Text("→").foregroundColor(.secondary)
                        Text(rule.meant).fontWeight(.medium)
                        Spacer()
                        Button {
                            store.delegate?.removeCorrection(rule)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.inset)
            }
            .padding(14)
            .frame(minWidth: 280)
        }
    }

    private func addVocab() {
        let tokens = vocabInput
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map(String.init)
        store.delegate?.addVocabularyWords(tokens)
        vocabInput = ""
    }

    private func addRule() {
        let h = heardInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = meantInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !m.isEmpty else { return }
        store.delegate?.rememberCorrections([Correction(heard: h, meant: m)])
        heardInput = ""
        meantInput = ""
    }
}

// MARK: - Models & Fine-Tuning Tab

private struct ModelsSettingsTab: View {
    @ObservedObject var store: SettingsStore
    @State private var customPathDraft = ""

    var body: some View {
        Form {
            Section("Speech Recognition (ASR)") {
                HStack {
                    Text("Status")
                    Spacer()
                    Text(store.asrStatusText)
                        .foregroundColor(.secondary)
                }

                Picker("Catalog Model", selection: Binding(
                    get: { store.config.model },
                    set: { store.delegate?.selectModel($0) }
                )) {
                    ForEach(AppConfig.modelFamilies, id: \.name) { family in
                        ForEach(family.variants, id: \.repoId) { variant in
                            Text("\(family.name) (\(variant.name)) — \(family.description)")
                                .tag(variant.repoId)
                        }
                    }
                }
                .disabled(!store.config.customASRModelPath.isEmpty)

                Toggle("Use Hugging Face Mirror (hf-mirror.com)", isOn: Binding(
                    get: { store.config.useHFMirror },
                    set: { store.delegate?.setUseHFMirror($0) }
                ))
            }

            Section("Custom Local Qwen3-ASR Model (Fine-Tuned)") {
                HStack {
                    TextField("Path to local MLX Qwen3-ASR folder (optional)", text: $customPathDraft)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            customPathDraft = url.path
                            store.delegate?.setCustomASRModelPath(url.path)
                        }
                    }
                    Button("Apply") {
                        store.delegate?.setCustomASRModelPath(customPathDraft)
                    }
                    if !store.config.customASRModelPath.isEmpty {
                        Button("Clear") {
                            customPathDraft = ""
                            store.delegate?.setCustomASRModelPath("")
                        }
                    }
                }
                Text("When set, Parrot loads Qwen3-ASR directly from this local folder instead of Hugging Face.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Text Polish (Local LLM)") {
                Toggle("Enable guarded LLM polish", isOn: Binding(
                    get: { store.config.polishEnabled },
                    set: { _ in store.delegate?.togglePolish() }
                ))
                Picker("Polish Model", selection: Binding(
                    get: { store.config.polishModel },
                    set: { store.delegate?.selectPolishModel($0) }
                )) {
                    ForEach(AppConfig.polishModelOptions, id: \.repoId) { opt in
                        Text(opt.label).tag(opt.repoId)
                    }
                }
                .disabled(!store.config.polishEnabled)

                HStack {
                    Text("Polish Status")
                    Spacer()
                    Text(store.polishStatusText)
                        .foregroundColor(.secondary)
                }
            }

            Section("Personal Voice Adaptation (Local-Only)") {
                Toggle("Save audio + transcripts locally for LoRA fine-tuning", isOn: Binding(
                    get: { store.config.collectTrainingSamples },
                    set: { store.delegate?.setCollectTrainingSamples($0) }
                ))
                HStack {
                    Text("Collected samples: \(store.sampleStats.total) total · \(store.sampleStats.verified) verified")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Open Samples Folder") {
                        try? FileManager.default.createDirectory(at: SampleStore.directory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(SampleStore.directory)
                    }
                    .controlSize(.small)
                    Button("Copy LoRA Command") {
                        PasteService.copyLocal("python3 scripts/finetune_lora.py --manifest ~/.config/parrot/samples/manifest.jsonl --output ~/.config/parrot/models/qwen3-asr-personal")
                    }
                    .controlSize(.small)
                }
                Text("All recordings stay 100% local in ~/.config/parrot/samples/. Correcting entries in History or via Auto-Learn automatically marks them verified.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            customPathDraft = store.config.customASRModelPath
        }
    }
}
