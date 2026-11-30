import AVFoundation
import Accelerate
import MediaToolbox

final class EqualizerManager: @unchecked Sendable {
    static let shared = EqualizerManager()

    private(set) var gains: [Float] = [0, 0, 0, 0, 0]
    var isEnabled: Bool { !gains.allSatisfy { $0 == 0 } }

    /// Bumped with every change of gains, so each tap rebuilds its filters on its next buffer.
    private var revision = 0
    private let lock = NSLock()

    /// One per player item, held weakly by the item so it goes when the item does. A tap is
    /// attached from a background task and the player reads the same filter from the main
    /// thread, so both go through `transitionLock`.
    private let transitionFilters = NSMapTable<AVPlayerItem, TransitionFilter>(
        keyOptions: .weakMemory, valueOptions: .strongMemory
    )
    private let transitionLock = NSLock()

    /// The low shelf this item's tap should apply, made on first ask.
    func transitionFilter(for item: AVPlayerItem) -> TransitionFilter {
        transitionLock.lock()
        defer { transitionLock.unlock() }
        if let existing = transitionFilters.object(forKey: item) { return existing }
        let filter = TransitionFilter()
        transitionFilters.setObject(filter, forKey: item)
        return filter
    }

    init() {
        let preset = AppSettings.shared.eqPreset
        gains = preset == .custom ? AppSettings.shared.eqCustomBands : preset.bands
    }

    func applyPreset(_ preset: EQPreset) {
        applyBands(preset == .custom ? AppSettings.shared.eqCustomBands : preset.bands)
    }

    func applyBands(_ newGains: [Float]) {
        guard newGains.count == 5 else { return }
        lock.lock()
        gains = newGains
        revision += 1
        lock.unlock()
    }

    // MARK: - MTAudioProcessingTap

    /// Puts the EQ's tap on an item — and, for a clip that stops mid-song, a fade over its
    /// last `fadeOut` seconds rather than a cut.
    func attachToPlayerItem(_ item: AVPlayerItem, fadeOut: TimeInterval? = nil) {
        Task { await attach(to: item, fadeOut: fadeOut) }
    }

    /// The same, finished when the tap is in place — for an item that must sound right from
    /// its first sample, like a song taking over from its preview mid-phrase.
    func attach(to item: AVPlayerItem, fadeOut: TimeInterval? = nil) async {
        let tracks: [AVAssetTrack]
        do {
            tracks = try await item.asset.loadTracks(withMediaType: .audio)
        } catch {
            AppLogger.shared.log("⚠️ EQ: loadTracks error: \(error.localizedDescription)")
            return
        }
        guard let track = tracks.first else {
            AppLogger.shared.log("⚠️ EQ: no audio track found")
            return
        }

        // Each tap carries its own filter memory: two can run at once — a preview and its
        // song, crossing over — and one shared set of delay lines garbles both.
        let context = Unmanaged.passRetained(
            EQTapContext(manager: self, transition: transitionFilter(for: item))
        ).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: context,
            `init`: eqTapInit,
            finalize: eqTapFinalize,
            prepare: eqTapPrepare,
            unprepare: eqTapUnprepare,
            process: eqTapProcess
        )

        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects, &tap
        )

        guard status == noErr, let audioTap = tap else {
            Unmanaged<EQTapContext>.fromOpaque(context).release()
            AppLogger.shared.log("❌ EQ: tap creation failed (\(status))")
            return
        }

        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = audioTap
        if let fadeOut, let length = try? await item.asset.load(.duration),
           length.isNumeric, length.seconds > fadeOut * 2 {
            let fade = CMTime(seconds: fadeOut, preferredTimescale: 600)
            params.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                 timeRange: CMTimeRange(start: length - fade, duration: fade))
        }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = [params]

        await MainActor.run {
            item.audioMix = audioMix
        }
        AppLogger.shared.log("🎛️ EQ tap attached")
    }

    /// The gains and their revision, read together.
    fileprivate func snapshot() -> (gains: [Float], revision: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (gains, revision)
    }

    // MARK: - Biquad

    fileprivate static func makeSetup(gains: [Float], sampleRate: Float) -> vDSP_biquad_Setup? {
        guard !gains.allSatisfy({ $0 == 0 }) else { return nil }
        var coefficients = [Double]()
        for (i, freq) in EQPreset.bandFrequencies.enumerated() {
            coefficients.append(contentsOf: peakingEQ(freq: freq, gain: gains[i], Q: 1.0, sr: sampleRate))
        }
        return vDSP_biquad_CreateSetup(&coefficients, UInt(5))
    }

    private static func peakingEQ(freq: Float, gain: Float, Q: Float, sr: Float) -> [Double] {
        guard gain != 0 else { return [1, 0, 0, 0, 0] }
        let A = pow(10.0, Double(gain) / 40.0)
        let w0 = 2.0 * Double.pi * Double(freq) / Double(sr)
        let alpha = sin(w0) / (2.0 * Double(Q))
        let cosW0 = cos(w0)
        let a0 = 1.0 + alpha / A
        return [
            (1.0 + alpha * A) / a0,
            (-2.0 * cosW0)    / a0,
            (1.0 - alpha * A) / a0,
            (-2.0 * cosW0)    / a0,
            (1.0 - alpha / A) / a0
        ]
    }
}

