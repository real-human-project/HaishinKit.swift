import AVFoundation
import Foundation
import Testing

@testable import HaishinKit

@Suite struct AudioCodecTests {
    @Test func aacTimestampsPreserveCaptureTimeAcrossRestartAndDrain() async throws {
        let encoder = HaishinKit.AudioCodec()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let outputFormat = try #require(AudioCodecSettings.Format.aac.makeOutputAudioFormat(format, sampleRate: 0, channelMap: nil))
        let converter = try #require(AVAudioConverter(from: format, to: outputFormat))
        let priming = Double(converter.primeInfo.leadingFrames) / format.sampleRate
        #expect(priming > 0)
        for start in [0.0, 10.0, 20.0] {
            let output = encoder.outputStream
            encoder.startRunning()
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096 + 500))
            pcm.frameLength = pcm.frameCapacity
            pcm.floatChannelData![0].initialize(repeating: 0, count: Int(pcm.frameLength))
            encoder.append(pcm, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)))
            encoder.finishEncoding()
            var times: [Double] = []
            for await (buffer, time) in output {
                times.append(time.makeTime().seconds)
                encoder.releaseOutputBuffer(buffer)
            }
            #expect(times.count >= 5)
            for (index, time) in times.enumerated() {
                #expect(abs(time + priming - (start + Double(index) * 1024 / format.sampleRate)) < 0.000001)
            }
        }
    }

    @Test func invalidAudioAnchorsAreRejected() {
        let clock = AudioTime()
        clock.anchor(.invalid, sampleRate: 48_000)
        #expect(!clock.hasAnchor)
        clock.anchor(CMTime(value: 48_000, timescale: 48_000), sampleRate: 48_000)
        #expect(abs(clock.at.makeTime().seconds - 1) < 0.000001)
    }

    @Test func aacReanchorsAfterInputFormatChanges() async throws {
        let encoder = HaishinKit.AudioCodec()
        let output = encoder.outputStream
        encoder.startRunning()
        var priming: [AVAudioChannelCount: Double] = [:]
        for channels: AVAudioChannelCount in [1, 2] {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
            let outputFormat = try #require(AudioCodecSettings.Format.aac.makeOutputAudioFormat(format, sampleRate: 0, channelMap: nil))
            let converter = try #require(AVAudioConverter(from: format, to: outputFormat))
            priming[channels] = Double(converter.primeInfo.leadingFrames) / format.sampleRate
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            pcm.frameLength = pcm.frameCapacity
            for channel in 0..<Int(channels) {
                pcm.floatChannelData![channel].initialize(repeating: 0, count: Int(pcm.frameLength))
            }
            encoder.append(pcm, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: Double(channels) * 10)))
        }
        encoder.finishEncoding()
        var counts: [AVAudioChannelCount: Int] = [:]
        for await (buffer, time) in output {
            let channels = buffer.format.channelCount
            let index = counts[channels, default: 0]
            let leading = try #require(priming[channels])
            #expect(abs(time.makeTime().seconds + leading - (Double(channels) * 10 + Double(index) * 1024 / 48_000)) < 0.000001)
            counts[channels] = index + 1
            encoder.releaseOutputBuffer(buffer)
        }
        #expect(counts[1, default: 0] > 0)
        #expect(counts[2, default: 0] > 0)
    }

    @Test func aac_44100hz_step_1024() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(44100, numSamples: 1024) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 44100)
    }

    @Test func aac_48000hz_step_1024() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(48000.0, numSamples: 1024) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 48000)
    }

    @Test func aac_24000hz_step_1024() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(24000.0, numSamples: 1024) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 24000)
    }

    @Test func aac_16000hz_step_1024() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(16000.0, numSamples: 1024) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 16000)
    }

    @Test func aac_8000hz_step_256() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(8000.0, numSamples: 256) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 8000)
    }

    @Test func aac_8000hz_step_960() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(8000.0, numSamples: 960) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 8000)
    }

    @Test func aac_44100hz_step_1224() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(44100.0, numSamples: 1224) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
    }

    @Test func aac_1_channel_to_2_channel() {
        let encoder = HaishinKit.AudioCodec()
        encoder.settings = .init(downmix: false, channelMap: [0, 0])
        encoder.startRunning()
        for _ in 0..<10 {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(44100.0, numSamples: 1024) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.channelCount == 2)
    }

    @Test func aac_44100_any_steps() {
        let numSamples: [Int] = [1024, 1024, 1028, 1024, 1028, 1028, 962, 962, 960, 2237, 2236]
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        for numSample in numSamples {
            if let sampleBuffer = AVAudioPCMBufferFactory.makeSinWave(44100.0, numSamples: numSample) {
                encoder.append(sampleBuffer, when: .init())
            }
        }
        #expect(encoder.outputFormat?.sampleRate == 44100)
    }

    @Test func test3Channel_withoutCrash() {
        let encoder = HaishinKit.AudioCodec()
        encoder.startRunning()
        if let sampleBuffer = CMAudioSampleBufferFactory.makeSilence(44100, numSamples: 256, channels: 3) {
            encoder.append(sampleBuffer)
        }
    }
}
