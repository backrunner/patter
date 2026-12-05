import AVFAudio
import Foundation
import MLX

private struct ProbeError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

private struct Weights {
    let arrays: [String: MLXArray]
    func get(_ key: String, _ shape: [Int]) throws -> MLXArray {
        guard let value = arrays[key], value.shape == shape else {
            throw ProbeError(reason: "Missing parameter or incorrect dimensions: " + key)
        }
        return value
    }
}

private struct Affine {
    let weight, bias: MLXArray
    init(_ weights: Weights, _ name: String, input: Int, output: Int) throws {
        weight = try weights.get(name + ".weight", [output, input, 1]).squeezed(axis: 2).T
        bias = try weights.get(name + ".bias", [output])
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { matmul(x, weight) + bias }
}

// Conv-TasNet uses global layer normalization over time and channels for each example.
private struct Normalization {
    let scale, bias: MLXArray
    init(_ weights: Weights, _ name: String) throws {
        scale = try weights.get(name + ".weight", [512])
        bias = try weights.get(name + ".bias", [512])
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let centered = x - x.mean(axes: [1, 2], keepDims: true)
        let variance = (centered * centered).mean(axes: [1, 2], keepDims: true)
        return centered * rsqrt(variance + 1e-8) * scale + bias
    }
}

private func prelu(_ x: MLXArray, _ slope: MLXArray) -> MLXArray {
    maximum(x, 0) + slope * minimum(x, 0)
}

private struct TemporalBlock {
    let projection, skip: Affine
    let residual: Affine?
    let firstNorm, secondNorm: Normalization
    let firstSlope, secondSlope, filter, bias: MLXArray
    let dilation: Int

    init(weights: Weights, index: Int) throws {
        let name = "mask_generator.conv_layers.\(index)"
        let layers = name + ".conv_layers."
        projection = try Affine(weights, layers + "0", input: 128, output: 512)
        firstSlope = try weights.get(layers + "1.weight", [1])
        firstNorm = try Normalization(weights, layers + "2")
        filter = try weights.get(layers + "3.weight", [512, 1, 3]).squeezed(axis: 1)
        bias = try weights.get(layers + "3.bias", [512])
        secondSlope = try weights.get(layers + "4.weight", [1])
        secondNorm = try Normalization(weights, layers + "5")
        residual = index == 23 ? nil : try Affine(weights, name + ".res_out", input: 512, output: 128)
        skip = try Affine(weights, name + ".skip_out", input: 512, output: 128)
        dilation = 1 << (index % 8)
    }

    func apply(_ input: MLXArray) -> (MLXArray, MLXArray) {
        let hidden = firstNorm(prelu(projection(input), firstSlope))
        // This is a three-tap, channel-independent FIR. Applying its three offsets directly
        // avoids materializing a wide grouped-convolution workspace for sparse dilations.
        let count = hidden.dim(1)
        let zeros = MLXArray.zeros([1, dilation, hidden.dim(2)])
        let padded = concatenated([zeros, hidden, zeros], axis: 1)
        let left = padded[0..., 0..<count, 0...] * filter[0..., 0]
        let center = hidden * filter[0..., 1]
        let right = padded[0..., (2 * dilation)..<(2 * dilation + count), 0...] * filter[0..., 2]
        let filtered = left + center + right + bias
        let features = secondNorm(prelu(filtered, secondSlope))
        return (residual.map { input + $0(features) } ?? input, skip(features))
    }
}

private struct ConvTasNet {
    let encoder, decoder, slope: MLXArray
    let normalize: Normalization
    let input, output: Affine
    let blocks: [TemporalBlock]

    init(url: URL) throws {
        let weights = Weights(arrays: try loadArrays(url: url))
        guard weights.arrays.count == 343 else { throw ProbeError(reason: "Expected the Libri2Mix two-source Conv-TasNet checkpoint.") }
        encoder = try weights.get("encoder.weight", [512, 1, 16]).transposed(0, 2, 1)
        decoder = try weights.get("decoder.weight", [512, 1, 16]).squeezed(axis: 1)
        slope = try weights.get("mask_generator.output_prelu.weight", [1])
        normalize = try Normalization(weights, "mask_generator.input_norm")
        input = try Affine(weights, "mask_generator.input_conv", input: 512, output: 128)
        output = try Affine(weights, "mask_generator.output_conv", input: 128, output: 1024)
        blocks = try (0..<24).map { try TemporalBlock(weights: weights, index: $0) }
    }

