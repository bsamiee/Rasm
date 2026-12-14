internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Subprocess

// --- [MODELS] --------------------------------------------------------------------------

internal struct AirCounts: Equatable, Sendable {
    internal let total: Int
    internal let alu: Int
    internal let texture: Int
    internal let memory: Int

    internal static let zero = Self(total: 0, alu: 0, texture: 0, memory: 0)

    internal func adding(_ other: Self) -> Self { Self(total: total + other.total, alu: alu + other.alu, texture: texture + other.texture, memory: memory + other.memory) }
}

internal struct PipelineStats: Equatable, Sendable {
    internal let maxThreadsPerThreadgroup: Int
    internal let simdWidth: Int
    internal let occupancyBps: Int
    internal let threadgroupBytes: Int
    internal let tileBytes: Int
    internal let binaryBytes: Int
    internal let codeBytes: Int
    internal let archiveBytes: Int
    internal let air: AirCounts

    internal static let empty = Self(maxThreadsPerThreadgroup: 0, simdWidth: 0, occupancyBps: 0, threadgroupBytes: 0, tileBytes: 0, binaryBytes: 0, codeBytes: 0, archiveBytes: 0, air: .zero)
}

internal struct CompileLatency: Equatable, Sendable {
    internal let coldNs: Int
    internal let archiveNs: Int
    internal let binaryArchiveNs: Int
    internal let cachedNs: Int
    internal let archiveBytes: Int
    internal let binaryBytes: Int
    internal let codeBytes: Int
}

internal struct CounterSampleProbe: Equatable, Sendable {
    internal let gpuNs: Int
    internal let hasStageUtilization: Bool
    internal let hasStatistics: Bool
}

private struct BinarySizes: Sendable {
    let archiveBytes: Int
    let binaryBytes: Int
    let codeBytes: Int

