# [GPU_AND_INTEROPERABILITY]

Swift `MTLCaptureManager` `.gputrace` capture, `MTLLogState` shader logging, and mixed Swift/C++26/Objective-C++ symbol and ABI diagnostics. Use `../SKILL.md` for general LLDB sessions, `cpp:metal` for Metal validation flags and `gpucapture`/`gpudebug` CLI, and `cpp:debugging` for native sanitizer frames.

## [01]-[GPU_CAPTURE_AND_SHADER_LOGGING]

Enable `MTL_DEBUG_LAYER=1`, `MTL_SHADER_VALIDATION=1`, `MTL_HUD_ENABLED=1`, and `MTL_CAPTURE_ENABLED=1` (`cpp:metal`) when diagnosing residency or bounds faults. Capture single problem frames programmatically into `.gputrace` bundles and stream `MTLLogState` shader logs directly from Swift:

```swift
func captureSingleMetalFrame(device: any MTLDevice, destinationURL: URL, render: () throws -> Void) throws {
    let descriptor = MTLCaptureDescriptor()
    descriptor.captureObject = device
    descriptor.destination = .gpuTraceDocument
    descriptor.outputURL = destinationURL
    try MTLCaptureManager.shared().startCapture(with: descriptor)
    defer { MTLCaptureManager.shared().stopCapture() }
    try render()
}
```

- Attach `MTLLogState` (`MTLLogStateDescriptor`) onto queue descriptors to inspect MSL `os_log` streams directly in Console
- Guard unmade Metal 4 residency bindings by checking `addFeedbackHandler` errors on committed `MTL4CommandBuffer` batches
- Open captured `.gputrace` files in Xcode's Metal Debugger to inspect Shader Profiler counters, GPU occupancy, and live buffer bytes

## [02]-[MIXED_SWIFT_CPP_AND_OBJCPP_ABI]

Diagnose C++26 bridging faults, `@c` signature mismatches, dynamic symbol lookup misses, and `MemberImportVisibility` header collisions using binary and interface inspection tools:

```bash
xcrun nm -gjU <binary> | rg <symbol>
xcrun vtool -show-build <binary>
xcrun dyld_info -dependents -exports <binary>
```

| [INDEX] | [FAILURE_MODE]                         | [DIAGNOSTIC_COMMAND_OR_CAUSE]                                 |
| :-----: | :------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Missing exported C/Swift ABI symbol    | `nm -gjU` checks visibility; add `@c(name)` or `extern "C"`   |
|  [02]   | Weak-import or macOS min-version fault | `vtool -show-build` and `dyld_info -fixups`                   |
|  [03]   | C++ exception abort across Swift frame | Missing `noexcept` on bridged C++ APIs                        |
|  [04]   | Generated header mismatch for Clang    | Emit `-emit-clang-header-path` and diff C23 prototypes        |
|  [05]   | Imported C/C++ module interface check  | Inspect generated Swift view via `swift-synthesize-interface` |

- Switch LLDB expression context explicitly (`evaluate -l c++` or `repl` `expr -l objc++ -- ...`) when inspecting raw C++/ObjC++ frames below Swift
- Verify that `@c @implementation` prototypes match C23 headers verbatim and never rely on fragile `@_cdecl` shims
