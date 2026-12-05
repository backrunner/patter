import AVFAudio
import CaptureKit
import Foundation

enum ProbeError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self { case let .failed(message): return message }
    }
}

let frequencies = [431.0, 733.0, 1171.0]

/// Each child owns a separate audio output object. Tones are deliberately quiet.
func emit(_ frequency: Double) throws {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
          let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000),
          let samples = block.floatChannelData?[0] else {
        throw ProbeError.failed("Could not allocate synthetic PCM")
    }
    block.frameLength = block.frameCapacity
    for i in 0..<Int(block.frameLength) {
        samples[i] = Float(0.012 * sin(2 * .pi * frequency * Double(i) / format.sampleRate))
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    player.scheduleBuffer(block, at: nil, options: .loops)
    try engine.start()
    player.play()
    let owner = getppid()
    let deadline = ProcessInfo.processInfo.systemUptime + 45
    while owner != 1 && getppid() == owner && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.1)
    }
    player.stop()
    engine.stop()
}

func locate(_ children: [Process]) throws -> [AudioProcessSource] {
    let deadline = ProcessInfo.processInfo.systemUptime + 6
    repeat {
        guard children.allSatisfy(\.isRunning) else { throw ProbeError.failed("Fixture player exited") }
        let sources = try AudioSourceCatalog.processes()
        let matches = children.compactMap { child in
            sources.first { $0.pid == child.processIdentifier && $0.isRunningOutput }
        }
        if matches.count == children.count { return matches }
        Thread.sleep(forTimeInterval: 0.1)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw ProbeError.failed("The three controlled audio process objects did not appear")
}

struct Observation {
    var pcm: [Float] = []
    var rate = 0.0
    var nextSample: UInt64?
    var gaps = 0

    mutating func append(_ block: CapturedPCM) {
        if let nextSample, nextSample != block.sampleStart { gaps += 1 }
        if block.droppedFrames != 0 { gaps += 1 }
        rate = block.sampleRate
        nextSample = block.sampleStart + UInt64(block.samples.count)
        pcm.append(contentsOf: block.samples)
    }

    // Compare the amplitudes of the three known spectral lines over the same window.
    func check(source: Int, phase: String) throws {
        guard rate > 0, Double(pcm.count) >= 0.65 * rate else {
            throw ProbeError.failed("\(phase): insufficient callbacks (\(pcm.count) samples, \(rate) Hz)")
        }
        let levels = frequencies.map { frequency in
            let omega = 2 * Double.pi * frequency / rate
            let coefficient = 2 * cos(omega)
            var x1 = 0.0, x2 = 0.0
            for sample in pcm {
                let x = Double(sample) + coefficient * x1 - x2
                x2 = x1
                x1 = x
            }
            return 2 * sqrt(max(0, x1 * x1 + x2 * x2 - coefficient * x1 * x2)) / Double(pcm.count)
        }
        print("\(phase) source=\(source) rate=\(rate) frames=\(pcm.count) gaps=\(gaps) markerAmplitudes=\(levels)")
        guard levels[source] > 0.00005 else {
            throw ProbeError.failed("\(phase): expected marker missing. Check System Audio Recording access and output device.")
        }
        guard gaps == 0, levels.enumerated().allSatisfy({ $0.offset == source || $0.element < levels[source] * 0.03 }) else {
            throw ProbeError.failed("\(phase): discontinuity or foreign marker")
        }
    }
}

func observe(_ captures: [ProcessAudioCapture], previous: UInt64? = nil, duration: Double = 1.5) throws -> [Observation] {
    var results = Array(repeating: Observation(), count: captures.count)
    results[0].nextSample = previous
    let deadline = ProcessInfo.processInfo.systemUptime + duration
    repeat {
        for index in captures.indices {
            if let failure = captures[index].failure { throw failure }
            while let block = captures[index].read() { results[index].append(block) }
        }
        Thread.sleep(forTimeInterval: 0.008)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return results
}

func probe() throws {
    // HAL may wait on a user decision in a synchronous Core Audio call.
    // A bounded probe must still finish unattended. Its fixtures have their
    // own lifetime bound if the OS hasn't returned control for teardown.
    DispatchQueue.global().asyncAfter(deadline: .now() + 35) {
        FileHandle.standardError.write(Data("CaptureProbe timed out waiting for Core Audio. Check the system audio permission prompt and rerun.\n".utf8))
        _exit(2)
    }
    var children: [Process] = []
    defer {
        for child in children where child.isRunning { child.terminate() }
        for child in children { child.waitUntilExit() }
    }
    for tone in frequencies {
        let player = Process()
        player.executableURL = Bundle.main.executableURL
        player.arguments = ["--emit", String(tone)]
        try player.run()
        children.append(player)
    }
    let sources = try locate(children)
    print("Controlled output PIDs A/B/C = \(sources.map(\.pid)); capturing A and B only.")
    let a = try ProcessAudioCapture(sources: [sources[0]])
    defer { a.stop() }
    let b = try ProcessAudioCapture(sources: [sources[1]])
    defer { b.stop() }
    // A's ring may contain pre-test audio accumulated while Core Audio was
    // opening B. Start the simultaneous comparison after both are draining.
    _ = try observe([a, b], duration: 0.15)
    let both = try observe([a, b])
    try both[0].check(source: 0, phase: "concurrent")
    try both[1].check(source: 1, phase: "concurrent")
    b.stop()
    guard b.read() == nil, !b.isActive else { throw ProbeError.failed("Stopped source B still active") }
    let after = try observe([a], previous: both[0].nextSample)
    try after[0].check(source: 0, phase: "after-stopping-B")
    print("PASS: isolated positive signals, excluded marker absent, A continued after B stopped.")
}

do {
    setvbuf(stdout, nil, _IOLBF, 0)
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--emit",
       let tone = Double(CommandLine.arguments[2]), frequencies.contains(tone) {
        try emit(tone)
    } else {
        try probe()
    }
} catch {
    FileHandle.standardError.write(Data("CaptureProbe: \(error.localizedDescription)\n".utf8))
    exit(1)
}
