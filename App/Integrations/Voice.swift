import SwiftUI
import AVFoundation
import Speech

// MARK: - Speech recognition (zh-CN)

@MainActor
final class SpeechListener: ObservableObject {
    @Published var text = ""
    @Published private(set) var isRunning = false
    @Published var errorText: String? = nil

    /// >0: stop automatically after this many seconds without new words (only once some text was heard).
    var silenceSeconds: Double = 0
    /// Called when listening ends by itself (silence, recognizer final/error): (text, error).
    var onAutoStop: ((String, String?) -> Void)? = nil

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest? = nil
    private var task: SFSpeechRecognitionTask? = nil
    private var generation = 0
    private var silenceTask: Task<Void, Never>? = nil
    private var ownsSession = false

    /// Returns nil when both permissions are granted, else a Chinese explanation.
    func requestPermissions() async -> String? {
        let speech = await SpeechListener.speechAuthorization()
        switch speech {
        case .authorized: break
        case .denied: return "没有语音识别权限。请到 设置 → Tunyung 打开“语音识别”。"
        case .restricted: return "这台设备限制了语音识别。"
        default: return "语音识别权限还没确定，请再试一次。"
        }
        let mic = await SpeechListener.micPermission()
        if !mic { return "没有麦克风权限。请到 设置 → Tunyung 打开“麦克风”。" }
        return nil
    }

    nonisolated static func speechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let cur = SFSpeechRecognizer.authorizationStatus()
        if cur != .notDetermined { return cur }
        return await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { st in c.resume(returning: st) }
        }
    }

    nonisolated static func micPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: break
        }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { ok in c.resume(returning: ok) }
        }
    }

    static func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .duckOthers])
        try s.setActive(true, options: .notifyOthersOnDeactivation)
    }

    static func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Start listening. `manageSession` = configure the audio session here and deactivate it on stop.
    func start(manageSession: Bool) throws {
        if isRunning { return }
        guard let rec = recognizer else { throw IntegrationError("这台设备不支持中文语音识别") }
        guard rec.isAvailable else { throw IntegrationError("语音识别暂时不可用（可能需要联网），请稍后再试") }
        if manageSession {
            try SpeechListener.configureSession()
            ownsSession = true
        }
        generation += 1
        let gen = generation
        text = ""
        errorText = nil
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            cleanup()
            throw IntegrationError("麦克风不可用（可能正在被其他 App 使用）")
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: SpeechListener.makeTap(req))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            cleanup()
            throw IntegrationError("无法启动麦克风：" + error.localizedDescription)
        }
        task = rec.recognitionTask(with: req, resultHandler: SpeechListener.makeHandler(owner: self, gen: gen))
        isRunning = true
    }

    nonisolated private static func makeTap(_ req: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        return { buffer, _ in req.append(buffer) }
    }

    nonisolated private static func makeHandler(owner: SpeechListener, gen: Int) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        return { [weak owner] result, error in
            let t = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let err = error?.localizedDescription
            let target = owner
            Task { @MainActor in
                target?.handle(gen: gen, text: t, isFinal: isFinal, error: err)
            }
        }
    }

    private func handle(gen: Int, text t: String?, isFinal: Bool, error: String?) {
        guard gen == generation, isRunning else { return }
        if let t = t, !t.isEmpty, t != text {
            text = t
            armSilence(gen: gen)
        }
        if isFinal || error != nil {
            let heard = text
            cleanup()
            let friendly: String? = heard.trimmed.isEmpty ? (error == nil ? nil : "没有听清，请再说一次") : nil
            onAutoStop?(heard, friendly)
        }
    }

    private func armSilence(gen: Int) {
        guard silenceSeconds > 0 else { return }
        silenceTask?.cancel()
        let ns = UInt64(silenceSeconds * 1_000_000_000)
        silenceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard let self = self, !Task.isCancelled, gen == self.generation, self.isRunning else { return }
            let heard = self.text
            self.cleanup()
            self.onAutoStop?(heard, nil)
        }
    }

    /// Stop and return what was heard so far.
    @discardableResult
    func stop() -> String {
        let heard = text
        cleanup()
        return heard
    }

    private func cleanup() {
        generation += 1
        silenceTask?.cancel()
        silenceTask = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isRunning = false
        if ownsSession {
            ownsSession = false
            SpeechListener.deactivateSession()
        }
    }
}

// MARK: - Mic button for the composer

struct VoiceInputButton: View {
    private let onText: (String) -> Void
    @StateObject private var listener = SpeechListener()
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var preparing = false

    init(onText: @escaping (String) -> Void) {
        self.onText = onText
    }