    static let zero = Self(archiveBytes: 0, binaryBytes: 0, codeBytes: 0)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readUInt32(_ data: Data, offset: Int, bigEndian: Bool) -> UInt32 {
    guardOffset(data, offset: offset, size: 4)
        ? unsafe data.withUnsafeBytes { bytes in
            let raw = unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            return bigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
        } : 0
}

private func readUInt64(_ data: Data, offset: Int, bigEndian: Bool) -> UInt64 {
    guardOffset(data, offset: offset, size: 8)
        ? unsafe data.withUnsafeBytes { bytes in
            let raw = unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            return bigEndian ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
        } : 0
}

private func guardOffset(_ data: Data, offset: Int, size: Int) -> Bool { offset >= 0 && offset + size <= data.count }

private func fixedName(_ data: Data, offset: Int, length: Int) -> String {
    guardOffset(data, offset: offset, size: length)
        ? {
            let slice = data[offset..<(offset + length)]
            let end = slice.firstIndex(of: 0) ?? slice.endIndex
            return String(decoding: slice[..<end], as: UTF8.self)
        }() : ""
}

private func parseStageObjectSizes(_ slice: Data) -> (binary: Int, code: Int) {
    let mhMagic64: UInt32 = 0xfeed_facf
    let lcSegment64: UInt32 = 0x19
    let magic = readUInt32(slice, offset: 0, bigEndian: false)
    let commandCount = Int(readUInt32(slice, offset: 16, bigEndian: false))
    let walked =
        magic == mhMagic64
        ? (0..<commandCount).reduce((offset: 32, binary: 0, code: 0)) { state, _ in
            let cmd = readUInt32(slice, offset: state.offset, bigEndian: false)
            let cmdSize = Int(readUInt32(slice, offset: state.offset + 4, bigEndian: false))
            let segSections = cmd == lcSegment64 ? Int(readUInt32(slice, offset: state.offset + 64, bigEndian: false)) : 0
            let added = (0..<segSections).reduce((binary: 0, code: 0)) { sum, sectionIndex in
                let secOffset = state.offset + 72 + sectionIndex * 80
                let secName = fixedName(slice, offset: secOffset, length: 16)
                let segName = fixedName(slice, offset: secOffset + 16, length: 16)
                let size = Int(readUInt64(slice, offset: secOffset + 40, bigEndian: false))
                let fileOffset = Int(readUInt32(slice, offset: secOffset + 48, bigEndian: false))
                let isStage = segName == "__TEXT" && (secName == "__compute" || secName == "__vertex" || secName == "__fragment" || secName == "__mesh")
                let directCode = segName == "__TEXT" && secName == "__text" ? size : 0
                let nestedCode = isStage && guardOffset(slice, offset: fileOffset, size: size) ? parseStageObjectSizes(Data(slice[fileOffset..<(fileOffset + size)])).code : 0
                return (sum.binary + (isStage ? size : 0), sum.code + directCode + nestedCode)
            }
            return cmdSize >= 8 ? (state.offset + cmdSize, state.binary + added.binary, state.code + added.code) : (slice.count, state.binary, state.code)
        } : (offset: 0, binary: 0, code: 0)
    return (walked.binary, walked.code)
}

private func parseArchiveSizes(_ archiveData: Data) -> BinarySizes {
    let fatCigam: UInt32 = 0xbeba_feca
    let fatCigam64: UInt32 = 0xbfba_feca
    let metalUniversal: UInt32 = 0xbeba_fecb
    let magicLE = readUInt32(archiveData, offset: 0, bigEndian: false)
    let is64 = magicLE == fatCigam64
    let isFat = magicLE == fatCigam || magicLE == metalUniversal || is64
    let count = isFat ? Int(readUInt32(archiveData, offset: 4, bigEndian: true)) : 0
    let entryStride = is64 ? 32 : 20
    let gpuSlice: (binary: Int, code: Int) = (0..<count).reduce((0, 0)) { total, index in
        let entryOffset = 8 + index * entryStride
        let sliceOffset = is64 ? Int(readUInt64(archiveData, offset: entryOffset + 8, bigEndian: true)) : Int(readUInt32(archiveData, offset: entryOffset + 8, bigEndian: true))
        let sliceSize = is64 ? Int(readUInt64(archiveData, offset: entryOffset + 16, bigEndian: true)) : Int(readUInt32(archiveData, offset: entryOffset + 12, bigEndian: true))
        let parsed = guardOffset(archiveData, offset: sliceOffset, size: sliceSize) ? parseStageObjectSizes(Data(archiveData[sliceOffset..<(sliceOffset + sliceSize)])) : (0, 0)
        return (total.binary + parsed.binary, total.code + parsed.code)
    }
    let direct = isFat ? (0, 0) : parseStageObjectSizes(archiveData)
    return BinarySizes(archiveBytes: archiveData.count, binaryBytes: gpuSlice.binary + direct.binary, codeBytes: gpuSlice.code + direct.code)
}

private func parseAirDisassembly(_ text: String) -> [String: AirCounts] {
    struct State {
        var current: String?
        var map: [String: AirCounts]
    }
    let final = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(into: State(current: nil, map: [:])) { state, rawLine in
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        switch true {
        case line.hasPrefix("define "):
            let afterAt = line.firstIndex(of: "@").map { index in line[line.index(after: index)...] }
            let end = afterAt?.firstIndex(of: "(")
            let name = afterAt.flatMap { tail in end.map { stop in String(tail[..<stop]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) } }
            state.current = name
            switch name {
            case let fn?: state.map[fn] = state.map[fn] ?? .zero
            case nil: ()
            }
        case line == "}": state.current = nil
        case !line.isEmpty && !line.hasSuffix(":") && !line.hasPrefix(";"):
            switch state.current {
            case let fn?:
                let isTexture = line.contains("@air.sample_texture") || line.contains("@air.read_texture") || line.contains("@air.write_texture") || line.contains("@air.gather_texture")
                let isMemory = line.contains(" load ") || line.contains("store ") || line.contains("atomicrmw") || line.contains("cmpxchg") || line.contains("@air.atomic")
                let isAlu = !isTexture && !isMemory
                let prior = state.map[fn] ?? .zero
                state.map[fn] = prior.adding(AirCounts(total: 1, alu: isAlu ? 1 : 0, texture: isTexture ? 1 : 0, memory: isMemory ? 1 : 0))
            case nil: ()
            }
        default: ()
        }
    }
    return final.map
}

private func durationNanoseconds(_ duration: Duration) -> Int {
    let components = duration.components
    return max(0, Int(components.seconds) * 1_000_000_000 + Int(components.attoseconds / 1_000_000_000))
}

private func defaultConstantValues(library: any MTLLibrary, functionName: String) -> MTLFunctionConstantValues? {
    switch library.makeFunction(name: functionName) {
    case let base? where !base.functionConstantsDictionary.isEmpty:
        let values = MTLFunctionConstantValues()
        base.functionConstantsDictionary.values.forEach { constant in
            switch constant.type {
            case .bool:
                var value = false
                unsafe values.setConstantValue(&value, type: .bool, index: constant.index)
            case .uint:
                var value: UInt32 = 0
                unsafe values.setConstantValue(&value, type: .uint, index: constant.index)
            case .int:
                var value: Int32 = 0
                unsafe values.setConstantValue(&value, type: .int, index: constant.index)
            case .float:
                var value: Float = 0
                unsafe values.setConstantValue(&value, type: .float, index: constant.index)
            case .ushort:
                var value: UInt16 = 0
                unsafe values.setConstantValue(&value, type: .ushort, index: constant.index)
            case .uchar:
                var value: UInt8 = 0
                unsafe values.setConstantValue(&value, type: .uchar, index: constant.index)
            default: ()
            }
        }
        return values
    default: return nil
    }
}

private func tempArchiveURL(label: String) -> URL { FileManager.default.temporaryDirectory.appending(path: "rasm-swift-\(label)-\(UUID().uuidString).metallib") }

// --- [SERVICES] ------------------------------------------------------------------------

internal actor PipelineInspector {
    internal static let shared = PipelineInspector()

    private var airCache: [URL: [String: AirCounts]] = [:]
    private var computeCache: [String: PipelineStats] = [:]

    internal func airCounts(bundle: Bundle, functionNames: [String]) async -> AirCounts {
        let metallibURL = bundle.url(forResource: "default", withExtension: "metallib")
        return await metallibURL.asyncMap { url in
            let table = await loadAirTable(at: url)
            return functionNames.reduce(.zero) { sum, name in sum.adding(table[name] ?? .zero) }
        } ?? .zero
    }

    internal func inspectCompute(device: any MTLDevice, bundle: Bundle, functionName: String, dynamicThreadgroupBytes: Int = 0) async -> PipelineStats {
        let key = "\(bundle.bundlePath)#\(functionName)#\(dynamicThreadgroupBytes)"
        return await computeCache[key].asyncOrElse {
            let stats = await computePipelineStats(device: device, bundle: bundle, functionName: functionName, dynamicThreadgroupBytes: dynamicThreadgroupBytes)
            computeCache[key] = stats
            return stats
        }
    }

    internal func measureCompile(device: any MTLDevice, bundle: Bundle, functionName: String) async throws(RenderingError) -> CompileLatency {
        let mtlLibrary = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: bundle)
        let constants = defaultConstantValues(library: mtlLibrary, functionName: functionName)
        let archiveURL = tempArchiveURL(label: functionName)
        defer { _ = try? FileManager.default.removeItem(at: archiveURL) }

        let coldLibrary = try PipelineLibrary(device: device, library: mtlLibrary, captureBinariesForArchive: true)
        let coldStart = ContinuousClock.now
        _ = try await coldLibrary.computePipeline(functionName: functionName, constantValues: constants)
        let coldNs = durationNanoseconds(ContinuousClock.now - coldStart)

        let cachedStart = ContinuousClock.now
        _ = try await coldLibrary.computePipeline(functionName: functionName, constantValues: constants)
        let cachedNs = durationNanoseconds(ContinuousClock.now - cachedStart)

        try await coldLibrary.serializeArchive(to: archiveURL)
        let archiveData = (try? Data(contentsOf: archiveURL)) ?? Data()
        let sizes = parseArchiveSizes(archiveData)

        let mapArchiveError: (NSError) -> RenderingError.Reason = { error in .creationFailed(.archive, error) }
        let mtl4Archive = try RenderingError.bridging(as: mapArchiveError) { try device.makeArchive(url: archiveURL) }
        let warmLibrary = try PipelineLibrary(device: device, library: mtlLibrary, lookupArchives: [mtl4Archive])
        let archiveStart = ContinuousClock.now
        _ = try await warmLibrary.computePipeline(functionName: functionName, constantValues: constants)
        let archiveNs = durationNanoseconds(ContinuousClock.now - archiveStart)

        let binaryArchiveNs = measureClassicBinaryArchive(device: device, library: mtlLibrary, functionName: functionName, constantValues: constants)
        return CompileLatency(
            coldNs: coldNs, archiveNs: archiveNs, binaryArchiveNs: binaryArchiveNs, cachedNs: cachedNs, archiveBytes: sizes.archiveBytes, binaryBytes: sizes.binaryBytes, codeBytes: sizes.codeBytes)
    }

