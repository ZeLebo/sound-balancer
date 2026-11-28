import CoreAudio

@main
enum TapStreamFormatChecks {
    private static func pcm(_ rate: Double, _ channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    static func main() throws {
        let stereo = try TapStreamFormat(input: pcm(44_100, 2), outputs: [pcm(44_100, 2)])
        precondition(stereo.sampleRate == 44_100 && stereo.channels == 2)

        let mono = try TapStreamFormat(input: pcm(24_000, 1), outputs: [pcm(24_000, 1)])
        precondition(mono.sampleRate == 24_000 && mono.channels == 1)

        do {
            _ = try TapStreamFormat(input: pcm(48_000, 2), outputs: [pcm(44_100, 2)])
            preconditionFailure("Unsynchronized rates must not share an IO callback")
        } catch TapStreamFormat.Error.mismatchedSampleRates {
            print("Synchronized mono and stereo accepted. Mixed sample rates correctly require a different tap.")
        }
    }
}
