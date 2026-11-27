import AVFoundation
import Foundation

@main
enum Tone {
    static func main() throws {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let frames: AVAudioFrameCount = 48_000 * 6
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        let channels = buffer.floatChannelData!
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            let db = frame < 48_000 * 3 ? -42.0 : -22.0
            let sample = Float(sqrt(2) * pow(10, db / 20) * sin(2 * .pi * 440 * Double(frame) / 48_000))
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        node.scheduleBuffer(buffer, at: nil, options: .loops)
        node.play()
        RunLoop.main.run(until: Date().addingTimeInterval(120))
    }
}