    func separate(_ audio: MLXArray) throws -> MLXArray {
        guard audio.ndim == 1, audio.dim(0) >= 64, audio.dim(0) <= 240_000 else {
            throw ProbeError(reason: "Provide 64 samples to 30 seconds of mono 8 kHz float32.")
        }
        let count = audio.dim(0), pad = (8 - count % 8) % 8
        let aligned = pad == 0 ? audio : concatenated([audio, MLXArray.zeros([pad])])
        let encoded = conv1d(aligned.reshaped(1, -1, 1), encoder, stride: 8, padding: 8)
        var x = input(normalize(encoded))
        var skip = MLXArray.zeros(x.shape)
        for block in blocks {
            let (next, contribution) = block.apply(x)
            x = next
            skip = skip + contribution
            eval(x, skip)
        }
        let masks = maximum(output(prelu(skip, slope)), 0).reshaped(-1, 2, 512).transposed(1, 0, 2)
        // Every 16-sample synthesis frame advances by eight samples. Fold its
        // second half onto the first half of its neighbor without an upsampled
        // 512-channel intermediate or a transposed-convolution workspace.
        let synthesis = matmul(masks * encoded, decoder)
        let frames = synthesis.dim(1)
        let tail = synthesis[0..., 0..<(frames - 1), 8..<16]
        let head = synthesis[0..., 1..<frames, 0..<8]
        return (tail + head).reshaped(2, -1)[0..., 0..<count]
    }
}

// Training is scale invariant. Estimate gains from the observed mixture, without access to isolated sources.
private func calibrate(_ stems: MLXArray, mixture: MLXArray) -> MLXArray {
    let first = stems[0], second = stems[1]
    let a = (first * first).mean(), b = (first * second).mean(), c = (second * second).mean()
    let u = (first * mixture).mean(), v = (second * mixture).mean()
    let ridge = (a + c) * 1e-8 + 1e-12
    let determinant = maximum((a + ridge) * (c + ridge) - b * b, 1e-24)
    let gains = stacked([((c + ridge) * u - b * v) / determinant, ((a + ridge) * v - b * u) / determinant])
    return stems * gains.reshaped(2, 1)
}

private enum ProbeAudio {
    static func read(_ url: URL) throws -> MLXArray {
        if url.pathExtension.lowercased() == "npy" { return try loadArray(url: url).asType(.float32) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let source = file.processingFormat
        guard source.channelCount == 1, file.length > 0,
              Double(file.length) / source.sampleRate <= 30,
              let target = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 241_024) else {
            throw ProbeError(reason: "Provide one mono recording up to 30 seconds.")
        }
        try file.read(into: input)
        var provided = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, flag in
            if provided { flag.pointee = .endOfStream; return nil }
            provided = true
            flag.pointee = .haveData
            return input
        }
        guard status != .error, let plane = output.floatChannelData?[0], output.frameLength > 0 else {
            throw conversionError ?? ProbeError(reason: "Audio resampling failed") as NSError
        }
        return MLXArray(Array(UnsafeBufferPointer(start: plane, count: Int(output.frameLength))))
    }

    static func write(_ samples: MLXArray, url: URL) throws {
        if url.pathExtension.lowercased() == "npy" {
            try save(array: samples, url: url)
            return
        }
        guard url.pathExtension.lowercased() == "wav",
              let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 2),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.dim(1))),
              let planes = output.floatChannelData else { throw ProbeError(reason: "Choose a .wav or .npy output.") }
        output.frameLength = output.frameCapacity
        for channel in 0..<2 {
            samples[channel].asArray(Float.self).withUnsafeBufferPointer {
                planes[channel].update(from: $0.baseAddress!, count: $0.count)
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: output)
    }
}

@main private enum SeparationProbe {
    struct Request: Decodable { let input, output: String; let rawScale: Bool? }
    struct Response: Encodable { var elapsedMs: Double?; var peakBytes: Int?; var error: String? }

    static func separate(_ request: Request, with model: ConvTasNet) throws -> Response {
        let source = URL(fileURLWithPath: request.input), target = URL(fileURLWithPath: request.output)
        guard source.standardizedFileURL != target.standardizedFileURL,
              !FileManager.default.fileExists(atPath: target.path) else {
            throw ProbeError(reason: "Choose a new output file.")
        }
        guard request.rawScale != true || target.pathExtension.lowercased() == "npy" else {
            throw ProbeError(reason: "Raw scale is only supported for numerical .npy comparisons.")
        }
        let sample = try ProbeAudio.read(source)
        let start = DispatchTime.now().uptimeNanoseconds
        let raw = try model.separate(sample)
        let streams = request.rawScale == true ? raw : calibrate(raw, mixture: sample)
        eval(streams)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let staged = target.deletingLastPathComponent().appending(path: UUID().uuidString).appendingPathExtension(target.pathExtension)
        defer { try? FileManager.default.removeItem(at: staged) }
        try ProbeAudio.write(streams, url: staged)
        try FileManager.default.moveItem(at: staged, to: target)
        return Response(elapsedMs: elapsed, peakBytes: Memory.peakMemory)
    }

    static func write(_ response: Response) throws {
        var bytes = try JSONEncoder().encode(response)
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }

    static func main() {
        let args = CommandLine.arguments
        guard args.count == 2 || args.count == 4 else {
            FileHandle.standardError.write(Data("Usage: SeparationProbe WEIGHTS.safetensors [MONO.wav NEW-STEREO.wav]\n".utf8))
            exit(2)
        }
        do {
            Memory.cacheLimit = 64 * 1024 * 1024
            let model = try ConvTasNet(url: URL(fileURLWithPath: args[1]))
            if args.count == 4 {
                try write(separate(Request(input: args[2], output: args[3], rawScale: false), with: model))
                return
            }
            while let line = readLine() {
                let response: Response
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    response = try separate(request, with: model)
                } catch { response = Response(error: error.localizedDescription) }
                try write(response)
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
