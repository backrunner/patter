import AVFoundation
import PatterCore

enum Replay {
    /// A finite offline fixture enters the same Rust boundary and MLX worker as live PCM.
    @MainActor static func run(_ arguments: [String]) throws {
        var paths = arguments
        var target: String?
        if let index = paths.firstIndex(of: "--to") {
            guard index + 2 == paths.count else { throw PatterError("Expected --to LANGUAGE at the end.") }
            target = paths[index + 1]
            paths.removeLast(2)
        }
        guard (1...4).contains(paths.count) else {
            throw PatterError("Usage: Patter --replay AUDIO [AUDIO ...] [--to LANGUAGE]")
        }
        let inputs = try paths.map { path in
            do { return try FileAudioTrack(url: URL(fileURLWithPath: path), startNS: 0) }
            catch { throw PatterError("Opening audio · " + error.localizedDescription) }
        }
        var cursors = [UInt64](repeating: 0, count: inputs.count)
        let core = patter_core_new()!
        defer { patter_core_free(core) }
        let epochs = inputs.indices.map { patter_core_start(core, UInt64($0+1)) }
        let root = ModelLibrary.root
        let worker = try InferenceWorker(asr: ModelLibrary.selectedURL(for: "asr", in: root),
                                         mt: target.map { _ in ModelLibrary.selectedURL(for: "mt", in: root) })
        defer { worker.stop() }
        func drain() throws {
            while let ptr = patter_core_next(core) {
                defer { patter_segment_free(ptr) }
                let segment = ptr.pointee
                let pcm = Array(UnsafeBufferPointer(start: segment.samples, count: segment.count))
                let done = DispatchSemaphore(value: 0)
                var reply: Result<InferenceResult, Error>?
                worker.run(samples: pcm, target: target) { reply = $0; done.signal() }
                guard done.wait(timeout: .now() + 180) == .success else { throw PatterError("MLX worker timed out") }
                let result: InferenceResult
                do { result = try reply!.get() }
                catch { throw PatterError("Transcribing source \(segment.source_id) · " + error.localizedDescription) }
                var record: [String: Any] = ["source": segment.source_id, "startNs": segment.start_ns, "endNs": segment.end_ns, "text": result.text ?? ""]
                if let translation = result.translation { record["translation"] = translation }
                if let error = result.translationError { throw PatterError(error) }
                var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                data.append(10)
                FileHandle.standardOutput.write(data)
            }
        }
        var now: UInt64 = 0
        while inputs.contains(where: { !$0.isFinished }) {
            now += 20_000_000
            for i in inputs.indices where !inputs[i].isFinished {
                let pcm: [Float]
                do { pcm = try inputs[i].readDue(nowNS: now) }
                catch { throw PatterError("Reading source \(i+1) at sample \(cursors[i]) · " + error.localizedDescription) }
                let cursor = cursors[i]
                if !pcm.isEmpty {
                    let ok = pcm.withUnsafeBufferPointer {
                        patter_core_push(core, UInt64(i+1), epochs[i], cursor, cursor * 62500, $0.baseAddress, $0.count)
                    }
                    guard ok else { throw PatterError("PCM rejected by session") }
                    cursors[i] += UInt64(pcm.count)
                }
                if inputs[i].isFinished { _ = patter_core_flush(core, UInt64(i+1), epochs[i]) }
            }
            try drain()
        }
    }
}
