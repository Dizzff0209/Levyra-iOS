final class HallReverb {
    private struct Delay {
        let samples: UnsafeMutablePointer<Float>
        let length: Int
        var index = 0
        var low: Float = 0

        init(_ seconds: Double, _ sampleRate: Double) {
            length = max(1, Int(seconds * sampleRate))
            samples = .allocate(capacity: length)
            samples.initialize(repeating: 0, count: length)
        }

        mutating func write(_ value: Float) {
            samples[index] = value
            index += 1
            if index == length { index = 0 }
        }

        mutating func comb(_ input: Float) -> Float {
            let delayed = samples[index]
            low = 0.70 * delayed + 0.30 * low
            write(input + 0.86 * low)
            return delayed
        }

        mutating func diffuse(_ input: Float) -> Float {
            let delayed = samples[index]
            let output = delayed - 0.5 * input
            write(input + 0.5 * output)
            return output
        }

        mutating func reset() {
            samples.update(repeating: 0, count: length)
            index = 0
            low = 0
        }

        func free() {
            samples.deinitialize(count: length)
            samples.deallocate()
        }
    }

    private var first: Delay
    private var second: Delay
    private var third: Delay
    private var fourth: Delay
    private var diffusion: Delay

    init(sampleRate: Double, right: Bool = false) {
        let shift = right ? 0.0013 : 0
        first = Delay(0.0297 + shift, sampleRate)
        second = Delay(0.0371 + shift, sampleRate)
        third = Delay(0.0411 + shift, sampleRate)
        fourth = Delay(0.0437 + shift, sampleRate)
        diffusion = Delay(0.0067 + shift, sampleRate)
    }

    deinit {
        first.free()
        second.free()
        third.free()
        fourth.free()
        diffusion.free()
    }

    func reset() {
        first.reset()
        second.reset()
        third.reset()
        fourth.reset()
        diffusion.reset()
    }

    func process(_ samples: UnsafeMutablePointer<Float>, count: Int, stride: Int) {
        var index = 0
        for _ in 0..<count {
            let input = samples[index].isFinite ? samples[index] : 0
            let feed = input * 0.15
            let wet = first.comb(feed) + second.comb(feed) + third.comb(feed) + fourth.comb(feed)
            let output = 0.83 * input + 0.26 * diffusion.diffuse(wet)
            samples[index] = max(-1, min(1, output))
            index += stride
        }
    }
}
