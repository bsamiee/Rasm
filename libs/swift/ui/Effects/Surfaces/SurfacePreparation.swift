internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class SurfacePreparation {
    private struct Key: Equatable, Sendable {
        let device: UInt64
        let format: MTLPixelFormat
        let pipelines: Set<EffectLibrary.Pipeline>
    }

    private var attempt: (key: Key, work: Task<Void, Never>, result: Result<Renderer, RenderingError>?)?

    var failure: RenderingError? { attempt?.result?.failure }
    var isReady: Bool { attempt?.result?.success != nil }
    var isRunning: Bool { attempt != nil && attempt?.result == nil }

    func prepare(_ pipelines: Set<EffectLibrary.Pipeline>, on device: (any MTLDevice)?, as format: MTLPixelFormat, again: Bool, then settled: @escaping @MainActor () -> Void) {
        let wanted = device.map { device in (device: device, key: Key(device: device.registryID, format: format, pipelines: pipelines)) }
        let isRepeated: Bool = again && failure != nil
        switch wanted {
        case nil: cancel()
        case (_, let key)? where attempt?.key == key && !isRepeated: break
        case (let device, let key)?:
            cancel()
            let work = Task<Void, Never> { [weak self] in
                let result = await Result { () async throws(RenderingError) in try await EffectLibrary.prepare(key.pipelines, device: device, format: key.format) }
                self?.settle(result, then: settled)
            }
            attempt = (key: key, work: work, result: nil)
        }
    }

    func cancel() { attempt.take()?.work.cancel() }

    private func settle(_ result: Result<Renderer, RenderingError>, then settled: @MainActor () -> Void) {
        switch attempt {
        case let current? where !Task.isCancelled:
            attempt = (key: current.key, work: current.work, result: result)
            settled()
        case .some, nil: break
        }
    }
}