    var body: some View {
        Button {
            Task { await toggle() }
        } label: {
            Image(systemName: listener.isRunning ? "stop.circle.fill" : "mic.fill")
                .font(.system(size: 20))
                .foregroundStyle(listener.isRunning ? Color.red : Color.accentColor)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(preparing)
        .accessibilityLabel(listener.isRunning ? "停止语音输入" : "语音输入")
        .overlay(alignment: .bottomTrailing) {
            if listener.isRunning {
                Text(listener.text.isEmpty ? "正在听…再点一下结束" : listener.text)
                    .font(.footnote)
                    .lineLimit(3)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(width: 220, alignment: .trailing)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground)))
                    .shadow(radius: 2)
                    .offset(y: -44)
                    .allowsHitTesting(false)
            }
        }
        .alert("语音输入", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
        .onDisappear {
            if listener.isRunning { listener.stop() }
        }
    }

    private func toggle() async {
        if listener.isRunning {
            let t = listener.stop().trimmed
            if !t.isEmpty { onText(t) }
            return
        }
        preparing = true
        if let e = await listener.requestPermissions() {
            preparing = false
            errorMessage = e
            showError = true
            return
        }
        preparing = false
        listener.silenceSeconds = 0
        listener.onAutoStop = { heard, err in
            let t = heard.trimmed
            if !t.isEmpty { onText(t) } else if let e = err { errorMessage = e; showError = true }
        }
        Speaker.stop()
        do {
            try listener.start(manageSession: true)
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showError = true
        }
    }
}

// MARK: - Text to speech

final class SpeakerCore: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpeakerCore()
    let synth = AVSpeechSynthesizer()
    /// Only touched on the main thread.
    var waiters: [CheckedContinuation<Void, Never>] = []

    override init() {
        super.init()
        synth.delegate = self
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finishIfIdle() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finishIfIdle() }
    }

    func finishIfIdle() {
        if synth.isSpeaking { return }
        resumeAll()
    }

    func resumeAll() {
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }
}

enum Speaker {
    /// Strip markdown so it reads naturally.
    static func clean(_ text: String) -> String {
        var s = text
        let rules: [(String, String)] = [
            ("```[\\s\\S]*?```", "（代码略）"),
            ("!\\[[^\\]]*\\]\\([^)]*\\)", ""),
            ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
            ("https?://\\S+", "链接"),
            ("[#*`>_~|]+", " "),
            ("\\n{2,}", "\n"),
        ]
        for (p, r) in rules {
            if let re = try? NSRegularExpression(pattern: p) {
                s = re.stringByReplacingMatches(in: s, options: [], range: NSRange(s.startIndex..., in: s), withTemplate: r)
            }
        }
        return s.trimmed
    }

    @MainActor
    static func speak(_ text: String) {
        let t = clean(text)
        guard !t.isEmpty else { return }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord {
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        }
        try? session.setActive(true)
        let u = AVSpeechUtterance(string: String(t.prefix(4000)))
        u.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        SpeakerCore.shared.synth.speak(u)
    }

    /// Speak and wait until finished (or stopped).
    @MainActor
    static func speakAndWait(_ text: String) async {
        let t = clean(text)
        guard !t.isEmpty else { return }
        speak(t)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            SpeakerCore.shared.waiters.append(c)
        }
    }

    static func stop() {
        let core = SpeakerCore.shared
        core.synth.stopSpeaking(at: .immediate)
        DispatchQueue.main.async { core.resumeAll() }
    }
}

// MARK: - Call mode

struct CallLine: Identifiable {
    let id = UUID()
    let mine: Bool
    let text: String
}

@MainActor
final class CallController: ObservableObject {
    enum Phase { case starting, listening, thinking, speaking, ended }

    @Published var phase: Phase = .starting
    @Published var partial = ""
    @Published var lines: [CallLine] = []
    @Published var errorText: String? = nil

    let listener = SpeechListener()
    private let send: (String) async -> String
    private var active = false
    private var partialTask: Task<Void, Never>? = nil

    init(send: @escaping (String) async -> String) {
        self.send = send
    }

    func start() async {
        if active { return }
        errorText = nil
        phase = .starting
        if let e = await listener.requestPermissions() {
            errorText = e
            phase = .ended
            return
        }
        do {
            try SpeechListener.configureSession()
        } catch {
            errorText = "无法打开音频：" + error.localizedDescription
            phase = .ended
            return
        }
        active = true
        listener.silenceSeconds = 1.5
        listener.onAutoStop = { [weak self] heard, _ in
            self?.heard(heard)
        }
        partialTask?.cancel()
        partialTask = Task { @MainActor [weak self] in
            // mirror the listener's live text (polling keeps this free of Combine plumbing)
            while !Task.isCancelled {
                guard let self = self else { return }
                if self.phase == .listening && self.partial != self.listener.text { self.partial = self.listener.text }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        listen()
    }

    private func listen() {
        guard active else { return }
        partial = ""
        do {
            try listener.start(manageSession: false)
            phase = .listening
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // recognizer may be briefly unavailable; retry once shortly
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self = self, self.active, !self.listener.isRunning else { return }
                do { try self.listener.start(manageSession: false); self.phase = .listening; self.errorText = nil } catch {}
            }
        }
    }

    private func heard(_ raw: String) {
        guard active else { return }
        let t = raw.trimmed
        if t.isEmpty {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                self?.listen()
            }
            return
        }
        lines.append(CallLine(mine: true, text: t))
        partial = ""
        phase = .thinking
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let reply = await self.send(t)
            guard self.active else { return }
            self.lines.append(CallLine(mine: false, text: reply))
            self.phase = .speaking
            await Speaker.speakAndWait(reply)
            guard self.active else { return }
            self.listen()
        }
    }

    /// Stop listening now and send what was heard (tap on the transcript).
    func sendNow() {
        guard active, listener.isRunning else { return }
        heard(listener.stop())
    }

    func interruptSpeech() {
        guard active, phase == .speaking else { return }
        Speaker.stop()
    }

    func hangUp() {
        active = false
        partialTask?.cancel()
        partialTask = nil
        listener.onAutoStop = nil
        listener.stop()
        Speaker.stop()
        phase = .ended
        SpeechListener.deactivateSession()
    }
}

