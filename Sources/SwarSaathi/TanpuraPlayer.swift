import Foundation
import AVFoundation
import CryptoKit

enum TanpuraError: LocalizedError {
    case invalidTuning, missingAsset, invalidAsset, headphonesRequired, builtInMicRequired, unsupportedCapture
    var errorDescription: String? {
        switch self {
        case .invalidTuning: return "This recording cannot be shifted safely to your Sa. Practise without Tanpura or use another verified recording."
        case .missingAsset: return "The acoustic Tanpura recording is not installed in this build."
        case .invalidAsset: return "The Tanpura recording failed its integrity check."
        case .headphonesRequired: return "Connect and wear your AirPods, select them as audio output, then try again."
        case .builtInMicRequired: return "This build requires the iPhone microphone with stereo Bluetooth headphone output. Check your audio route and try again."
        case .unsupportedCapture: return "Tanpura is unavailable on this capture route."
        }
    }
}

struct TanpuraSettings {
    static let sourceHz = 161.4
    // Conservative single-asset timbre limit, provisional pending listening tests.
    static let maximumShiftCents = 600.0
    static let rate: Float = 1
    static let sampleRate = 44100.0
    static let frameCount: AVAudioFrameCount = 801457
    static let loopSHA256 = "956e01e0e30df7fde16eb3baff007c4642cab689a81c4588790e54ec4980c82c"
    let saHz: Double
    let volume: Float
    let cents: Float

    init(saHz: Double, volume: Float) throws {
        guard saHz.isFinite, saHz > 0, volume.isFinite, (0...1).contains(volume)
        else { throw TanpuraError.invalidTuning }
        let shift = 1200 * log2(saHz / Self.sourceHz)
        guard shift.isFinite, abs(shift) <= Self.maximumShiftCents + 1e-8
        else { throw TanpuraError.invalidTuning }
        self.saHz = saHz
        self.volume = volume
        self.cents = Float(shift)
    }

    static var bundledURL: URL? {
        Bundle.main.url(forResource: "tanpura-loop", withExtension: "wav", subdirectory: "Tanpura")
    }
}

// Pure route gate shared with native route checking and offline tests.
enum TanpuraRoutePolicy {
    static func allPorts(_ actual: [String], equal required: String) -> Bool {
        !actual.isEmpty && actual.allSatisfy { $0 == required }
    }
}

// Owns playback nodes only. PitchEngine exclusively owns the shared engine and
// AVAudioSession. No connection from inputNode to the output mixer.
final class TanpuraPlayer {
    private let node = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var buffer: AVAudioPCMBuffer?
    private var attached = false
    private var selectedVolume: Float = 0

    var isPlaying: Bool { node.isPlaying }
    var configuredRate: Float { timePitch.rate }
    var configuredPitch: Float { timePitch.pitch }
    var configuredVolume: Float { node.volume }

    static func load(url: URL) throws -> AVAudioPCMBuffer {
        let bytes = try Data(contentsOf: url)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == TanpuraSettings.loopSHA256 else { throw TanpuraError.invalidAsset }
        let file = try AVAudioFile(forReading: url)
        guard file.length == AVAudioFramePosition(TanpuraSettings.frameCount),
              file.processingFormat.sampleRate == TanpuraSettings.sampleRate,
              file.processingFormat.channelCount == 2,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                         frameCapacity: TanpuraSettings.frameCount)
        else { throw TanpuraError.invalidAsset }
        try file.read(into: pcm)
        guard pcm.frameLength == TanpuraSettings.frameCount else { throw TanpuraError.invalidAsset }
        return pcm
    }

    func prepare(on engine: AVAudioEngine, settings: TanpuraSettings) throws {
        guard let url = TanpuraSettings.bundledURL else { throw TanpuraError.missingAsset }
        try prepare(on: engine, settings: settings, buffer: Self.load(url: url))
    }

    // Shared graph construction; offline tests supply an explicit test buffer.
    // Production always uses the checksum-verified bundled recording above.
    func prepare(on engine: AVAudioEngine, settings: TanpuraSettings, buffer pcm: AVAudioPCMBuffer) throws {
        guard !attached, !engine.isRunning, pcm.frameLength > 0 else { throw TanpuraError.invalidAsset }
        buffer = pcm
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: pcm.format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: pcm.format)
        timePitch.rate = TanpuraSettings.rate
        timePitch.pitch = settings.cents
        selectedVolume = settings.volume
        node.volume = selectedVolume
        attached = true
    }

    func play() {
        guard attached, let buffer, !node.isPlaying else { return }
        node.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        node.play()
    }

    func setVolume(_ value: Float) {
        guard value.isFinite, (0...1).contains(value) else { return }
        selectedVolume = value
        if node.isPlaying { node.volume = value }
    }

    func stopPlayback() { node.volume = 0; node.stop() }

    // Call only after the owning engine stops.
    func detach(from engine: AVAudioEngine) {
        guard attached else { return }
        stopPlayback()
        engine.disconnectNodeOutput(node)
        engine.disconnectNodeOutput(timePitch)
        engine.detach(node)
        engine.detach(timePitch)
        buffer = nil
        attached = false
    }
}