// MARK: - One tap's state

/// The low shelf a transition pulls out of a song while two are blended.
///
/// The player sets how far the shelf is in — 0 flat, 1 fully cut — as the blend moves; the
/// song's tap reads it and smooths the change sample by sample, so nothing steps.
final class TransitionFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var cut: Float = 0

    /// 0 leaves the song alone; 1 takes about 12 dB off its lows.
    func setCut(_ level: Float) {
        let clamped = min(max(level, 0), 1)
        lock.lock()
        cut = clamped
        lock.unlock()
    }

    fileprivate var cutLevel: Float {
        lock.lock()
        defer { lock.unlock() }
        return cut
    }
}

/// A tap's filters and their memory, rebuilt when the gains or the sample rate change.
/// Only the audio thread of its own tap touches it, apart from creation and release.
private final class EQTapContext {
    let manager: EqualizerManager
    let transition: TransitionFilter
    private var setup: vDSP_biquad_Setup?
    private var builtRevision = -1
    private var sampleRate: Float = 44100
    private var delayBuffers: [[Float]] = EQTapContext.freshDelays()

    /// The transition's low shelf: a one-pole split, so its gain can move every sample
    /// without rebuilding a biquad on the audio thread. At full cut it takes ~12 dB out of
    /// the lows and leaves everything above them alone.
    private static let shelfFrequency: Float = 120
    private static let shelfCut: Float = 0.75
    private var shelfCoefficient: Float = 0
    private var shelfSmoothing: Float = 0
    private var shelfLevel: Float = 0
    private var shelfState: [Float] = [0, 0]

    init(manager: EqualizerManager, transition: TransitionFilter) {
        self.manager = manager
        self.transition = transition
    }

    deinit { if let setup { vDSP_biquad_DestroySetup(setup) } }

    private static func freshDelays() -> [[Float]] {
        [[Float](repeating: 0, count: 12), [Float](repeating: 0, count: 12)]
    }

