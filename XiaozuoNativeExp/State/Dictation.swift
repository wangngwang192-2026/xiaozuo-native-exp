import Foundation
import AVFoundation
import Speech

final class Dictation: ObservableObject {
    @Published var listening = false
    var onText: ((String) -> Void)? = nil
    private let engine = AVAudioEngine()
    private var task: SFSpeechRecognitionTask? = nil
    private var request: SFSpeechAudioBufferRecognitionRequest? = nil
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    func toggle() { listening ? stop() : start() }
    private func start() {
        SFSpeechRecognizer.requestAuthorization { [weak self] st in
            guard st == .authorized else { return }
            AVAudioApplication.requestRecordPermission { ok in
                guard ok else { return }
                Task { @MainActor in self?.begin() }
            }
        }
    }
    private func begin() {
        guard let recognizer, recognizer.isAvailable else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in
            req.append(buf)
        }
        engine.prepare()
        guard (try? engine.start()) != nil else { return }
        listening = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.onText?(result.bestTranscription.formattedString)
                    if result.isFinal { self.stop() }
                }
                if error != nil { self.stop() }
            }
        }
    }
    func stop() {
        guard listening else { return }
        listening = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

