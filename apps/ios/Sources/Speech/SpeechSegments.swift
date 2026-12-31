import Foundation
import PatterCore

struct SpeechPiece: Sendable {
    let id: UInt64
    let draft: Bool
    let start: TimeInterval
    let end: TimeInterval
    let samples: [Float]
}

/// One instance per microphone take or file. Only the serial consumer touches the
/// Rust core, and no borrowed C buffers cross an await.
final class SpeechSegments {
    private let core: OpaquePointer
    private let epoch: UInt64
    private var position: UInt64 = 0
    private let drafts: Bool
    private let source: UInt64 = 1

    init(drafts: Bool) throws {
        guard let core = patter_core_new() else { throw Self.failure }
        self.core = core
        self.drafts = drafts
        epoch = patter_core_start(core, source)
        guard epoch != 0 else { throw Self.failure }
    }

    deinit {
        patter_core_stop(core, source, epoch)
        patter_core_free(core)
    }

    private static var failure: PatterError {
        PatterError(l("The audio stream was interrupted. Start again.", "音频流已中断，请重新开始。"))
    }

    func accept(_ samples: [Float], at start: UInt64? = nil) throws -> [SpeechPiece] {
        guard !samples.isEmpty else { return [] }
        var result = [SpeechPiece]()
        // Drain regularly even if an asset decoder hands us several seconds at once.
        var time = start ?? position
        try samples.withUnsafeBufferPointer { buffer in
            for offset in stride(from: 0, to: buffer.count, by: 3_200) {
                let count = min(3_200, buffer.count - offset)
                guard time < UInt64.max / 62_500, patter_core_push(core, source, epoch, time, time * 62_500,
                            buffer.baseAddress?.advanced(by: offset), count) else { throw Self.failure }
                time += UInt64(count)
                result.append(contentsOf: drain())
            }
        }
        position = time
        return result
    }

    func finish() throws -> [SpeechPiece] {
        guard patter_core_flush(core, source, epoch) else { throw Self.failure }
        return drain(final: true)
    }

    private func drain(final: Bool = false) -> [SpeechPiece] {
        var result = [SpeechPiece]()
        while let pointer = patter_core_next(core) { result.append(take(pointer, draft: false)) }
        if drafts && !final, let pointer = patter_core_next_draft(core) { result.append(take(pointer, draft: true)) }
        return result
    }

    private func take(_ pointer: UnsafeMutablePointer<PatterSegment>, draft: Bool) -> SpeechPiece {
        defer { patter_segment_free(pointer) }
        let segment = pointer.pointee
        return SpeechPiece(id: segment.segment_id, draft: draft,
                           start: Double(segment.start_sample) / 16_000, end: Double(segment.end_sample) / 16_000,
                           samples: Array(UnsafeBufferPointer(start: segment.samples, count: segment.count)))
    }
}

/// Drop superseded prefixes. Preserve finals in order, including those that
/// arrive during a slow request. A full queue stops recording visibly.
struct SpeechBacklog {
    private var finals = [SpeechPiece]()
    private var prefix: SpeechPiece?
    private var lastFinal: UInt64?

    mutating func offer(_ part: SpeechPiece) throws {
        if let lastFinal, part.id <= lastFinal { return }
        if part.draft {
            if let prefix, prefix.id > part.id || (prefix.id == part.id && prefix.end >= part.end) { return }
            prefix = part
        } else {
            guard finals.count < 16 else {
                throw PatterError(l("Recognition can’t keep up. Stop and choose a faster model.", "识别速度跟不上录音，请选择更快的模型。"))
            }
            if let prefix, prefix.id <= part.id { self.prefix = nil }
            lastFinal = part.id
            finals.append(part)
        }
    }

    func isCurrent(_ part: SpeechPiece) -> Bool {
        guard part.draft else { return true }
        return lastFinal.map { part.id > $0 } ?? true
    }

    mutating func next() -> SpeechPiece? {
        if !finals.isEmpty { return finals.removeFirst() }
        defer { prefix = nil }
        return prefix
    }
}
