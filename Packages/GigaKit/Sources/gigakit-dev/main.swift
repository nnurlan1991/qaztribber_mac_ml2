import Foundation
import GigaKit

let args = CommandLine.arguments
func url(_ s: String) -> URL { URL(fileURLWithPath: s) }

switch args.dropFirst().first {
case "check-vad":
    // check-vad <dir с wave.npy, vad_feat.npy, vad_logits.npy> <vad.onnx>
    let dir = url(args[2])
    let wave = try Npy.read(dir.appendingPathComponent("wave.npy")).floats
    let ref = try Npy.read(dir.appendingPathComponent("vad_feat.npy"))
    let params = FeatureParams(sampleRate: 16000, nMels: 64, hopLength: 160, winLength: 320, nFFT: 320,
                               center: false, melScale: "htk", melNorm: nil, window: "hann", power: 2,
                               fMin: 0, fMax: nil, clampMin: 1e-9, clampMax: 1e9)
    let mel = MelFeatureExtractor(params: params)
    let (feat, frames) = mel.compute(wave)
    var maxErr: Float = 0
    for i in 0..<min(feat.count, ref.floats.count) { maxErr = max(maxErr, abs(feat[i] - ref.floats[i])) }
    print("frames swift=\(frames) ref=\(ref.shape) maxAbsErr=\(maxErr)")
    let session = try OnnxSession(path: url(args[3]), provider: .cpu)
    print(session.inputs.map { "\($0.name) \($0.shape)" }, session.outputs.map(\.name))
    let n = 1000
    var sub = [Float](repeating: 0, count: 64 * n)
    for m in 0..<64 { for t in 0..<n { sub[m * n + t] = feat[m * frames + t] } }
    let out = try session.run(["features": Tensor(float: sub, shape: [1, 64, n]), "lengths": Tensor(int64: [Int64(n)], shape: [1])])
    let logits = out["logits"]!.floats
    let refLogits = try Npy.read(dir.appendingPathComponent("vad_logits.npy")).floats
    var e: Float = 0
    for i in 0..<logits.count { e = max(e, abs(logits[i] - refLogits[i])) }
    print("logits \(logits.count) maxAbsErr=\(e)")
default:
    print("usage: gigakit-dev <command>")
}