struct CallModeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var ctrl: CallController

    init(send: @escaping (String) async -> String) {
        _ctrl = StateObject(wrappedValue: CallController(send: send))
    }

    private var phaseText: String {
        switch ctrl.phase {
        case .starting: return "准备中…"
        case .listening: return "请说话…（停顿约 1.5 秒自动发送）"
        case .thinking: return "思考中…"
        case .speaking: return "正在回答…（点一下打断）"
        case .ended: return "通话已结束"
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.12, blue: 0.28), Color(red: 0.05, green: 0.3, blue: 0.32)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Text("通话模式").font(.headline).foregroundStyle(.white.opacity(0.9)).padding(.top, 12)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(ctrl.lines) { l in
                                HStack {
                                    if l.mine { Spacer(minLength: 40) }
                                    Text(l.text)
                                        .font(.body)
                                        .foregroundStyle(.white)
                                        .padding(10)
                                        .background(RoundedRectangle(cornerRadius: 12)
                                            .fill(l.mine ? Color.white.opacity(0.22) : Color.black.opacity(0.25)))
                                    if !l.mine { Spacer(minLength: 40) }
                                }
                                .id(l.id)
                            }
                        }
                        .padding(.horizontal)
                    }
                    .onChange(of: ctrl.lines.count) { _, _ in
                        if let last = ctrl.lines.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: icon)
                    .font(.system(size: 64))
                    .foregroundStyle(.white)
                    .symbolEffect(.pulse, isActive: ctrl.phase == .listening || ctrl.phase == .thinking)
                    .onTapGesture {
                        if ctrl.phase == .speaking { ctrl.interruptSpeech() }
                        else if ctrl.phase == .listening { ctrl.sendNow() }
                    }
                Text(phaseText).font(.subheadline).foregroundStyle(.white.opacity(0.85))
                if ctrl.phase == .listening && !ctrl.partial.isEmpty {
                    Text(ctrl.partial)
                        .font(.title3)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal)
                        .onTapGesture { ctrl.sendNow() }
                }
                if let e = ctrl.errorText {
                    Text(e).font(.footnote).foregroundStyle(.yellow).multilineTextAlignment(.center).padding(.horizontal)
                }
                HStack(spacing: 40) {
                    if ctrl.phase == .ended {
                        Button {
                            Task { await ctrl.start() }
                        } label: {
                            VStack {
                                Image(systemName: "phone.fill")
                                    .font(.system(size: 28)).foregroundStyle(.white)
                                    .frame(width: 72, height: 72)
                                    .background(Circle().fill(Color.green))
                                Text("重新开始").font(.caption).foregroundStyle(.white)
                            }
                        }
                    }
                    Button {
                        ctrl.hangUp()
                        dismiss()
                    } label: {
                        VStack {
                            Image(systemName: "phone.down.fill")
                                .font(.system(size: 28)).foregroundStyle(.white)
                                .frame(width: 72, height: 72)
                                .background(Circle().fill(Color.red))
                            Text("挂断").font(.caption).foregroundStyle(.white)
                        }
                    }
                    .accessibilityLabel("挂断")
                }
                Text("提示：锁屏或切到后台会中断通话。")
                    .font(.caption2).foregroundStyle(.white.opacity(0.6))
                    .padding(.bottom, 8)
            }
        }
        .task { await ctrl.start() }
        .onDisappear { ctrl.hangUp() }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background && ctrl.phase != .ended {
                ctrl.hangUp()
                ctrl.errorText = "切到后台，通话已中断。"
            }
        }
    }

    private var icon: String {
        switch ctrl.phase {
        case .listening: return "waveform"
        case .thinking: return "ellipsis.bubble"
        case .speaking: return "speaker.wave.2.fill"
        case .starting: return "mic"
        case .ended: return "phone.down"
        }
    }
}
