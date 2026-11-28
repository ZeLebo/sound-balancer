import Accelerate
import Foundation
import Synchronization

// The IO callback owns the FFT buffers. The menu reads only the published snapshot.
final class OutputSpectrum: @unchecked Sendable {
    let enabled = Atomic<Bool>(false)
    private let snapshot = Atomic<UInt64>(0)
    private let setup: FFTSetup
    private let exponent: vDSP_Length
    private let window: [Float]
    private let bins: [Range<Int>]
    private let normalization: Float
    private var left: [Float]
    private var right: [Float]
    private var index = 0

    init?(rate: Double) {
        let power = max(11, Int(ceil(log2(rate / 24))))
        let length = 1 << power
        exponent = vDSP_Length(power)
        guard let setup = vDSP_create_fftsetup(exponent, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        window = (0..<length).map { 0.5 - 0.5 * cos(2 * .pi * Float($0) / Float(length)) }
        normalization = 1 / (2 * Float(length) * window.reduce(0) { $0 + $1 * $1 })
        left = Array(repeating: 0, count: length)
        right = Array(repeating: 0, count: length)

        let frequencies = EqualizerSettings.frequencies
        let boundaries = zip(frequencies, frequencies.dropFirst()).map { sqrt($0 * $1) }
        let limits = [1] + boundaries.map { min(length / 2, Int(ceil($0 * Double(length) / rate))) } + [length / 2]
        bins = zip(limits, limits.dropFirst()).map { $0..<$1 }
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func setEnabled(_ value: Bool) {
        enabled.store(value, ordering: .relaxed)
        snapshot.store(0, ordering: .relaxed)
    }

    func append(_ sample: SIMD2<Float>) {
        left[index] = sample.x * window[index]
        right[index] = sample.y * window[index]
        index += 1
        if index == left.count {
            calculate()
            index = 0
        }
    }

    func reset() {
        index = 0
        if snapshot.load(ordering: .relaxed) != 0 { snapshot.store(0, ordering: .relaxed) }
    }

    var powers: [Float] {
        let value = snapshot.load(ordering: .relaxed)
        return bins.indices.map { index in
            let code = UInt8(truncatingIfNeeded: value >> (8 * index))
            return code == 0 ? 0 : pow(10, (Float(code) - 120) / 10)
        }
    }

    private func calculate() {
        // One complex transform encodes two channels. Mirrored bins recover the
        // combined channel energy even when left and right have opposite phase.
        left.withUnsafeMutableBufferPointer { real in
            right.withUnsafeMutableBufferPointer { imaginary in
                var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, exponent, FFTDirection(FFT_FORWARD))
            }
        }
        let length = left.count
        var packed: UInt64 = 0
        for (band, range) in bins.enumerated() {
            var energy: Float = 0
            for bin in range {
                let mirror = length - bin
                energy += left[bin] * left[bin] + right[bin] * right[bin]
                energy += left[mirror] * left[mirror] + right[mirror] * right[mirror]
            }
            let power = energy * normalization
            if power.isFinite, power > 1e-12 {
                let code = UInt64(min(240, max(1, (120 + 10 * log10(power)).rounded())))
                packed |= code << (8 * band)
            }
        }
        snapshot.store(packed, ordering: .relaxed)
    }
}
