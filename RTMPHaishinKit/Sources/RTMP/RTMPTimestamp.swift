import AVFoundation
import CoreMedia
import Foundation
import HaishinKit

protocol RTMPTimeConvertible {
    var seconds: TimeInterval { get }
}

private let kRTMPTimestamp_defaultTimeInterval: TimeInterval = 0

struct RTMPTimestamp<T: RTMPTimeConvertible> {
    enum Error: Swift.Error {
        case invalidSequence
    }

    private var startedAt = kRTMPTimestamp_defaultTimeInterval
    private var updatedAt = kRTMPTimestamp_defaultTimeInterval
    private var timedeltaFraction: TimeInterval = kRTMPTimestamp_defaultTimeInterval
    private var hasSample = false

    mutating func update(_ value: T) throws -> UInt32 {
        let seconds = value.seconds
        guard seconds.isFinite, !hasSample || updatedAt < seconds else {
            throw Error.invalidSequence
        }
        if !hasSample {
            hasSample = true
            startedAt = seconds
            updatedAt = seconds
            return 0
        }
        var timedelta = (seconds - updatedAt) * 1000
        timedeltaFraction += timedelta.truncatingRemainder(dividingBy: 1)
        if 1 <= timedeltaFraction {
            timedeltaFraction -= 1
            timedelta += 1
        }
        updatedAt = seconds
        return UInt32(timedelta)
    }

    mutating func update(_ message: some RTMPMessage, chunkType: RTMPChunkType) {
        switch chunkType {
        case .zero:
            if startedAt == 0 {
                startedAt = TimeInterval(message.timestamp) / 1000
                updatedAt = TimeInterval(message.timestamp) / 1000
            } else {
                updatedAt = TimeInterval(message.timestamp) / 1000
            }
        default:
            updatedAt += TimeInterval(message.timestamp) / 1000
        }
    }

    mutating func clear() {
        startedAt = kRTMPTimestamp_defaultTimeInterval
        updatedAt = kRTMPTimestamp_defaultTimeInterval
        timedeltaFraction = kRTMPTimestamp_defaultTimeInterval
        hasSample = false
    }
}

extension AVAudioTime: RTMPTimeConvertible {
    var seconds: TimeInterval {
        isHostTimeValid ? AVAudioTime.seconds(forHostTime: hostTime) : makeTime().seconds
    }
}

extension RTMPTimestamp where T == AVAudioTime {
    var value: AVAudioTime {
        return AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: updatedAt))
    }
}

extension CMTime: RTMPTimeConvertible {
}

extension RTMPTimestamp where T == CMTime {
    var value: CMTime {
        return CMTime(seconds: updatedAt, preferredTimescale: 1000)
    }
}

struct RTMPPublishTimestamp {
    private(set) var firstTimes: [RTMPMessageType: CMTime] = [:]
    private(set) var origin: CMTime?
    private var startedTracks: Set<RTMPMessageType> = []

    mutating func observe(_ type: RTMPMessageType, at time: CMTime) {
        if firstTimes[type] == nil { firstTimes[type] = time }
    }

    mutating func resolve() {
        origin = firstTimes.values.min()
    }

    mutating func timestamp(_ type: RTMPMessageType, delta: UInt32) -> UInt32 {
        guard startedTracks.insert(type).inserted,
              let time = firstTimes[type], let origin else { return delta }
        let offset = CMTimeSubtract(time, origin)
        return UInt32(max(0, CMTimeConvertScale(offset, timescale: 1000, method: .roundTowardNegativeInfinity).value))
    }
}
