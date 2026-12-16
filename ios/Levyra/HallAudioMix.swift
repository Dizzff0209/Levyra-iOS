import AVFoundation
import MediaToolbox

enum HallAudioMix {
    private final class State {
        var left: HallReverb?
        var right: HallReverb?

        func prepare(_ format: AudioStreamBasicDescription) {
            left = nil
            right = nil
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  format.mBitsPerChannel == 32,
                  (1...2).contains(format.mChannelsPerFrame),
                  (8_000...192_000).contains(format.mSampleRate) else { return }
            let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let stride = planar ? 1 : format.mChannelsPerFrame
            guard format.mBytesPerFrame == stride * UInt32(MemoryLayout<Float>.stride) else { return }
            left = HallReverb(sampleRate: format.mSampleRate)
            if format.mChannelsPerFrame == 2 {
                right = HallReverb(sampleRate: format.mSampleRate, right: true)
            }
        }

        func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, reset: Bool) {
            guard let left, frames > 0 else { return }
            if reset {
                left.reset()
                right?.reset()
            }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            if buffers.count == 1 {
                let buffer = buffers[0]
                let channels = right == nil ? 1 : 2
                guard buffer.mNumberChannels == UInt32(channels),
                      let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
                let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.stride * channels))
                left.process(samples, count: count, stride: channels)
                right?.process(samples.advanced(by: 1), count: count, stride: channels)
            } else if buffers.count == 2, let right {
                for index in buffers.indices {
                    let buffer = buffers[index]
                    guard buffer.mNumberChannels == 1,
                          let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
                    (index == 0 ? left : right).process(samples, count: count, stride: 1)
                }
            }
        }
    }

    static func make(track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: Int32(kMTAudioProcessingTapCallbacksVersion_0),
            clientInfo: nil,
            init: { _, _, storage in
                storage.pointee = Unmanaged.passRetained(State()).toOpaque()
            },
            finalize: { tap in
                Unmanaged<State>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                HallAudioMix.state(for: tap).prepare(format.pointee)
            },
            unprepare: { tap in
                let state = HallAudioMix.state(for: tap)
                state.left = nil
                state.right = nil
            },
            process: { tap, frames, _, buffers, produced, flags in
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flags, nil, produced)
                guard status == noErr else {
                    produced.pointee = 0
                    return
                }
                HallAudioMix.state(for: tap).process(
                    buffers, frames: produced.pointee,
                    reset: flags.pointee & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream) != 0
                )
            }
        )
        let location = MTAudioProcessingTapCreationFlags(kMTAudioProcessingTapCreationFlag_PostEffects)
        guard let tap = createTap(MTAudioProcessingTapCreate, callbacks: &callbacks, location: location)
        else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = managedTap(tap)
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private static func createTap<T>(
        _ create: (CFAllocator?, UnsafePointer<MTAudioProcessingTapCallbacks>,
                   MTAudioProcessingTapCreationFlags, UnsafeMutablePointer<T?>) -> OSStatus,
        callbacks: inout MTAudioProcessingTapCallbacks,
        location: MTAudioProcessingTapCreationFlags
    ) -> T? {
        var tap: T?
        guard create(nil, &callbacks, location, &tap) == noErr else { return nil }
        return tap
    }

    private static func managedTap(_ tap: Unmanaged<MTAudioProcessingTap>) -> MTAudioProcessingTap {
        tap.takeRetainedValue()
    }

    private static func managedTap(_ tap: MTAudioProcessingTap) -> MTAudioProcessingTap {
        tap
    }

    private static func state(for tap: MTAudioProcessingTap) -> State {
        Unmanaged<State>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
}
