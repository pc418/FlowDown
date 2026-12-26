@preconcurrency import AVFoundation
import UIKit

/// The answer is only in the pixels or the waveform, never in a name, a prompt or metadata.
@MainActor
enum ProbeMedia {
    struct Challenge {
        let digits: String
        let data: Data
        func matches(_ reply: String?) -> Bool { reply?.trimmingCharacters(in: .whitespacesAndNewlines) == digits }
    }

    static func picture() -> Challenge? {
        let digits = String(Int.random(in: 1000...9999))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 180, height: 80)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let data = renderer.pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            (digits as NSString).draw(at: CGPoint(x: 20, y: 6), withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 54, weight: .medium), .foregroundColor: UIColor.black])
        }
        return Challenge(digits: digits, data: data)
    }

    /// Render locally, without playback or microphone access. A missing voice, unsupported
    /// buffer format or stalled synthesizer leaves audio unknown rather than guessing.
    static func sound() async -> Challenge? {
        guard let voice = AVSpeechSynthesisVoice(language: "en-US"), !voice.voiceTraits.contains(.isPersonalVoice) else { return nil }
        let digits = String(Int.random(in: 1000...9999))
        let utterance = AVSpeechUtterance(string: digits.map(String.init).joined(separator: ", "))
        utterance.voice = voice
        let speech = AVSpeechSynthesizer()
        let (stream, continuation) = AsyncStream<(Int, Data)>.makeStream()
        speech.write(utterance) { buffer in
            guard let audio = buffer as? AVAudioPCMBuffer, audio.frameLength > 0,
                  let channel = audio.floatChannelData?[0] else { return continuation.finish() }
            let samples = UnsafeBufferPointer(start: channel, count: Int(audio.frameLength)).map { sample in
                Int16(max(-1, min(1, sample)) * Float(Int16.max)).littleEndian
            }
            continuation.yield((Int(audio.format.sampleRate), samples.withUnsafeBytes { Data($0) }))
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            continuation.yield((0, Data()))
            continuation.finish()
        }
        defer {
            timeout.cancel()
            speech.stopSpeaking(at: .immediate)
        }
        var rate = 0
        var pcm = Data()
        for await (sampleRate, bytes) in stream {
            guard sampleRate > 0, pcm.count + bytes.count <= sampleRate * 10 else { return nil }
            rate = sampleRate
            pcm.append(bytes)
        }
        guard !pcm.isEmpty, !Task.isCancelled else { return nil }
        return Challenge(digits: digits, data: AudioTranscoder.wavFile(pcm: pcm, sampleRate: rate, channelCount: 1))
    }
}
