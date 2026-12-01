import Foundation
import onnxruntime
import os

/// Тензор для обмена с ONNX Runtime. float16-входы и -выходы конвертируются автоматически.
public struct Tensor: Sendable {
    public enum Storage: Sendable {
        case float([Float])
        case int64([Int64])
    }

    public var shape: [Int]
    public var storage: Storage

    public init(float values: [Float], shape: [Int]) {
        precondition(values.count == shape.reduce(1, *), "shape \(shape) != count \(values.count)")
        self.shape = shape
        storage = .float(values)
    }

    public init(int64 values: [Int64], shape: [Int]) {
        precondition(values.count == shape.reduce(1, *), "shape \(shape) != count \(values.count)")
        self.shape = shape
        storage = .int64(values)
    }

    public var floats: [Float] {
        switch storage {
        case .float(let v): return v
        case .int64(let v): return v.map(Float.init)
        }
    }

    public var int64s: [Int64] {
        switch storage {
        case .int64(let v): return v
        case .float(let v): return v.map { Int64($0) }
        }
    }

    public var count: Int { shape.reduce(1, *) }
}

public enum OnnxError: Error, LocalizedError, Sendable {
    case runtime(String)
    case missingInput(String)

    public var errorDescription: String? {
        switch self {
        case .runtime(let m): return "ONNX Runtime: \(m)"
        case .missingInput(let n): return "Нет входа модели: \(n)"
        }
    }
}

/// Какой провайдер выполнения использовать.
public enum ExecutionProvider: String, Codable, Sendable, CaseIterable {
    case coreML = "coreml"
    case cpu = "cpu"
}

/// Общий для процесса `OrtEnv` и таблица функций C API.
final class OrtRuntime: @unchecked Sendable {
    static let shared = OrtRuntime()
    let api: OrtApi
    let env: OpaquePointer

    private init() {
        guard let base = OrtGetApiBase(), let apiPtr = base.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            fatalError("ONNX Runtime API \(ORT_API_VERSION) недоступен")
        }
        api = apiPtr.pointee
        var env: OpaquePointer?
        let status = api.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "GigaKit", &env)
        if let status {
            let message = String(cString: api.GetErrorMessage(status)!)
            api.ReleaseStatus(status)
            fatalError("Не удалось создать OrtEnv: \(message)")
        }
        self.env = env!
    }

    func check(_ status: OpaquePointer?) throws {
        guard let status else { return }
        let message = String(cString: api.GetErrorMessage(status)!)
        api.ReleaseStatus(status)
        throw OnnxError.runtime(message)
    }
}

/// Одна сессия ONNX Runtime. Не потокобезопасна для одновременных `run` из разных задач;
/// RecognitionEngine вызывает её только из своего actor.
public final class OnnxSession: @unchecked Sendable {
    public struct IO: Sendable {
        public let name: String
        public let elementType: ONNXTensorElementDataType
        public let shape: [Int]
    }

    public let path: URL
    public let inputs: [IO]
    public let outputs: [IO]
    public let provider: ExecutionProvider
    private let session: OpaquePointer
    private let memoryInfo: OpaquePointer
    private static let log = Logger(subsystem: "kz.aidilab.gigakit", category: "onnx")

