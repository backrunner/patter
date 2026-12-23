import CAudioBuffer
import CoreAudio
import XCTest
@testable import CaptureKit

final class CaptureKitTests: XCTestCase {
    private func write(_ input: [Float], to ring: OpaquePointer) {
        var data = input
        data.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                    mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            )
            var time = AudioTimeStamp()
            time.mFlags = .hostTimeValid
            time.mHostTime = 10_000
            XCTAssertEqual(PatterCaptureIOProc(0, nil, &list, &time, nil, nil, UnsafeMutableRawPointer(ring)), noErr)
        }
    }

    private func read(_ ring: OpaquePointer, limit: Int = 1024) -> (samples: [Float], start: UInt64, gap: UInt64) {
        var data = [Float](repeating: 0, count: limit)
        var start: UInt64 = 0, host: UInt64 = 0, gap: UInt64 = 0
        let count = PatterRingRead(ring, &data, UInt32(limit), &start, &host, &gap)
        return (Array(data.prefix(Int(count))), start, gap)
    }

    func testBlockedConsumerReportsGapWithoutOverwritingUnreadAudio() throws {
        let ring = try XCTUnwrap(PatterRingCreate(48_000, 1))
        defer { PatterRingDestroy(ring) }
        write([1, 2, 3], to: ring)
        write([9, 9], to: ring)
        XCTAssertEqual(read(ring, limit: 1).samples, [1])
        let tail = read(ring)
        XCTAssertEqual(tail.samples, [2, 3])
        XCTAssertEqual(tail.start, 1)
        XCTAssertEqual(tail.gap, 0)
        write([4], to: ring)
        let resumed = read(ring)
        XCTAssertEqual(resumed.start, 5)
        XCTAssertEqual(resumed.gap, 2)
        XCTAssertEqual(resumed.samples, [4])
        XCTAssertEqual(PatterRingTotalDropped(ring), 2)
    }

    func testStoppingOneTrackPreservesOtherCallbackAndCursor() throws {
        let first = try XCTUnwrap(PatterRingCreate(48_000, 3))
        let second = try XCTUnwrap(PatterRingCreate(44_100, 3))
        defer { PatterRingDestroy(first); PatterRingDestroy(second) }
        write([1, 2], to: first)
        write(Array(repeating: -0.5, count: 1536), to: second)
        PatterRingDiscard(first)
        write([3], to: first)
        XCTAssertTrue(read(first).samples.isEmpty)
        XCTAssertEqual(read(second).samples, Array(repeating: -0.5, count: 1024))
        let tail = read(second)
        XCTAssertEqual(tail.samples, Array(repeating: -0.5, count: 512))
        XCTAssertEqual(tail.start, 1024)
        XCTAssertEqual(tail.gap, 0)
        XCTAssertFalse(PatterRingHasData(second))
    }

    private func stereo(_ left: [Float], _ right: [Float], planar: Bool, into root: OpaquePointer) {
        XCTAssertEqual(left.count, right.count)
        if planar {
            let list = AudioBufferList.allocate(maximumBuffers: 2)
            defer { UnsafeMutableRawPointer(list.unsafeMutablePointer).deallocate() }
            list.unsafeMutablePointer.pointee.mNumberBuffers = 2
            left.withUnsafeBytes { first in
                right.withUnsafeBytes { second in
                    for (channel, bytes) in [first, second].enumerated() {
                        list[channel] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count),
                                                    mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
                    }
                    XCTAssertEqual(PatterCaptureIOProc(0, nil, list.unsafePointer, nil, nil, nil, UnsafeMutableRawPointer(root)), noErr)
                }
            }
        } else {
            let interleaved = zip(left, right).flatMap { [$0.0, $0.1] }
            interleaved.withUnsafeBytes { bytes in
                var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                    mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
                XCTAssertEqual(PatterCaptureIOProc(0, nil, &buffer, nil, nil, nil, UnsafeMutableRawPointer(root)), noErr)
            }
        }
    }

    func testOneStereoCallbackPreservesBothClocksAndLaneIsolation() throws {
        for planar in [false, true] {
            let root = try XCTUnwrap(PatterStereoRingCreate(16_000, 3))
            defer { PatterRingDestroy(root) }
            let right = try XCTUnwrap(PatterRingChannel(root, 1))
            XCTAssertNil(PatterRingChannel(root, 2))
            let leftSignal = (0..<1550).map { Float($0) / 2048 }
            let rightSignal = leftSignal.map { -$0 - 0.01 }
            stereo(leftSignal, rightSignal, planar: planar, into: root)
            var leftHost: UInt64 = 0, rightHost: UInt64 = 0, leftStart: UInt64 = 0, rightStart: UInt64 = 0, gap: UInt64 = 0
            var a = [Float](repeating: 0, count: 1024), b = a
            XCTAssertEqual(PatterRingRead(root, &a, 1024, &leftStart, &leftHost, &gap), 1024)
            XCTAssertEqual(PatterRingRead(right, &b, 1024, &rightStart, &rightHost, &gap), 1024)
            XCTAssertEqual(a, Array(leftSignal.prefix(1024))); XCTAssertEqual(b, Array(rightSignal.prefix(1024)))
            XCTAssertEqual(leftStart, rightStart); XCTAssertEqual(leftHost, rightHost)
            PatterRingDiscard(root)
            XCTAssertTrue(read(root).samples.isEmpty)
            XCTAssertEqual(read(right).samples, Array(rightSignal.dropFirst(1024)))
            stereo([9, 9], [-5, -6], planar: planar, into: root)
            let next = read(right)
            XCTAssertEqual(next.samples, [-5, -6]); XCTAssertEqual(next.start, 1550); XCTAssertEqual(next.gap, 0)
            XCTAssertFalse(PatterRingFormatChanged(root))
        }
    }

    func testStereoBackpressureIsIndependent() throws {
        let root = try XCTUnwrap(PatterStereoRingCreate(48_000, 1))
        defer { PatterRingDestroy(root) }
        let right = try XCTUnwrap(PatterRingChannel(root, 1))
        stereo([0.2], [-0.4], planar: false, into: root)
        XCTAssertEqual(read(right).samples, [-0.4])
        stereo([0.8], [-0.9], planar: false, into: root)
        XCTAssertEqual(PatterRingTotalDropped(root), 1)
        XCTAssertEqual(PatterRingTotalDropped(right), 0)
        XCTAssertEqual(read(root).samples, [0.2])
        XCTAssertEqual(read(right).samples, [-0.9])
    }

    func testRevocationDropsQueuedAndFutureSamplesDuringPreparation() throws {
        let ring = try XCTUnwrap(PatterRingCreate(48_000, 2))
        let gate = CaptureCancellation()
        defer { gate.detach(ring); PatterRingDestroy(ring) }
        try gate.attach(ring)
        write([0.5], to: ring)
        gate.cancel()
        write([0.25], to: ring)
        XCTAssertTrue(gate.isCancelled)
        XCTAssertTrue(read(ring).samples.isEmpty)
        let lateRing = try XCTUnwrap(PatterRingCreate(16_000, 1))
        defer { PatterRingDestroy(lateRing) }
        XCTAssertThrowsError(try gate.attach(lateRing))
        write([1], to: lateRing)
        XCTAssertTrue(read(lateRing).samples.isEmpty)
    }

    func testWatchdogOnlyTriggersAfterContinuousPlaybackWithNoFrames() {
        var watchdog = CaptureWatchdog()
        for second in [0, 10, 20] {
            XCTAssertFalse(watchdog.stalled(at: UInt64(second) * 1_000_000_000, outputRunning: false, receivedFrames: false))
        }
        XCTAssertFalse(watchdog.stalled(at: 30_000_000_000, outputRunning: true, receivedFrames: false))
        XCTAssertFalse(watchdog.stalled(at: 37_000_000_000, outputRunning: true, receivedFrames: false))
        XCTAssertFalse(watchdog.stalled(at: 38_000_000_000, outputRunning: true, receivedFrames: true))
        XCTAssertFalse(watchdog.stalled(at: 39_000_000_000, outputRunning: true, receivedFrames: false))
        XCTAssertTrue(watchdog.stalled(at: 47_000_000_000, outputRunning: true, receivedFrames: false))
    }

    func testPermissionErrorsAndIncompatibleHardwareBuffersAreDistinct() throws {
        for status in [kAudioDevicePermissionsError, -54] {
            XCTAssertThrowsError(try checked(status, "Fixture", "测试")) {
                guard case AudioCaptureError.permission(_, status) = $0 else { return XCTFail("Unexpected error") }
            }
        }
        let ring = try XCTUnwrap(PatterRingCreate(16_000, 1))
        defer { PatterRingDestroy(ring) }
        var stereo: [Float] = [1.0, 0.25]
        stereo.withUnsafeMutableBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            XCTAssertEqual(PatterCaptureIOProc(0, nil, &buffers, nil, nil, nil, UnsafeMutableRawPointer(ring)), noErr)
        }
        XCTAssertTrue(PatterRingFormatChanged(ring))
        XCTAssertFalse(PatterRingHasData(ring))
    }

    func testPositiveSelectionAndProcessIncarnation() {
        XCTAssertThrowsError(try ProcessAudioCapture(sources: [])) {
            guard case AudioCaptureError.noSources = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        let first = AudioProcessSource(objectID: 5, pid: 42, processStart: 100, bundleID: "test",
                                      name: "A", isRunningOutput: true)
        XCTAssertTrue(first.matchesIdentity(pid: 42, start: 100, bundle: "test"))
        XCTAssertFalse(first.matchesIdentity(pid: 42, start: 200, bundle: "test"))
        XCTAssertFalse(first.matchesIdentity(pid: 42, start: 100, bundle: "other"))
    }

    func testMultiChannelInputIOProcDownmixAndStereoSplit() throws {
        // 4-channel interleaved input -> mono downmix
        let mono = try XCTUnwrap(PatterRingCreate(48_000, 3))
        defer { PatterRingDestroy(mono) }
        let interleaved4ch: [Float] = [
            0.4, 0.8, 0.2, 0.6,   // mean = 0.5
            -0.4, 0.0, 0.4, 0.8,  // mean = 0.2
        ]
        interleaved4ch.withUnsafeBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(bytes.count),
                                      mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
            )
            XCTAssertEqual(PatterInputCaptureIOProc(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(mono)), noErr)
        }
        let downmixed = read(mono)
        XCTAssertEqual(downmixed.samples.count, 2)
        XCTAssertEqual(downmixed.samples[0], 0.5, accuracy: 1e-5)
        XCTAssertEqual(downmixed.samples[1], 0.2, accuracy: 1e-5)
        XCTAssertFalse(PatterRingFormatChanged(mono))

        // 4-channel planar input -> mono downmix AND stereo ch0/ch1 extraction
        let planarMono = try XCTUnwrap(PatterRingCreate(48_000, 3))
        let planarStereo = try XCTUnwrap(PatterStereoRingCreate(48_000, 3))
        defer { PatterRingDestroy(planarMono); PatterRingDestroy(planarStereo) }
        let ch0: [Float] = [0.2, 0.6]
        let ch1: [Float] = [-0.2, -0.6]
        let ch2: [Float] = [0.4, 0.0]
        let ch3: [Float] = [0.0, 0.8]
        let buffers = AudioBufferList.allocate(maximumBuffers: 4)
        defer { UnsafeMutableRawPointer(buffers.unsafeMutablePointer).deallocate() }
        buffers.unsafeMutablePointer.pointee.mNumberBuffers = 4
        ch0.withUnsafeBytes { b0 in
            ch1.withUnsafeBytes { b1 in
                ch2.withUnsafeBytes { b2 in
                    ch3.withUnsafeBytes { b3 in
                        for (idx, b) in [b0, b1, b2, b3].enumerated() {
                            buffers[idx] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(b.count),
                                                       mData: UnsafeMutableRawPointer(mutating: b.baseAddress))
                        }
                        XCTAssertEqual(PatterInputCaptureIOProc(0, nil, buffers.unsafePointer, nil, nil, nil, UnsafeMutableRawPointer(planarMono)), noErr)
                        XCTAssertEqual(PatterInputCaptureIOProc(0, nil, buffers.unsafePointer, nil, nil, nil, UnsafeMutableRawPointer(planarStereo)), noErr)
                    }
                }
            }
        }
        let pm = read(planarMono)
        XCTAssertEqual(pm.samples.count, 2)
        XCTAssertEqual(pm.samples[0], 0.1, accuracy: 1e-5)
        XCTAssertEqual(pm.samples[1], 0.2, accuracy: 1e-5)
        let right = try XCTUnwrap(PatterRingChannel(planarStereo, 1))
        XCTAssertEqual(read(planarStereo).samples, ch0)
        XCTAssertEqual(read(right).samples, ch1)
        XCTAssertFalse(PatterRingFormatChanged(planarStereo))

        // Mono buffer into stereo split ring flags formatChanged
        let badStereo = try XCTUnwrap(PatterStereoRingCreate(48_000, 2))
        defer { PatterRingDestroy(badStereo) }
        var oneCh: [Float] = [0.5, 0.25]
        oneCh.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            XCTAssertEqual(PatterInputCaptureIOProc(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(badStereo)), noErr)
        }
        XCTAssertTrue(PatterRingFormatChanged(badStereo))
    }

    func testAudioInputCatalogEnumeratesSafely() throws {
        let devices = try AudioInputCatalog.devices()
        for device in devices {
            XCTAssertFalse(device.uid.isEmpty)
            XCTAssertFalse(device.name.isEmpty)
            XCTAssertGreaterThan(device.channelCount, 0)
            XCTAssertGreaterThanOrEqual(device.sampleRate, 8000)
        }
    }

    func testNullPointersAndExcessiveChannelCountsAreRejectedWithoutCrash() throws {
        PatterRingDiscard(nil)
        XCTAssertEqual(PatterRingTotalDropped(nil), 0)
        XCTAssertFalse(PatterRingHasData(nil))
        XCTAssertFalse(PatterRingFormatChanged(nil))
        var sample: Float = 0
        var start: UInt64 = 0, host: UInt64 = 0, gap: UInt64 = 0
        XCTAssertEqual(PatterRingRead(nil, &sample, 1, &start, &host, &gap), 0)
        XCTAssertEqual(PatterCaptureIOProc(0, nil, nil, nil, nil, nil, nil), noErr)
        XCTAssertEqual(PatterInputCaptureIOProc(0, nil, nil, nil, nil, nil, nil), noErr)

        let ring = try XCTUnwrap(PatterRingCreate(48_000, 2))
        defer { PatterRingDestroy(ring) }
        XCTAssertEqual(PatterRingRead(ring, &sample, 1, nil, &host, &gap), 0)

        var dummy = [Float](repeating: 0.25, count: 512)
        dummy.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 512, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            )
            XCTAssertEqual(PatterInputCaptureIOProc(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(ring)), noErr)
        }
        XCTAssertTrue(PatterRingFormatChanged(ring))
        XCTAssertFalse(PatterRingHasData(ring))
    }
}
