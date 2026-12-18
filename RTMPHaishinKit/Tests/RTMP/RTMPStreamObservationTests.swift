import AVFoundation
import Foundation
import Network
import Testing
import VideoToolbox

@testable import HaishinKit

@testable import RTMPHaishinKit

private final class VideoOutputObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(CMTime, TimeInterval)] = []
    private let notifications = AsyncStream<(CMTime, TimeInterval)>.makeStream()

    var updates: AsyncStream<(CMTime, TimeInterval)> { notifications.stream }

    func record(_ time: CMTime, _ uptime: TimeInterval) {
        lock.withLock { values.append((time, uptime)) }
        notifications.continuation.yield((time, uptime))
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
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func publishedWireTimestampsPreserveCaptureOffsetAcrossTracks(missingAudio: Bool) async throws {
        let listener = try NWListener(using: .tcp)
        let queue = DispatchQueue(label: "RTMPStreamObservationTests.wire")
        let (states, stateUpdates) = AsyncStream<NWListener.State>.makeStream()
        let (peers, newPeers) = AsyncStream<NWConnection>.makeStream()
        listener.stateUpdateHandler = { state in stateUpdates.yield(state) }
        listener.newConnectionHandler = { peer in newPeers.yield(peer) }
        listener.start(queue: queue)
        defer { listener.cancel() }
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        let port = try #require(listener.port)
        let connection = RTMPConnection()
        let connecting = Task { try await connection.connect("rtmp://127.0.0.1:\(port.rawValue)/live") }
        var incoming = peers.makeAsyncIterator()
        let peer = try #require(await incoming.next())
        peer.start(queue: queue)
        defer { peer.cancel() }
        _ = try await receive(1 + RTMPHandshake.sigSize, from: peer)
        var handshake = Data(count: 1 + 2 * RTMPHandshake.sigSize)
        handshake[0] = RTMPHandshake.protocolVersion
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            peer.send(content: handshake, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
        _ = try await receive(RTMPHandshake.sigSize, from: peer)
        let stream = RTMPStream(connection: connection, outgoing: OutgoingStream(), publishOriginWait: missingAudio ? 0.02 : 2)
        for start in [0, 10, 20] {
            let audio = missingAudio ? [] : try await encodedSilence(at: Double(start))
            if !missingAudio { try #require(audio.count >= 2) }
            try await publish(stream)
            let observations = VideoOutputObservations()
            await stream.setFirstVideoOutputObserver(observations.record)
            var firstOutputs = observations.updates.makeAsyncIterator()
            let reading = Task { try await wireMediaTimestamps(from: peer, count: missingAudio ? 2 : 4) }
            let first = CMTime(value: Int64(start * 1000 + 113), timescale: 1000)
            let next = CMTime(value: Int64(start * 1000 + 146), timescale: 1000)
            let beforeWire = await stream.appendBeforeWireOutput(try makeSample(time: first), observations: observations)
            if !missingAudio {
                await stream.append(audio[0].0, when: audio[0].1)
            }
            await stream.append(try makeSample(time: next))
            if !missingAudio {
                await stream.append(audio[1].0, when: audio[1].1)
            }
            let timestamps = try await reading.value
            let firstOutput = try #require(await firstOutputs.next())
            #expect(firstOutput.0 == first)
            #expect(firstOutput.1 >= beforeWire)
            #expect(observations.snapshot.count == 1)
            let videoTimes = try #require(timestamps[.video])
            let expectedFirstVideo = missingAudio ? 0 : Int(CMTimeConvertScale(
                CMTimeSubtract(first, audio[0].1.makeTime()), timescale: 1000, method: .roundTowardNegativeInfinity).value)
            #expect(videoTimes.first == UInt32(expectedFirstVideo))
            try #require(videoTimes.count == 2)
            #expect(abs(Int(videoTimes[1]) - (expectedFirstVideo + 33)) <= 1)
            try #require(timestamps[.audio] == (missingAudio ? nil : [0, 21]))
            let journalObservations = VideoOutputObservations()
            await stream.setFirstVideoOutputObserver(journalObservations.record)
            let journalReading = Task { try await wireMediaTimestamps(from: peer, count: 1) }
            let journalMessage = try #require(RTMPVideoMessage(streamId: 0, timestamp: 200, sampleBuffer: makeSample(time: next)))
            let beforeJournalWire = ProcessInfo.processInfo.systemUptime
            #expect(await stream.sendMedia(RTMPMediaMessage(type: 9, body: journalMessage.payload,
                timestamp: 200, isKeyframe: true, isConfiguration: false, presentationTime: next)))
            #expect(try await journalReading.value[.video] == [200])
            #expect(journalObservations.snapshot.count == 1)
            #expect(journalObservations.snapshot.first?.0 == next)
            #expect(journalObservations.snapshot.first.map { $0.1 >= beforeJournalWire } == true)
            try await close(stream)
        }
        try await connection.close()
        _ = await connecting.result
    }

    @Test func offlineVideoDoesNotReportWireOutput() async throws {
        let stream = RTMPStream(connection: RTMPConnection())
        let observations = VideoOutputObservations()
        await stream.append(try makeSample(seconds: 1))
        await stream.setFirstVideoOutputObserver(observations.record)
        await stream.append(try makeSample(seconds: 2, codec: kCMVideoCodecType_JPEG))
        await stream.append(try makeSample(seconds: 3))
        await stream.append(try makeSample(seconds: 4))
        #expect(observations.snapshot.isEmpty)
        await stream.setFirstVideoOutputObserver(nil)
        await stream.append(try makeSample(seconds: 5))
        #expect(observations.snapshot.isEmpty)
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
        let output = try #require(AudioCodecSettings.Format.aac.makeOutputAudioFormat(format, sampleRate: 0, channelMap: nil))
        let converter = try #require(AVAudioConverter(from: format, to: output))
        let priming = Double(converter.primeInfo.leadingFrames) / format.sampleRate
        for (index, frame) in audioFrames.enumerated() {
            #expect(frame.presentationTime.isValid)
            let expectedSeconds = 1 - priming + Double(index) * 1024 / 48_000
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

    private func encodedSilence(at start: Double) async throws -> [(AVAudioCompressedBuffer, AVAudioTime)] {
        let codec = AudioCodec()
        let output = codec.outputStream
        codec.startRunning()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        pcm.frameLength = pcm.frameCapacity
        pcm.floatChannelData![0].initialize(repeating: 0, count: Int(pcm.frameLength))
        codec.append(pcm, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)))
        codec.finishEncoding()
        var packets: [(AVAudioCompressedBuffer, AVAudioTime)] = []
        for await (buffer, time) in output {
            packets.append((try #require(buffer as? AVAudioCompressedBuffer), time))
        }
        return packets
    }

    private func receive(_ count: Int, maximum: Int? = nil, from peer: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            peer.receive(minimumIncompleteLength: count, maximumLength: maximum ?? count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count >= count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: CocoaError(.fileReadCorruptFile)) }
            }
        }
    }

    private func wireMediaTimestamps(from peer: NWConnection, count: Int) async throws -> [RTMPMessageType: [UInt32]] {
        let timeout = Task {
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            peer.cancel()
        }
        defer { timeout.cancel() }
        let buffer = RTMPChunkBuffer()
        var headers: [UInt16: RTMPChunkMessageHeader] = [:]
        var clocks: [UInt16: UInt32] = [:]
        var result: [RTMPMessageType: [UInt32]] = [:]
        var received = 0
        while received < count {
            let data: Data
            do { data = try await receive(1, maximum: 65536, from: peer) }
            catch NWError.posix(.ECANCELED) { return result }
            catch CocoaError.fileReadCorruptFile { return result }
            buffer.put(data)
            var rollback = buffer.position
            do {
                while buffer.hasRemaining {
                    rollback = buffer.position
                    let (type, id) = try buffer.getBasicHeader()
                    if headers[id] == nil { headers[id] = RTMPChunkMessageHeader() }
                    let header = try #require(headers[id])
                    try buffer.getMessageHeader(type, messageHeader: header)
                    guard let message = header.makeMessage() else { continue }
                    header.reset()
                    clocks[id] = type == .zero ? message.timestamp : clocks[id, default: 0] &+ message.timestamp
                    guard message.type == .audio || message.type == .video,
                          message.payload.count >= 2, message.payload[1] == 1 else { continue }
                    result[message.type, default: []].append(clocks[id, default: 0])
                    received += 1
                }
            } catch RTMPChunkError.bufferUnderflow {
                buffer.position = rollback
            }
        }
        return result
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
        try makeSample(time: CMTime(seconds: seconds, preferredTimescale: 600), codec: codec, decodeSeconds: decodeSeconds)
    }

    private func makeSample(time: CMTime, codec: CMVideoCodecType = kCMVideoCodecType_H264, decodeSeconds: Double? = nil) throws -> CMSampleBuffer {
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
            presentationTimeStamp: time,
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
    func appendBeforeWireOutput(_ sample: CMSampleBuffer, observations: VideoOutputObservations) -> TimeInterval {
        append(sample)
        #expect(observations.snapshot.isEmpty)
        return ProcessInfo.processInfo.systemUptime
    }

    func offerMixerInputsAndFinish(_ video: [CMSampleBuffer], audio: AVAudioPCMBuffer, mixer: MediaMixer) async {
        for sample in video {
            self.mixer(mixer, didOutput: sample)
        }
        self.mixer(mixer, didOutput: audio, when: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1)))
        await finishEncoding()
    }
}