    public init(path: URL, provider: ExecutionProvider, threads: Int = 0) throws {
        let rt = OrtRuntime.shared
        let api = rt.api
        var options: OpaquePointer?
        try rt.check(api.CreateSessionOptions(&options))
        defer { api.ReleaseSessionOptions(options) }
        try rt.check(api.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        if threads > 0 { try rt.check(api.SetIntraOpNumThreads(options, Int32(threads))) }
        try rt.check(api.SetInterOpNumThreads(options, 1))

        var usedProvider = ExecutionProvider.cpu
        var created: OpaquePointer?
        if provider == .coreML {
            do {
                let keys = ["ModelFormat", "MLComputeUnits", "RequireStaticInputShapes", "EnableOnSubgraphs"]
                let values = ["MLProgram", "ALL", "0", "0"]
                try Self.withCStrings(keys) { k in
                    try Self.withCStrings(values) { v in
                        try rt.check(api.SessionOptionsAppendExecutionProvider(options, "CoreML", k, v, keys.count))
                    }
                }
                try rt.check(api.CreateSession(rt.env, path.path, options, &created))
                usedProvider = .coreML
            } catch {
                Self.log.warning("CoreML EP недоступен для \(path.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public). Откат на CPU.")
                created = nil
            }
        }
        if created == nil {
            var cpuOptions: OpaquePointer?
            try rt.check(api.CreateSessionOptions(&cpuOptions))
            defer { api.ReleaseSessionOptions(cpuOptions) }
            try rt.check(api.SetSessionGraphOptimizationLevel(cpuOptions, ORT_ENABLE_ALL))
            if threads > 0 { try rt.check(api.SetIntraOpNumThreads(cpuOptions, Int32(threads))) }
            try rt.check(api.SetInterOpNumThreads(cpuOptions, 1))
            try rt.check(api.CreateSession(rt.env, path.path, cpuOptions, &created))
            usedProvider = .cpu
        }
        let s = created!
        session = s
        self.provider = usedProvider
        self.path = path

        var mem: OpaquePointer?
        try rt.check(api.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem))
        memoryInfo = mem!

        var allocator: UnsafeMutablePointer<OrtAllocator>?
        try rt.check(api.GetAllocatorWithDefaultOptions(&allocator))
        inputs = try Self.describe(session: s, count: { c in try rt.check(api.SessionGetInputCount(s, c)) },
                                   name: { i, a, n in try rt.check(api.SessionGetInputName(s, i, a, n)) },
                                   info: { i, t in try rt.check(api.SessionGetInputTypeInfo(s, i, t)) },
                                   allocator: allocator!)
        outputs = try Self.describe(session: s, count: { c in try rt.check(api.SessionGetOutputCount(s, c)) },
                                    name: { i, a, n in try rt.check(api.SessionGetOutputName(s, i, a, n)) },
                                    info: { i, t in try rt.check(api.SessionGetOutputTypeInfo(s, i, t)) },
                                    allocator: allocator!)
    }

