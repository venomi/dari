import AVFoundation
import os

/// Plays the phone's sound: 48 kHz stereo 16-bit PCM ("raw" in scrcpy), which
/// costs about 1.5 Mbit/s and needs no decoder. A short buffer absorbs Wi-Fi
/// jitter; when it grows past a limit the oldest audio is dropped, so the sound
/// stays close to the picture.
final class AndroidAudioPlayer {
    static let sampleRate = 48_000.0
    private static let channels = 2
    /// Audio held back before playing starts (and again after running dry).
    private static let startFrames = Int(sampleRate * 0.06)
    /// Beyond this much buffered audio, the oldest is dropped.
    private static let maxFrames = Int(sampleRate * 0.25)

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var configurationObserver: NSObjectProtocol?

    // Ring buffer of interleaved samples, shared with the render thread.
    private var lock = os_unfair_lock()
    private var ring: [Float]
    private var readIndex = 0
    private var buffered = 0     // frames
    private var waiting = true   // filling up before playing

    init() throws {
        ring = [Float](repeating: 0, count: Self.maxFrames * 2 * Self.channels)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                         channels: AVAudioChannelCount(Self.channels), interleaved: false) else {
            throw ADB.Failure.failed("Audio format")
        }
        let source = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, bufferList in
            self.render(Int(frameCount), into: UnsafeMutableAudioBufferListPointer(bufferList))
            return noErr
        }
        self.source = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        // A change of output device stops the engine; start it again on the new one.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            try? self?.engine.start()
        }
        try engine.start()
    }

    deinit { stop() }

    func stop() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
    }

    /// Queues interleaved little-endian 16-bit samples.
    func enqueue(_ data: Data) {
        let capacity = ring.count / Self.channels
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let frames = samples.count / Self.channels
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            for frame in 0..<frames {
                if buffered == capacity {   // full: drop the oldest frame
                    readIndex = (readIndex + 1) % capacity
                    buffered -= 1
                }
                let write = (readIndex + buffered) % capacity * Self.channels
                for channel in 0..<Self.channels {
                    ring[write + channel] = Float(Int16(littleEndian: samples[frame * Self.channels + channel])) / 32768
                }
                buffered += 1
            }
            if buffered > Self.maxFrames {
                let drop = buffered - Self.startFrames
                readIndex = (readIndex + drop) % capacity
                buffered -= drop
            }
        }
    }

    private func render(_ frameCount: Int, into buffers: UnsafeMutableAudioBufferListPointer) {
        let capacity = ring.count / Self.channels
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        if waiting && buffered >= Self.startFrames { waiting = false }
        let available = waiting ? 0 : min(frameCount, buffered)
        for (channel, buffer) in buffers.enumerated() {
            guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let source = min(channel, Self.channels - 1)
            for frame in 0..<available {
                out[frame] = ring[(readIndex + frame) % capacity * Self.channels + source]
            }
            for frame in available..<frameCount { out[frame] = 0 }
        }
        readIndex = (readIndex + available) % capacity
        buffered -= available
        if available < frameCount { waiting = true }   // ran dry: build up again
    }
}