    internal func probeCounterSampleBuffer(device: any MTLDevice, bundle: Bundle, source: any MTLTexture, destination: any MTLTexture) -> CounterSampleProbe {
        let counterSets = device.counterSets ?? []
        let timestampSet = counterSets.first { counterSet in counterSet.name == MTLCommonCounterSet.timestamp.rawValue }
        let hasStageUtil = counterSets.contains { counterSet in counterSet.name == MTLCommonCounterSet.stageUtilization.rawValue }
        let hasStats = counterSets.contains { counterSet in counterSet.name == MTLCommonCounterSet.statistic.rawValue }
        let canSample = device.supportsCounterSampling(.atStageBoundary)
        let measuredNs: Int =
            switch (canSample, timestampSet, try? PipelineLibrary.loadEffectsLibrary(device: device, bundle: bundle)) {
            case (true, let tsSet?, let mtlLib?):
                {
                    let desc = MTLCounterSampleBufferDescriptor()
                    desc.counterSet = tsSet
                    desc.storageMode = .shared
                    desc.sampleCount = 2
                    let sampleBuffer = try? device.makeCounterSampleBuffer(descriptor: desc)
                    let function = mtlLib.makeFunction(name: "field_copy")
                    let pipeline = function.flatMap { fn in try? device.makeComputePipelineState(function: fn) }
                    let queue = device.makeCommandQueue()
                    let commandBuffer = queue?.makeCommandBuffer()
                    return switch (sampleBuffer, pipeline, commandBuffer) {
                    case (let sb?, let pso?, let cb?):
                        {
                            let passDesc = MTLComputePassDescriptor()
                            passDesc.sampleBufferAttachments[0].sampleBuffer = sb
                            passDesc.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0
                            passDesc.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1
                            let encoder = cb.makeComputeCommandEncoder(descriptor: passDesc)
                            encoder?.setComputePipelineState(pso)
                            encoder?.setTexture(destination, index: 0)
                            encoder?.setTexture(source, index: 1)
                            let tgW = max(1, min(pso.threadExecutionWidth, destination.width))
                            let tgH = max(1, min(pso.maxTotalThreadsPerThreadgroup / tgW, destination.height))
                            encoder?.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1), threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
                            encoder?.endEncoding()
                            let startCal = device.sampleTimestamps()
                            cb.commit()
                            cb.waitUntilCompleted()
                            let endCal = device.sampleTimestamps()
                            let resolved = try? sb.resolveCounterRange(0..<2)
                            let stride = MemoryLayout<MTLCounterResultTimestamp>.stride
                            let scale = endCal.cpu > startCal.cpu && endCal.gpu > startCal.gpu ? Double(endCal.cpu - startCal.cpu) / Double(endCal.gpu - startCal.gpu) : 1.0
                            return switch resolved {
                            case let data? where data.count >= 2 * stride:
                                unsafe data.withUnsafeBytes { bytes in
                                    let t0 = unsafe bytes.loadUnaligned(fromByteOffset: 0, as: MTLCounterResultTimestamp.self).timestamp
                                    let t1 = unsafe bytes.loadUnaligned(fromByteOffset: stride, as: MTLCounterResultTimestamp.self).timestamp
                                    return t0 > 0 && t1 >= t0 ? Int((Double(t1 - t0) * scale).rounded()) : 0
                                }
                            default: 0
                            }
                        }()
                    default: 0
                    }
                }()
            default: 0
            }
        return CounterSampleProbe(gpuNs: measuredNs, hasStageUtilization: hasStageUtil, hasStatistics: hasStats)
    }

    private func loadAirTable(at url: URL) async -> [String: AirCounts] {
        await airCache[url].asyncOrElse {
            let output = try? await Subprocess.run(
                .path("/usr/bin/xcrun"), arguments: ["metal-objdump", "--metallib", "-d", url.path(percentEncoded: false)], output: .string(limit: 128 * 1024 * 1024))
            let parsed = output.flatMap(\.standardOutput).map(parseAirDisassembly) ?? [:]
            airCache[url] = parsed
            return parsed
        }
    }

    private func computePipelineStats(device: any MTLDevice, bundle: Bundle, functionName: String, dynamicThreadgroupBytes: Int) async -> PipelineStats {
        let air = await airCounts(bundle: bundle, functionNames: [functionName])
        let archiveURL = tempArchiveURL(label: functionName)
        defer { _ = try? FileManager.default.removeItem(at: archiveURL) }
        return switch try? PipelineLibrary.loadEffectsLibrary(device: device, bundle: bundle) {
        case let mtlLibrary?:
            await {
                let constants = defaultConstantValues(library: mtlLibrary, functionName: functionName)
                let lib = try? PipelineLibrary(device: device, library: mtlLibrary, captureBinariesForArchive: true)
                let pso = await lib.asyncMap { library in try? await library.computePipeline(functionName: functionName, constantValues: constants) }
                await lib.asyncMap { library in try? await library.serializeArchive(to: archiveURL) }
                let sizes = (try? Data(contentsOf: archiveURL)).map(parseArchiveSizes) ?? .zero
                let deviceMax = max(1, device.maxThreadsPerThreadgroup.width)
                let maxThreads = pso?.maxTotalThreadsPerThreadgroup ?? 0
                let simd = pso?.threadExecutionWidth ?? 0
                let tgBytes = (pso?.staticThreadgroupMemoryLength ?? 0) + dynamicThreadgroupBytes
                let tileBytes = pso?.imageblockMemoryLength(forDimensions: MTLSize(width: 32, height: 8, depth: 1)) ?? 0
                let occupancyBps = maxThreads > 0 ? Int((Double(maxThreads) * 10_000 / Double(deviceMax)).rounded()) : 0
                return PipelineStats(
                    maxThreadsPerThreadgroup: maxThreads, simdWidth: simd, occupancyBps: occupancyBps, threadgroupBytes: tgBytes, tileBytes: tileBytes, binaryBytes: sizes.binaryBytes,
                    codeBytes: sizes.codeBytes, archiveBytes: sizes.archiveBytes, air: air)
            }()
        case nil: PipelineStats.empty
        }
    }

    private func measureClassicBinaryArchive(device: any MTLDevice, library: any MTLLibrary, functionName: String, constantValues: MTLFunctionConstantValues?) -> Int {
        let archiveURL = tempArchiveURL(label: "bin-\(functionName)")
        defer { _ = try? FileManager.default.removeItem(at: archiveURL) }
        let archiveDesc = MTLBinaryArchiveDescriptor()
        let builder = try? device.makeBinaryArchive(descriptor: archiveDesc)
        let function: (any MTLFunction)? =
            switch constantValues {
            case let values?: try? library.makeFunction(name: functionName, constantValues: values)
            case nil: library.makeFunction(name: functionName)
            }
        let psoDesc = MTLComputePipelineDescriptor()
        psoDesc.computeFunction = function
        let serialized: ()? = builder.flatMap { archive in
            switch Result(catching: {
                try archive.addComputePipelineFunctions(descriptor: psoDesc)
                try archive.serialize(to: archiveURL)
            }) {
            case .success: ()
            case .failure: nil
            }
        }
        let readerDesc = MTLBinaryArchiveDescriptor()
        readerDesc.url = archiveURL
        let reader = serialized != nil ? (try? device.makeBinaryArchive(descriptor: readerDesc)) : nil
        return switch reader {
        case let archive?:
            {
                let lookupDesc = MTLComputePipelineDescriptor()
                lookupDesc.computeFunction = function
                lookupDesc.binaryArchives = [archive]
                let start = ContinuousClock.now
                _ = try? device.makeComputePipelineState(descriptor: lookupDesc, options: [], reflection: nil)
                return durationNanoseconds(ContinuousClock.now - start)
            }()
        case nil: 0
        }
    }
}

extension Optional {
    fileprivate func asyncMap<Output: Sendable>(_ transform: (Wrapped) async -> Output) async -> Output? {
        switch self {
        case let value?: await transform(value)
        case nil: nil
        }
    }

    fileprivate func asyncOrElse(_ fallback: () async -> Wrapped) async -> Wrapped {
        switch self {
        case let value?: value
        case nil: await fallback()
        }
    }
}