    deinit {
        let api = OrtRuntime.shared.api
        api.ReleaseSession(session)
        api.ReleaseMemoryInfo(memoryInfo)
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) throws -> R) throws -> R {
        let duplicated = strings.map { strdup($0) }
        defer { duplicated.forEach { free($0) } }
        let pointers = duplicated.map { UnsafePointer<CChar>($0) }
        return try pointers.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    private static func describe(
        session: OpaquePointer,
        count: (UnsafeMutablePointer<Int>) throws -> Void,
        name: (Int, UnsafeMutablePointer<OrtAllocator>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> Void,
        info: (Int, UnsafeMutablePointer<OpaquePointer?>) throws -> Void,
        allocator: UnsafeMutablePointer<OrtAllocator>
    ) throws -> [IO] {
        let rt = OrtRuntime.shared
        let api = rt.api
        var n = 0
        try count(&n)
        var result: [IO] = []
        for i in 0..<n {
            var cName: UnsafeMutablePointer<CChar>?
            try name(i, allocator, &cName)
            let ioName = String(cString: cName!)
            try rt.check(api.AllocatorFree(allocator, cName))
            var typeInfo: OpaquePointer?
            try info(i, &typeInfo)
            defer { api.ReleaseTypeInfo(typeInfo) }
            var tensorInfo: OpaquePointer?
            try rt.check(api.CastTypeInfoToTensorInfo(typeInfo, &tensorInfo))
            var elementType = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
            var dims: [Int64] = []
            if let tensorInfo {
                try rt.check(api.GetTensorElementType(tensorInfo, &elementType))
                var dimCount = 0
                try rt.check(api.GetDimensionsCount(tensorInfo, &dimCount))
                dims = [Int64](repeating: 0, count: dimCount)
                try rt.check(api.GetDimensions(tensorInfo, &dims, dimCount))
            }
            result.append(IO(name: ioName, elementType: elementType, shape: dims.map(Int.init)))
        }
        return result
    }

    public func input(named name: String) -> IO? { inputs.first { $0.name == name } }

    /// Запускает граф. Возвращает все выходы по именам.
    public func run(_ feeds: [String: Tensor]) throws -> [String: Tensor] {
        let rt = OrtRuntime.shared
        let api = rt.api
        var values: [OpaquePointer?] = []
        var buffers: [UnsafeMutableRawPointer] = []
        defer {
            values.forEach { api.ReleaseValue($0) }
            buffers.forEach { $0.deallocate() }
        }
        for io in inputs {
            guard let tensor = feeds[io.name] else { throw OnnxError.missingInput(io.name) }
            var shape = tensor.shape.map(Int64.init)
            let byteCount: Int
            let raw: UnsafeMutableRawPointer
            switch io.elementType {
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT:
                let v = tensor.floats
                byteCount = v.count * 4
                raw = .allocate(byteCount: max(byteCount, 4), alignment: 16)
                v.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(raw), byteCount: byteCount) }
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16:
                let v = tensor.floats.map { Float16($0) }
                byteCount = v.count * 2
                raw = .allocate(byteCount: max(byteCount, 2), alignment: 16)
                v.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(raw), byteCount: byteCount) }
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64:
                let v = tensor.int64s
                byteCount = v.count * 8
                raw = .allocate(byteCount: max(byteCount, 8), alignment: 16)
                v.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(raw), byteCount: byteCount) }
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32:
                let v = tensor.int64s.map { Int32($0) }
                byteCount = v.count * 4
                raw = .allocate(byteCount: max(byteCount, 4), alignment: 16)
                v.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(raw), byteCount: byteCount) }
            default:
                throw OnnxError.runtime("Тип входа \(io.name) не поддерживается: \(io.elementType.rawValue)")
            }
            buffers.append(raw)
            var value: OpaquePointer?
            try rt.check(api.CreateTensorWithDataAsOrtValue(memoryInfo, raw, byteCount, &shape, shape.count, io.elementType, &value))
            values.append(value)
        }

        let inputNames = inputs.map { strdup($0.name) }
        let outputNames = outputs.map { strdup($0.name) }
        defer {
            inputNames.forEach { free($0) }
            outputNames.forEach { free($0) }
        }
        var outValues = [OpaquePointer?](repeating: nil, count: outputs.count)
        let inNamePtrs = inputNames.map { UnsafePointer<CChar>($0) }
        let outNamePtrs = outputNames.map { UnsafePointer<CChar>($0) }
        let inValuePtrs: [OpaquePointer?] = values
        try inNamePtrs.withUnsafeBufferPointer { inN in
            try outNamePtrs.withUnsafeBufferPointer { outN in
                try inValuePtrs.withUnsafeBufferPointer { inV in
                    try rt.check(api.Run(session, nil, inN.baseAddress, inV.baseAddress, inputs.count,
                                         outN.baseAddress, outputs.count, &outValues))
                }
            }
        }
        defer { outValues.forEach { api.ReleaseValue($0) } }

        var result: [String: Tensor] = [:]
        for (index, io) in outputs.enumerated() {
            guard let value = outValues[index] else { continue }
            var info: OpaquePointer?
            try rt.check(api.GetTensorTypeAndShape(value, &info))
            defer { api.ReleaseTensorTypeAndShapeInfo(info) }
            var elementType = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
            try rt.check(api.GetTensorElementType(info, &elementType))
            var dimCount = 0
            try rt.check(api.GetDimensionsCount(info, &dimCount))
            var dims = [Int64](repeating: 0, count: dimCount)
            try rt.check(api.GetDimensions(info, &dims, dimCount))
            let shape = dims.map(Int.init)
            let count = shape.reduce(1, *)
            var data: UnsafeMutableRawPointer?
            try rt.check(api.GetTensorMutableData(value, &data))
            switch elementType {
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT:
                let p = data!.bindMemory(to: Float.self, capacity: count)
                result[io.name] = Tensor(float: Array(UnsafeBufferPointer(start: p, count: count)), shape: shape)
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16:
                let p = data!.bindMemory(to: Float16.self, capacity: count)
                result[io.name] = Tensor(float: UnsafeBufferPointer(start: p, count: count).map(Float.init), shape: shape)
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64:
                let p = data!.bindMemory(to: Int64.self, capacity: count)
                result[io.name] = Tensor(int64: Array(UnsafeBufferPointer(start: p, count: count)), shape: shape)
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32:
                let p = data!.bindMemory(to: Int32.self, capacity: count)
                result[io.name] = Tensor(int64: UnsafeBufferPointer(start: p, count: count).map(Int64.init), shape: shape)
            case ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL:
                let p = data!.bindMemory(to: Bool.self, capacity: count)
                result[io.name] = Tensor(int64: UnsafeBufferPointer(start: p, count: count).map { $0 ? 1 : 0 }, shape: shape)
            default:
                throw OnnxError.runtime("Тип выхода \(io.name) не поддерживается: \(elementType.rawValue)")
            }
        }
        return result
    }
}
