import Foundation

/// Минимальное чтение и запись `.npy` (C-порядок, float32/float16/int64/int32). Нужно для сверки с эталонами.
public enum Npy {
    public struct Array: Sendable {
        public var shape: [Int]
        public var floats: [Float]
        public var ints: [Int64]
    }

    public enum Error: Swift.Error { case badFormat(String) }

    public static func read(_ url: URL) throws -> Array {
        let data = try Data(contentsOf: url)
        guard data.count > 10, data.prefix(6) == Data([0x93] + Swift.Array("NUMPY".utf8)) else {
            throw Error.badFormat("магия")
        }
        let major = data[6]
        let headerLen: Int
        let offset: Int
        if major == 1 {
            headerLen = Int(data[8]) | Int(data[9]) << 8
            offset = 10
        } else {
            headerLen = Int(data[8]) | Int(data[9]) << 8 | Int(data[10]) << 16 | Int(data[11]) << 24
            offset = 12
        }
        let header = String(decoding: data[offset..<(offset + headerLen)], as: UTF8.self)
        guard let descr = header.firstMatch(of: /'descr':\s*'([^']+)'/)?.1,
              let shapeText = header.firstMatch(of: /'shape':\s*\(([^)]*)\)/)?.1 else {
            throw Error.badFormat(header)
        }
        let fortran = header.contains("'fortran_order': True")
        let shape = shapeText.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let count = shape.reduce(1, *)
        let body = data.subdata(in: (offset + headerLen)..<data.count)
        var result = Array(shape: shape, floats: [], ints: [])
        switch String(descr) {
        case "<f4":
            result.floats = body.withUnsafeBytes { Swift.Array($0.bindMemory(to: Float.self).prefix(count)) }
        case "<f2":
            result.floats = body.withUnsafeBytes { $0.bindMemory(to: Float16.self).prefix(count).map(Float.init) }
        case "<f8":
            result.floats = body.withUnsafeBytes { $0.bindMemory(to: Double.self).prefix(count).map(Float.init) }
        case "<i8":
            result.ints = body.withUnsafeBytes { Swift.Array($0.bindMemory(to: Int64.self).prefix(count)) }
        case "<i4":
            result.ints = body.withUnsafeBytes { $0.bindMemory(to: Int32.self).prefix(count).map(Int64.init) }
        default:
            throw Error.badFormat(String(descr))
        }
        if fortran && shape.count > 1 {
            result.floats = toCOrder(result.floats, shape: shape)
            result.ints = toCOrder(result.ints, shape: shape)
        }
        return result
    }

    static func toCOrder<T>(_ values: [T], shape: [Int]) -> [T] {
        guard !values.isEmpty else { return values }
        var out = values
        let n = shape.count
        var cStrides = [Int](repeating: 1, count: n), fStrides = [Int](repeating: 1, count: n)
        for i in stride(from: n - 2, through: 0, by: -1) { cStrides[i] = cStrides[i + 1] * shape[i + 1] }
        for i in 1..<n { fStrides[i] = fStrides[i - 1] * shape[i - 1] }
        for c in 0..<values.count {
            var rem = c, f = 0
            for i in 0..<n { let idx = rem / cStrides[i]; rem %= cStrides[i]; f += idx * fStrides[i] }
            out[c] = values[f]
        }
        return out
    }

    public static func write(_ values: [Float], shape: [Int], to url: URL) throws {
        let shapeText = shape.count == 1 ? "(\(shape[0]),)" : "(" + shape.map(String.init).joined(separator: ", ") + ")"
        var header = "{'descr': '<f4', 'fortran_order': False, 'shape': \(shapeText), }"
        let total = 10 + header.utf8.count + 1
        header += String(repeating: " ", count: (64 - total % 64) % 64) + "\n"
        var data = Data([0x93] + Swift.Array("NUMPY".utf8) + [1, 0])
        let len = UInt16(header.utf8.count)
        data.append(contentsOf: [UInt8(len & 0xff), UInt8(len >> 8)])
        data.append(contentsOf: Swift.Array(header.utf8))
        values.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }
}
