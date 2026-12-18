import AVFoundation
import Foundation
import Testing
import VideoToolbox

import HaishinKit

@testable import RTMPHaishinKit

private final class VideoOutputObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(CMTime, TimeInterval)] = []

    func record(_ time: CMTime, _ uptime: TimeInterval) {
        lock.withLock { values.append((time, uptime)) }
    }

    var snapshot: [(CMTime, TimeInterval)] { lock.withLock { values } }
}

private final class MediaObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RTMPMediaMessage] = []

    func record(_ message: RTMPMediaMessage) -> Bool {
        lock.withLock { values.append(message) }
        return false
    }

    var snapshot: [RTMPMediaMessage] { lock.withLock { values } }
}

@Suite struct RTMPStreamObservationTests {
    @Test func firstVideoOutputIsOptInAndResettable() async throws {
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        let observations = VideoOutputObservations()
        let first = try makeSample(seconds: 1)
        await stream.append(first)
        #expect(observations.snapshot.isEmpty)

        await stream.setFirstVideoOutputObserver(observations.record)
        let before = ProcessInfo.processInfo.systemUptime
        await stream.append(try makeSample(seconds: 2, codec: kCMVideoCodecType_JPEG))
        #expect(observations.snapshot.isEmpty)
        await stream.append(try makeSample(seconds: 3))
        await stream.append(try makeSample(seconds: 4))
        let initial = observations.snapshot
        #expect(initial.count == 1)
        #expect(initial.first?.0.seconds == 3)
        #expect(initial.first.map { $0.1 >= before && $0.1 <= ProcessInfo.processInfo.systemUptime } == true)

        await stream.setFirstVideoOutputObserver(observations.record)
        await stream.append(try makeSample(seconds: 5))
        await stream.append(try makeSample(seconds: 6))
        #expect(observations.snapshot.map { $0.0.seconds } == [3, 5])

        await stream.setFirstVideoOutputObserver(observations.record)
        await stream.setFirstVideoOutputObserver(nil)
        await stream.append(try makeSample(seconds: 7))
        #expect(observations.snapshot.count == 2)
    }

    @Test func recordingObserverGetsConfigurationAndAbsoluteTimestampsWithoutPublishing() async throws {
        let connection = RTMPConnection()
        let outgoing = OutgoingStream()
        let stream = RTMPStream(connection: connection, outgoing: outgoing)
        let observations = MediaObservations()
        await stream.setMediaObserver(observations.record)
        await stream.startEncoding()
        let samples = try (0..<4).map { try makeRawSample(index: $0) }
        for sample in samples {
            await stream.append(sample)
        }
        await stream.finishEncoding()
        let messages = observations.snapshot
        let video = messages.filter { $0.type == 9 }
        #expect(video.filter(\.isConfiguration).count == 1)
        let frames = video.filter { !$0.isConfiguration }
        #expect(frames.count == 4)
        #expect(frames.map(\.timestamp) == [0, 33, 66, 100])
        #expect(frames.map(\.presentationTime) == samples.map(\.presentationTimeStamp))
        #expect(video.first?.presentationTime == samples.first?.presentationTimeStamp)
        #expect(frames.first?.isKeyframe == true)
        #expect(video.first?.body.prefix(2) == Data([0x17, 0]))
        #expect(await stream.info.byteCount == 0)
        await stream.append(try makeRawSample(index: 4))
        await stream.finishEncoding()
        #expect(observations.snapshot.count == messages.count)
    }

    @Test func nonReorderedVideoHasNoCompositionBiasForValidAndInvalidDecodeTimes() async throws {
        let stream = RTMPStream(connection: RTMPConnection())
        let observations = MediaObservations()
        await stream.setMediaObserver(observations.record)
        let samples = [
            try makeSample(seconds: 1, decodeSeconds: 1),
            try makeSample(seconds: 2),
            try makeSample(seconds: 3, decodeSeconds: 3)
        ]
        for sample in samples {
            await stream.append(sample)
        }
        let frames = observations.snapshot.filter { !$0.isConfiguration }
        #expect(frames.count == samples.count)
        #expect(frames.map(\.timestamp) == [0, 1000, 2000])
        #expect(frames.map(\.presentationTime) == samples.map(\.presentationTimeStamp))
        #expect(frames.map { $0.body.subdata(in: 2..<5) } == Array(repeating: Data([0, 0, 0]), count: samples.count))
    }

