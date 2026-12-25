internal import Darwin
internal import Effects
internal import Rendering
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [VALUES] --------------------------------------------------------------------------

private let library = Mutex<PipelineLibrary?>(nil)

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ShaderUseTests {
    @Test func theRunEndsWithTheFunctionsNoCaseMadeAPipelineOf() throws {
        let shared = try EffectLibrary.pipelineLibrary(on: GPU.current.device)
        library.withLock { held in held = shared }
        let isRegistered = atexit {
            let unused = library.withLock { held in held?.unusedFunctionNames.sorted() ?? [] }
            print("shader functions no case made a pipeline of: \(unused.joined(separator: ", "))")
        }
        #expect(isRegistered == 0)
    }
}
