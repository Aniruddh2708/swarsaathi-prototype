import Foundation
import AVFoundation

@main
struct TanpuraPlaybackCheck {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure.assertion(message) }
    }

    // Real polyphonic acoustic render: examine the isolated lower-Sa family,
    // rather than applying a monophonic zero-crossing estimator to the drone.
    static func checkAcousticRender(_ pcm: AVAudioPCMBuffer, settings: TanpuraSettings) throws {
        let engine = AVAudioEngine()
        let player = TanpuraPlayer()
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        try player.prepare(on: engine, settings: settings, buffer: pcm)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { player.stopPlayback(); engine.stop(); player.detach(from: engine) }
        player.play()
        let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        let loopFrames = Int(pcm.frameLength)
        let count = loopFrames + 3 * 44100
        var rendered: [Float] = []
        rendered.reserveCapacity(count)
        let renderURL = ProcessInfo.processInfo.environment["TANPURA_RENDER_PATH"].map { URL(fileURLWithPath: $0) }
        let renderFile = try renderURL.map { try AVAudioFile(forWriting: $0, settings: format.settings) }
        var attempts = 0
        while rendered.count < count && attempts < 1200 {
            attempts += 1
            let frames = AVAudioFrameCount(min(4096, count - rendered.count))
            let status = try engine.renderOffline(frames, to: out)
            if status == .success {
                rendered.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
                try renderFile?.write(from: out)
            } else if status == .error { throw Failure.assertion("acoustic offline render failed") }
        }
        try require(rendered.count == count && rendered.allSatisfy { $0.isFinite }, "acoustic render duration/finite")
        // Require real signal on both sides of the expected loop wrap, allowing
        // the time-pitch unit its internal processing latency.
        func rms(_ start: Int, _ length: Int) -> Double {
            sqrt(rendered[start..<(start + length)].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(length))
        }
        let before = rms(loopFrames - 22050, 22050)
        let after = rms(loopFrames + 22050, 22050)
        try require(before > 0.0001 && after > 0.0001, "acoustic loop dropped to silence")
        // Goertzel narrow-band spectrum in an 8-second interior window.
        // Average groups of eight samples before decimation; Hann window.
        let step = 8, windowCount = 8 * 44100 / step
        var values: [Double] = []
        values.reserveCapacity(windowCount)
        for i in 0..<windowCount {
            let start = 44100 + i * step
            let mean = rendered[start..<(start + step)].reduce(0.0) { $0 + Double($1) } / Double(step)
            values.append(mean * (0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(windowCount - 1))))
        }
        func power(_ hz: Double) -> Double {
            let coefficient = 2 * cos(2 * Double.pi * hz / (44100.0 / Double(step)))
            var a = 0.0, b = 0.0
            for sample in values { let next = sample + coefficient * a - b; b = a; a = next }
            return a*a + b*b - coefficient*a*b
        }
        let expected = settings.saHz / 2
        let frequencies = (0...120).map { expected - 15 + Double($0) * 0.25 }
        guard let peak = frequencies.max(by: { power($0) < power($1) }) else { throw Failure.assertion("acoustic spectrum empty") }
        let error = abs(1200 * log2(peak / expected))
        try require(error < 50, "acoustic lower-Sa pitch \(peak) Hz vs \(expected) Hz")
        print("PASS: native acoustic offline render, lower Sa \(peak) Hz (expected \(expected)), error \(error) cents; \(rendered.count) frames, loop-wrap RMS \(before)/\(after), fixed rate 1.0")
    }

    static func main() throws {
        let base = try TanpuraSettings(saHz: 161.4, volume: 0.2)
        try require(base.cents == 0, "source tonic")
        let target = 161.4 * pow(2, 0.25)
        let shifted = try TanpuraSettings(saHz: target, volume: 0.3)
        try require(abs(shifted.cents - 300) < 0.001 && TanpuraSettings.rate == 1, "pitch/rate")
        for hz in [0.0, .nan, .infinity, 80.7, 440] {
            do {
                _ = try TanpuraSettings(saHz: hz, volume: 0.2)
                throw Failure.assertion("unsupported Sa accepted")
            } catch TanpuraError.invalidTuning {}
        }
        try require(TanpuraRoutePolicy.allPorts(["A2DP"], equal: "A2DP") &&
            !TanpuraRoutePolicy.allPorts([], equal: "A2DP") &&
            !TanpuraRoutePolicy.allPorts(["speaker"], equal: "A2DP") &&
            !TanpuraRoutePolicy.allPorts(["A2DP", "speaker"], equal: "A2DP") &&
            !TanpuraRoutePolicy.allPorts(["HFP"], equal: "built-in"), "route gate")
        print("PASS: source tonic, pitch cents, unchanged rate, invalid ranges and route policy")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        pcm.frameLength = 44100
        // Explicit test-only tone. Never used as a production substitute.
        for c in 0..<2 {
            for i in 0..<44100 { pcm.floatChannelData![c][i] = Float(0.2 * sin(2 * Double.pi * 161.4 * Double(i) / 44100)) }
        }
        let engine = AVAudioEngine()
        let player = TanpuraPlayer()
        try player.prepare(on: engine, settings: shifted, buffer: pcm)
        try require(player.configuredRate == 1 && player.configuredPitch == shifted.cents && abs(player.configuredVolume - 0.3) < 0.001, "node configuration")
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        player.play()
        let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        var rendered: [Float] = []
        var attempts = 0
        while rendered.count < 132300 && attempts < 200 {
            attempts += 1
            let count = AVAudioFrameCount(min(4096, 132300 - rendered.count))
            let status = try engine.renderOffline(count, to: out)
            if status == .success { rendered.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))) }
            else if status == .error { throw Failure.assertion("offline render failed") }
        }
        try require(rendered.count == 132300, "render duration")
        // Two seconds after initial processing latency; average upward zero crossings.
        let tail = rendered[44100..<132300]
        let crossings = zip(tail, tail.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
        let hz = Double(crossings) / 2
        try require(abs(1200 * log2(hz / target)) < 50, "offline pitch \(hz), expected \(target)")
        player.setVolume(0.42)
        try require(abs(player.configuredVolume - 0.42) < 0.001 && player.configuredRate == 1 && player.configuredPitch == shifted.cents, "live independent volume")
        player.stopPlayback()
        engine.stop()
        player.detach(from: engine)
        try require(!player.isPlaying, "stop")
        try player.prepare(on: engine, settings: base, buffer: pcm)
        try require(player.configuredRate == 1 && player.configuredPitch == 0, "prepare again")
        player.detach(from: engine)
        print("PASS: native AVAudioUnitTimePitch offline test tone \(hz) Hz, 3 s render, loop and stop")
        let url = URL(fileURLWithPath: "App/Resources/Tanpura/tanpura-loop.wav")
        if FileManager.default.fileExists(atPath: url.path) {
            let loaded = try TanpuraPlayer.load(url: url)
            try require(loaded.frameLength == TanpuraSettings.frameCount, "asset length")
            print("PASS: genuine acoustic asset hash and PCM load")
            try checkAcousticRender(loaded, settings: shifted)
        } else {
            throw Failure.assertion("genuine acoustic resource absent")
        }
    }
}
