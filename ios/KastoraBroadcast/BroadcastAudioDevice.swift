// Feeds ReplayKit audio into WebRTC. A broadcast extension cannot let WebRTC open the
// microphone itself, so this stands in for the audio device: 48 kHz, mono, 16 bit.
import AVFoundation
import CoreMedia
import WebRTC

final class BroadcastAudioDevice: NSObject, RTCAudioDevice {
    enum Source { case app, microphone }

    private static let sampleRate = 48_000.0
    private static let chunk = 480 // 10 ms
    private static let maxBuffered = 9_600 // 200 ms; older audio is dropped

    private let useAppAudio: Bool
    private let useMicrophone: Bool
    private let queue = DispatchQueue(label: "com.kastora.audio")

    private weak var delegate: RTCAudioDeviceDelegate?
    private var samples: [Source: [Int16]] = [.app: [], .microphone: []]
    private var converters: [Source: AVAudioConverter] = [:]
    private var sampleTime = 0.0

    init(useAppAudio: Bool, useMicrophone: Bool) {
        self.useAppAudio = useAppAudio
        self.useMicrophone = useMicrophone
        super.init()
    }

    func push(_ sample: CMSampleBuffer, source: Source) {
        guard source == .app ? useAppAudio : useMicrophone else { return }
        queue.sync {
            guard isRecording, let converted = convert(sample, source: source) else { return }
            samples[source]?.append(contentsOf: converted)
            if let count = samples[source]?.count, count > Self.maxBuffered {
                samples[source]?.removeFirst(count - Self.maxBuffered)
            }
            // The microphone, when on, sets the pace because it never goes quiet.
            if source == (useMicrophone ? .microphone : .app) { deliver() }
        }
    }

    private func deliver() {
        guard let delegate else { return }
        let clock: Source = useMicrophone ? .microphone : .app
        while (samples[clock]?.count ?? 0) >= Self.chunk {
            var mixed = [Int16](repeating: 0, count: Self.chunk)
            for source in [Source.app, .microphone] {
                let available = min(Self.chunk, samples[source]?.count ?? 0)
                for i in 0..<available {
                    let sum = Int32(mixed[i]) + Int32(samples[source]![i])
                    mixed[i] = Int16(clamping: sum)
                }
                samples[source]?.removeFirst(available)
            }
            var flags = AudioUnitRenderActionFlags()
            var time = AudioTimeStamp()
            time.mSampleTime = sampleTime
            time.mHostTime = mach_absolute_time()
            time.mFlags = [.sampleTimeValid, .hostTimeValid]
            sampleTime += Double(Self.chunk)
            mixed.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count),
                                          mData: raw.baseAddress))
                _ = delegate.deliverRecordedData(&flags, &time, 1, UInt32(Self.chunk), &list, nil, nil)
            }
        }
    }

    /// ReplayKit audio is interleaved 16-bit PCM, sometimes big endian, at 44.1 or 48 kHz.
    private func convert(_ sample: CMSampleBuffer, source: Source) -> [Int16]? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mBitsPerChannel == 16, format.mFormatFlags & kAudioFormatFlagIsFloat == 0,
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }

        let length = CMBlockBufferGetDataLength(block)
        var raw = [Int16](repeating: 0, count: length / 2)
        let copied = raw.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        if format.mFormatFlags & kAudioFormatFlagIsBigEndian != 0 {
            raw = raw.map { Int16(bigEndian: $0) }
        }

        let channels = max(1, Int(format.mChannelsPerFrame))
        let frames = raw.count / channels
        guard frames > 0,
              let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: format.mSampleRate,
                                              channels: 1, interleaved: true),
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        input.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames {
            var sum = 0
            for channel in 0..<channels { sum += Int(raw[frame * channels + channel]) }
            input.int16ChannelData![0][frame] = Int16(sum / channels)
        }
        if format.mSampleRate == Self.sampleRate {
            return Array(UnsafeBufferPointer(start: input.int16ChannelData![0], count: frames))
        }

        if converters[source]?.inputFormat != inputFormat {
            guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate,
                                                   channels: 1, interleaved: true) else { return nil }
            converters[source] = AVAudioConverter(from: inputFormat, to: outputFormat)
        }
        let capacity = AVAudioFrameCount(Double(frames) * Self.sampleRate / format.mSampleRate) + 32
        guard let converter = converters[source],
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)
        else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard error == nil else { return nil }
        return Array(UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength)))
    }

    // MARK: - RTCAudioDevice (record only; the extension never plays audio)

    var deviceInputSampleRate: Double { Self.sampleRate }
    var inputIOBufferDuration: TimeInterval { 0.01 }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { 0 }
    var deviceOutputSampleRate: Double { Self.sampleRate }
    var outputIOBufferDuration: TimeInterval { 0.01 }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { 0 }

    private(set) var isInitialized = false
    private(set) var isPlayoutInitialized = false
    private(set) var isPlaying = false
    private(set) var isRecordingInitialized = false
    private(set) var isRecording = false

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        self.delegate = delegate
        isInitialized = true
        return true
    }

    func terminateDevice() -> Bool {
        delegate = nil
        isInitialized = false
        return true
    }

    func initializePlayout() -> Bool {
        isPlayoutInitialized = true
        return true
    }

    func startPlayout() -> Bool {
        isPlaying = true
        return true
    }

    func stopPlayout() -> Bool {
        isPlaying = false
        return true
    }

    func initializeRecording() -> Bool {
        isRecordingInitialized = true
        return true
    }

    func startRecording() -> Bool {
        isRecording = true
        return true
    }

    func stopRecording() -> Bool {
        isRecording = false
        return true
    }
}