    @Test func externalOutgoingSurvivesBuilderLegPublishCloseAndDelete() async throws {
        let outgoing = OutgoingStream()
        let connection = RTMPConnection()
        let recording = RTMPStream(connection: connection, outgoing: outgoing)
        let first = RTMPStream(connection: connection, fcPublishName: "first", outgoing: outgoing)
        let second = RTMPStream(connection: connection)
        await second.useOutgoing(outgoing)
        let observations = MediaObservations()
        await recording.setMediaObserver(observations.record)
        await recording.startEncoding()
        await recording.append(try makeRawSample(index: 0))
        try await publish(first, metadata: { $0 })
        #expect(await first.metadata.dict.count == 1)
        #expect(await first.metadata.dict["duration"] as? Int == 0)
        try await close(first)
        try await publish(second, metadata: { $0 })
        #expect(await second.metadata.dict.count == 1)
        #expect(await second.metadata.dict["duration"] as? Int == 0)
        await second.deleteStream()
        await recording.append(try makeRawSample(index: 1))
        await recording.append(try makeRawSample(index: 2))
        await recording.finishEncoding()
        #expect(observations.snapshot.filter { $0.type == 9 && !$0.isConfiguration }.map(\.timestamp) == [0, 33, 66])
        try await close(second)
    }

