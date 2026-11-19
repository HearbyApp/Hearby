import Foundation
import AVFoundation

/// Fallback engine using Apple's built-in voices.
/// Used automatically when the Kokoro sidecar isn't installed yet,
/// so the app works out of the box.
final class SystemVoiceEngine: NSObject, SpeechEngine, AVSpeechSynthesizerDelegate {
    let name = "System (Apple voices)"

    private let synthesizer = AVSpeechSynthesizer()
    private var finished: CheckedContinuation<Void, Never>?

    /// Called on the main actor with the UTF-16 offset of each word as it is
    /// about to be spoken, so the follow-along panel can keep up.
    var onWillSpeak: (@MainActor (Int) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Best English voice actually installed on this Mac. Apple ships several
    /// quality tiers; `.premium` and `.enhanced` are downloads the user may or
    /// may not have, so this degrades to whatever is present.
    private static let bestEnglishVoice: AVSpeechSynthesisVoice? = {
        let english = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
        // AVSpeech reports BCP-47 ("en-GB"); Locale.identifier uses
        // underscores ("en_GB"), so it has to be normalized or nothing matches.
        let preferred = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        let byQuality: [AVSpeechSynthesisVoiceQuality] = [.premium, .enhanced, .default]
        for quality in byQuality {
            // Prefer the user's own locale within a tier, so en-GB users are
            // not read to in an American accent.
            let tier = english.filter { $0.quality == quality }
            if let match = tier.first(where: { $0.language == preferred }) ?? tier.first {
                return match
            }
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }()

    func availableVoices() async -> [String] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .map { $0.identifier }
    }

    func synthesize(text: String, voice: String, speed: Double) async throws -> Data? {
        nil // this engine plays audio itself
    }

    func speakDirectly(text: String, voice: String, speed: Double) {
        let utterance = AVSpeechUtterance(string: text)
        // `voice` is normally a Kokoro name like "af_heart", which is not an
        // AVSpeech identifier — this engine only runs while Kokoro is still
        // downloading. Rather than fall straight to the default (Alex, the
        // lowest-quality option), pick the best installed English voice so
        // the first impression is a fair one.
        utterance.voice = AVSpeechSynthesisVoice(identifier: voice) ?? Self.bestEnglishVoice
        // AVSpeech rate is 0...1 with 0.5 ≈ normal; map speed 0.5–2.0 around that.
        utterance.rate = Float(min(max(0.5 * speed, 0.1), 1.0))
        synthesizer.speak(utterance)
    }

    /// Speaks and returns when the utterance finishes or is stopped, so the
    /// speaking indicator stays up for as long as there is audio.
    @MainActor
    func speakAndWait(text: String, voice: String, speed: Double) async {
        await withCheckedContinuation { continuation in
            finished?.resume()
            finished = continuation
            speakDirectly(text: text, voice: voice, speed: speed)
        }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    func pause() { synthesizer.pauseSpeaking(at: .word) }
    func resume() { synthesizer.continueSpeaking() }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        resumeWaiter()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        resumeWaiter()
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let location = characterRange.location
        Task { @MainActor [onWillSpeak] in onWillSpeak?(location) }
    }

    private func resumeWaiter() {
        DispatchQueue.main.async { [self] in
            finished?.resume()
            finished = nil
        }
    }
}
