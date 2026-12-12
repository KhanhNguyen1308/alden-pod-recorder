import AVFoundation
import Foundation

final class SpeechCueManager: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var hasVietnameseVoice: Bool {
        AVSpeechSynthesisVoice(language: "vi-VN") != nil
    }

    func speakIfVietnameseAvailable(_ text: String) async {
        guard let voice = AVSpeechSynthesisVoice(language: "vi-VN") else {
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if let existing = continuation {
                continuation = nil
                lock.unlock()
                existing.resume()
            } else {
                lock.unlock()
            }

            lock.lock()
            continuation = cont
            lock.unlock()

            let utt = AVSpeechUtterance(string: text)
            utt.voice = voice
            utt.rate = AVSpeechUtteranceDefaultSpeechRate
            utt.volume = 1.0
            DispatchQueue.main.async {
                self.synthesizer.speak(utt)
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.finishPending()
            }
        }
    }

    func stop() {
        DispatchQueue.main.async {
            self.synthesizer.stopSpeaking(at: .immediate)
        }
        finishPending()
    }

    private func finishPending() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishPending()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishPending()
    }
}
