import CoreAudio
import Foundation

/// Moves non-Sendable pointers into concurrent test code; the tests guarantee exclusivity.
struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
}

/// Owns an interleaved float buffer and exposes it as a single-buffer AudioBufferList.
final class InterleavedBuffer {
    let channels: Int
    let frames: Int
    let data: UnsafeMutablePointer<Float>
    var list: AudioBufferList

    init(channels: Int, frames: Int) {
        self.channels = channels
        self.frames = frames
        data = .allocate(capacity: channels * frames)
        data.initialize(repeating: 0, count: channels * frames)
        list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(channels * frames * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(data)))
    }

    deinit {
        data.deallocate()
    }

    subscript(frame: Int, channel: Int) -> Float {
        get { data[frame * channels + channel] }
        set { data[frame * channels + channel] = newValue }
    }
}

func timeStamp(sample: Double, host: UInt64, rateScalar: Double) -> AudioTimeStamp {
    var ts = AudioTimeStamp()
    ts.mSampleTime = sample
    ts.mHostTime = host
    ts.mRateScalar = rateScalar
    ts.mFlags = [.sampleTimeValid, .hostTimeValid, .rateScalarValid]
    return ts
}

/// Deterministic xorshift so simulations are reproducible.
struct XorShift {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    /// Uniform in [-1, 1).
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 52) * 2.0 - 1.0
    }
}