    func prepare(sampleRate newRate: Float) {
        sampleRate = newRate
        delayBuffers = Self.freshDelays()
        builtRevision = -1
        shelfCoefficient = 1 - Float(exp(-2 * Double.pi * Double(Self.shelfFrequency) / Double(newRate)))
        // A few tens of milliseconds: long enough to round the player's 50 ms steps, short
        // enough that the swap lands where the blend says it does.
        shelfSmoothing = 1 - Float(exp(-1 / (0.04 * Double(newRate))))
        shelfLevel = transition.cutLevel
        shelfState = [0, 0]
    }

    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
        let current = manager.snapshot()
        if current.revision != builtRevision {
            if let old = setup { vDSP_biquad_DestroySetup(old) }
            setup = EqualizerManager.makeSetup(gains: current.gains, sampleRate: sampleRate)
            builtRevision = current.revision
        }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        applyEqualizer(to: buffers, frames: frames)
        applyTransition(to: buffers, frames: frames)
    }

    private func applyEqualizer(to buffers: UnsafeMutableAudioBufferListPointer, frames: CMItemCount) {
        guard let setup else { return }
        if buffers.count >= 2 {
            // Non-interleaved
            for ch in 0..<min(buffers.count, 2) {
                guard let data = buffers[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                vDSP_biquad(setup, &delayBuffers[ch], data, 1, data, 1, vDSP_Length(frames))
            }
        } else if buffers.count == 1, let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
            // Interleaved
            let channels = Int(buffers[0].mNumberChannels)
            if channels >= 2 {
                vDSP_biquad(setup, &delayBuffers[0], data, vDSP_Stride(channels), data, vDSP_Stride(channels), vDSP_Length(frames))
                vDSP_biquad(setup, &delayBuffers[1], data.advanced(by: 1), vDSP_Stride(channels), data.advanced(by: 1), vDSP_Stride(channels), vDSP_Length(frames))
            } else {
                vDSP_biquad(setup, &delayBuffers[0], data, 1, data, 1, vDSP_Length(frames))
            }
        }
    }

    /// One-pole low shelf, mixed in by `shelfLevel`: at 0 the samples pass untouched, at 1
    /// the lows sit about 12 dB down. The level is moved toward the player's target once a
    /// buffer and eased per sample, so the player's ten updates a second never step.
    private func applyTransition(to buffers: UnsafeMutableAudioBufferListPointer, frames: CMItemCount) {
        let target = transition.cutLevel
        let count = Int(frames)
        guard count > 0 else { return }
        if target == 0, shelfLevel < 0.0001 {
            shelfLevel = 0
            return
        }
        if buffers.count >= 2 {
            for ch in 0..<min(buffers.count, 2) {
                guard let data = buffers[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                applyShelf(to: data, stride: 1, frames: count, channel: ch, target: target)
            }
        } else if buffers.count == 1, let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
            let channels = Int(buffers[0].mNumberChannels)
            if channels >= 2 {
                applyShelf(to: data, stride: channels, frames: count, channel: 0, target: target)
                applyShelf(to: data.advanced(by: 1), stride: channels, frames: count, channel: 1, target: target)
            } else {
                applyShelf(to: data, stride: 1, frames: count, channel: 0, target: target)
            }
        }
    }

    private func applyShelf(
        to data: UnsafeMutablePointer<Float>,
        stride: Int,
        frames: Int,
        channel: Int,
        target: Float
    ) {
        var level = shelfLevel
        var low = shelfState[min(channel, 1)]
        let coefficient = shelfCoefficient
        let smoothing = shelfSmoothing
        for frame in 0..<frames {
            let index = frame * stride
            low += coefficient * (data[index] - low)
            level += (target - level) * smoothing
            data[index] -= level * Self.shelfCut * low
        }
        shelfLevel = level
        shelfState[min(channel, 1)] = low
    }
}

// MARK: - Tap Callbacks

private func eqTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    tapStorageOut.pointee = clientInfo
}

/// The tap is gone: its context, retained when the tap was made, goes with it.
private func eqTapFinalize(tap: MTAudioProcessingTap) {
    Unmanaged<EQTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private func eqTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let context = Unmanaged<EQTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    context.prepare(sampleRate: Float(processingFormat.pointee.mSampleRate))
}

private func eqTapUnprepare(tap: MTAudioProcessingTap) {}

private func eqTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut
    )
    guard status == noErr else { return }
    let context = Unmanaged<EQTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    context.process(bufferListInOut, frames: numberFrames)
}