    @Test func finishEncodingDrainsQueuedVideoAndPartialAACBeforeReturning() async throws {
        let outgoing = OutgoingStream()
        let stream = RTMPStream(connection: RTMPConnection(), outgoing: outgoing)
        let observations = MediaObservations()
        await stream.setMediaObserver(observations.record)
        await stream.startEncoding()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1500))
        pcm.frameLength = 1500
        pcm.floatChannelData![0].initialize(repeating: 0, count: 1500)
        await stream.append(pcm, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1)))
        for index in 0..<12 {
            await stream.append(try makeRawSample(index: index))
        }
        await stream.finishEncoding()
        let messages = observations.snapshot
        #expect(messages.filter { $0.type == 9 && !$0.isConfiguration }.count == 12)
        #expect(messages.filter { $0.type == 8 && $0.isConfiguration }.count == 1)
        let audioFrames = messages.filter { $0.type == 8 && !$0.isConfiguration }
        #expect(audioFrames.count >= 2)
        for (index, frame) in audioFrames.enumerated() {
            #expect(frame.presentationTime.isValid)
            let expectedSeconds = 1 + Double(index + 1) * 1024 / 48_000
            #expect(abs(frame.presentationTime.seconds - expectedSeconds) < 0.000001)
        }
        #expect(messages.first { $0.type == 8 && $0.isConfiguration }?.presentationTime == audioFrames.first?.presentationTime)
        await stream.append(pcm, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 2)))
        #expect(observations.snapshot.count == messages.count)
    }

    @Test func finishEncodingIncludesMixerInputsOfferedBeforeCutoff() async throws {
        let stream = RTMPStream(connection: RTMPConnection(), outgoing: OutgoingStream())
        let observations = MediaObservations()
        await stream.setMediaObserver(observations.record)
        await stream.startEncoding()
        let video = try (0..<4).map { try makeRawSample(index: $0) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1500))
        audio.frameLength = 1500
        audio.floatChannelData![0].initialize(repeating: 0, count: 1500)
        await stream.offerMixerInputsAndFinish(
            video, audio: audio, mixer: MediaMixer(captureSessionMode: .manual)
        )
        let messages = observations.snapshot
        #expect(messages.filter { $0.type == 9 && !$0.isConfiguration }.map(\.timestamp) == [0, 33, 66, 100])
        #expect(messages.filter { $0.type == 8 && !$0.isConfiguration }.count >= 2)
    }

    @Test func observerCanGateConstructedMessagesAndSendMediaRequiresPublishing() async throws {
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        let message = RTMPMediaMessage(type: 9, body: Data([0x17, 1, 0, 0, 0, 1]), timestamp: 0x01000001, isKeyframe: true, isConfiguration: false)
        #expect(await stream.sendMedia(message) == false)
        try await publish(stream)
        let before = await stream.info.byteCount
        #expect(await stream.sendMedia(message))
        #expect(await stream.info.byteCount == before + message.body.count)
        let observations = MediaObservations()
        await stream.setMediaObserver(observations.record)
        await stream.append(try makeSample(seconds: 1))
        await stream.append(try makeSample(seconds: 2))
        await stream.append(try makeSample(seconds: 2))
        #expect(observations.snapshot.map(\.timestamp) == [0, 1000])
        #expect(await stream.info.byteCount == before + message.body.count)
        try await close(stream)
        #expect(await stream.sendMedia(message) == false)
    }

    private func publish(_ stream: RTMPStream, metadata: @escaping @Sendable (AMFObject) -> AMFObject? = { _ in nil }) async throws {
        let publishing = Task { try await stream.publish("test", metadata: metadata) }
        try await wait(for: .publish, on: stream)
        await respond("NetStream.Publish.Start", on: stream)
        _ = try await publishing.value
    }

    private func close(_ stream: RTMPStream) async throws {
        let closing = Task { try await stream.close() }
        try await wait(for: .idle, on: stream)
        await respond("NetStream.Unpublish.Success", on: stream)
        _ = try await closing.value
    }

    private func wait(for state: StreamReadyState, on stream: RTMPStream) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await stream.readyState != state && ContinuousClock.now < deadline {
            await Task.yield()
        }
        try #require(await stream.readyState == state)
    }

    private func respond(_ code: String, on stream: RTMPStream) async {
        await stream.dispatch(RTMPCommandMessage(
            streamId: 0, transactionId: 0, objectEncoding: .amf0,
            commandName: "onStatus", commandObject: nil,
            arguments: [["level": "status", "code": code] as AMFObject]
        ), type: .zero)
    }

    private func makeRawSample(index: Int) throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 192, 108, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary, &image) == kCVReturnSuccess)
        let pixelBuffer = try #require(image)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        memset(try #require(CVPixelBufferGetBaseAddress(pixelBuffer)), 0, CVPixelBufferGetDataSize(pixelBuffer))
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        var format: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format) == noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: Int64(30 + index), timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        #expect(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: try #require(format), sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr)
        return try #require(sample)
    }

    private func makeSample(seconds: Double, codec: CMVideoCodecType = kCMVideoCodecType_H264, decodeSeconds: Double? = nil) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codec,
            width: 16,
            height: 16,
            extensions: nil,
            formatDescriptionOut: &format
        ) == noErr)
        var block: CMBlockBuffer?
        #expect(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: 6,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 6,
            flags: 0,
            blockBufferOut: &block
        ) == noErr)
        let data = Data([0, 0, 0, 2, 0x65, 0x80])
        let dataBuffer = try #require(block)
        #expect(data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: dataBuffer, offsetIntoDestination: 0, dataLength: data.count)
        } == noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 600),
            decodeTimeStamp: decodeSeconds.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
        )
        var size = data.count
        var sample: CMSampleBuffer?
        let formatDescription = try #require(format)
        #expect(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: dataBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ) == noErr)
        return try #require(sample)
    }
}

private extension RTMPStream {
    func offerMixerInputsAndFinish(_ video: [CMSampleBuffer], audio: AVAudioPCMBuffer, mixer: MediaMixer) async {
        for sample in video {
            self.mixer(mixer, didOutput: sample)
        }
        self.mixer(mixer, didOutput: audio, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1)))
        await finishEncoding()
    }
}
