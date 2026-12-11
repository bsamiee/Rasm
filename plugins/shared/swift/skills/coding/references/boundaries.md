# [BOUNDARIES]

System boundaries: extensible discriminated `Codable`, `System.FileDescriptor` confinement and locking, `Subprocess` and `kqueue` process monitoring, live `Configuration` + `ServiceLifecycle` + `UnixSignals`, `OTel` + `OSSignposter` + `MetricKit`, macOS security/Keychain/post-quantum `CryptoKit`, `SMAppService`, `AppIntents`, and `Sparkle`.

## [01]-[DISCRIMINATED_CODABLE_AND_OPEN_ENUMS]

Wire enums that external producers extend wrap a known `RawRepresentable` case type alongside `.unknown(Raw)` so decoding skips unknown tags without breaking strict consumers. SDK C constants (`LAUNCH_JOBKEY_*`) bind cleanly via explicit `CodingKeys` structs:

```swift
enum OpenCoded<Known: RawRepresentable & Hashable & Sendable>: Hashable, Sendable where Known.RawValue: Hashable & Sendable {
    case known(Known)
    case unknown(Known.RawValue)

    init(rawValue: Known.RawValue) { self = Known(rawValue: rawValue).map(Self.known) ?? .unknown(rawValue) }
}

extension OpenCoded: Codable where Known.RawValue: Codable {
    init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(Known.RawValue.self))
    }
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self { case .known(let value): try container.encode(value.rawValue); case .unknown(let raw): try container.encode(raw) }
    }
}
```

- Protocols requiring flat `_tag` coding use macro synthesis (`macros.md`) instead of runtime `Mirror` encoders
- `Codable` types decode JSON in place of `JSONSerialization`, as its `NSNumber` values answer `as? Int` for `true` and `as? Bool` for `1`
- `contains(.result)` inside hand-written `init(from:)` distinguishes `"result": null` from an omitted `"result"` key
- `Date` properties configure ISO-8601 fractional-second strategies on one shared `JSONDecoder` / `JSONEncoder` instead of per-model formatters
- `DecodingError` failures report context via `NSDebugDescriptionErrorKey` on bridged `NSError`s, because `localizedDescription` omits key paths

## [02]-[FILE_DESCRIPTOR_LOCKS_AND_CONFINEMENT]

Use `System.FileDescriptor` in place of legacy `Foundation.FileHandle`. Pair kernel-enforced advisory locking (`O_EXLOCK`) and path confinement (`O_RESOLVE_BENEATH`) with inode identity checks so writers serialize across processes and untrusted relative names cannot escape a root directory:

```swift
func openConfinedLocked(relativePath: FilePath, inside rootDirectory: FileDescriptor) throws(Errno) -> FileDescriptor {
    let raw = unsafe relativePath.withPlatformString { cName in
        unsafe openat(rootDirectory.rawValue, cName, O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NOFOLLOW | O_RESOLVE_BENEATH, 0o600)
    }
    guard raw >= 0 else { throw Errno(rawValue: errno) }
    return FileDescriptor(rawValue: raw)
}

func sameInode(descriptor: FileDescriptor, path: FilePath) -> Bool {
    var fdStat = Darwin.stat(), pathStat = Darwin.stat()
    guard unsafe fstat(descriptor.rawValue, &fdStat) == 0,
          unsafe path.withPlatformString({ cPath in unsafe lstat(cPath, &pathStat) == 0 })
    else { return false }
    return fdStat.st_dev == pathStat.st_dev && fdStat.st_ino == pathStat.st_ino
}
```

- `O_RESOLVE_BENEATH` rejects `..` traversal and escaping symlinks with `ENOTCAPABLE`, as `O_NOFOLLOW` guards the last component alone
- `*at` calls other than `openat` take `AT_RESOLVE_BENEATH`, and `System` `Stat` takes `Stat.Flags.resolveBeneath`
- `O_EXLOCK` acquires an advisory exclusive lock atomically at `open`, removing race windows between open and separate `flock` calls
- Comparing `(st_dev, st_ino)` detects unlinked or atomically replaced files across concurrent writers
- Paths from `proc_pidpath` resolve via `realpath` before comparing with `URL` paths because `resolvingSymlinksInPath()` strips `/private`

## [03]-[SUBPROCESS_AND_KQUEUE_EXIT_WATCH]

`Subprocess.run` executes children directly without `/bin/sh` or `Foundation.Process`. Identify already-running processes by `(pid_t, ri_proc_start_abstime)` from `proc_pid_rusage` to defeat PID reuse, and watch exits synchronously via `kqueue` `EVFILT_PROC` (`NOTE_EXIT | NOTE_EXITSTATUS`):

```swift
enum ToolFailure: Error { case unfinished(any Error), exited(TerminationStatus, diagnostics: String) }

func runTool(_ executable: FilePath, arguments: [String]) async throws(ToolFailure) -> String {
    let outcome = await Result {
        try await Subprocess.run(.path(executable), arguments: Arguments(arguments), output: .string(limit: 1_048_576), error: .string(limit: 65_536))
    }
    return switch outcome {
    case .success(let run) where run.terminationStatus.isSuccess: run.standardOutput
    case .success(let run): throw .exited(run.terminationStatus, diagnostics: run.standardError)
    case .failure(let error): throw .unfinished(error)
    }
}
```

```swift
struct ProcessIdentity: Hashable, Sendable {
    let pid: pid_t
    let startAbsoluteTime: UInt64

    init?(pid: pid_t) {
        var usage = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &usage) { ptr in
            unsafe ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard rc == 0 else { return nil }
        (self.pid, self.startAbsoluteTime) = (pid, usage.ri_proc_start_abstime)
    }
}
```

```swift
func awaitProcessExitStatus(pid: pid_t) -> Int32? {
    let kq = kqueue()
    guard kq >= 0 else { return nil }
    defer { _ = close(kq) }
    var change = unsafe kevent(
        ident: UInt(bitPattern: Int(pid)), filter: Int16(EVFILT_PROC),
        flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT) | UInt32(bitPattern: NOTE_EXITSTATUS),
        data: 0, udata: nil,
    )
    var event = unsafe kevent()
    return unsafe kevent(kq, &change, 1, &event, 1, nil) > 0 ? unsafe Int32(event.data) : nil
}
```

- `Subprocess.run` throws on a failed launch or output past its `limit`, and a nonzero exit only shows in `terminationStatus`
- `Subprocess.run` with `.unicodeScalarSequence(["\n"])` avoids splitting JSON strings on unescaped U+2028 or U+2029 line separators
- Set `createSession` and `.gracefulShutDown(toProcessGroup: true, ...)` when child tools spawn grandchildren so cancellation cleans up the tree
- `toProcessGroup: true` without `createSession` or a `processGroupID` signals the inherited group, the calling process included
- Kernel `filt_procattach` returns `EACCES` unless the observer is a parent, tracer, or permitted to signal the target process
- `EVFILT_PROC` returns exact wait status in `event.data`, unlike `DispatchSource.makeProcessSource`

## [04]-[CONFIGURATION_SERVICE_AND_OTEL]

`Configuration` layers providers in strict precedence (`EnvironmentVariablesProvider` -> `CommandLineArgumentsProvider` -> `ReloadingFileProvider`), feeding `ServiceLifecycle.ServiceGroup` (with explicit `import UnixSignals` for `.sigint`/`.sigterm`/`.sigquit` under `MemberImportVisibility`) alongside `OTel`, `Tracing`, `Logging`, and `OSSignposter`:

```swift
func runManagedService(config: ConfigReader, services: [any Service], logger: Logging.Logger) async throws {
    let signposter = OSSignposter(subsystem: "com.example.service", category: "Lifecycle")
    let interval = signposter.beginInterval("RunServiceGroup", id: signposter.makeSignpostID())
    defer { signposter.endInterval("RunServiceGroup", interval) }
    let logRetention = config.int(forKey: "telemetry.retentionDays", default: 7)
    logger.info("Starting service group", metadata: ["retentionDays": .stringConvertible(logRetention)])
    let group = ServiceGroup(services: services, gracefulShutdownSignals: [.sigint, .sigterm], cancellationSignals: [.sigquit], logger: logger)
    try await group.run()
}
```

- `int(forKey:default:)` also answers its default for a value failing conversion, seen by `AccessReporter` alone; `requiredInt(forKey:)` throws
- `withLogger(_:_:)` binds `Logger.current` across child tasks in place of a logger parameter, and `Task.detached` drops the binding
- Encode sensitive config keys in `SecretsSpecifier` so `AccessReporter` redacts credentials in startup diagnostics automatically
- Run `ReloadingFileProvider` and OTel exporters directly inside `ServiceGroup` so `SIGTERM` flushes pending spans and metrics cleanly
- Wrap non-cancellable blocking shutdown calls inside `cancelOnGracefulShutdown` inside `Service.run()`
- Pass `TRACEPARENT` across child process boundaries via `EnvironmentCarrier` and extract with `InstrumentationSystem.instrument.extract`

## [05]-[CODE_REQUIREMENTS_KEYCHAIN_AND_CRYPTO]

Kernel XPC/Mach peer validation uses `LightweightCodeRequirements` + `XPCListener` with `XPCPeerRequirement`, while credentials live strictly in Data Protection Keychain (`kSecUseDataProtectionKeychain: true`) gated by `LAContext`, paired with post-quantum `CryptoKit` (`MLKEM768`, `MLDSA65`, `HPKE`):

```swift
func createTeamXPCListener(service: String, peerSigningID: String) throws -> XPCListener {
    try XPCListener(service: service, requirement: .isFromSameTeam(andMatchesSigningIdentifier: peerSigningID)) { request in
        request.accept { (_: Data) in Data() }
    }
}

func storeBiometricSecret(_ secret: Data, service: String, account: String, context: LAContext) throws(NSError) {
    var cfError: Unmanaged<CFError>?
    guard let access = unsafe SecAccessControlCreateWithFlags(
        kCFAllocatorDefault, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.biometryCurrentSet], &cfError,
    ) else { throw unsafe cfError?.takeRetainedValue() as NSError? ?? NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam)) }
    let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        kSecValueData: secret, kSecAttrAccessControl: access, kSecUseDataProtectionKeychain: true, kSecUseAuthenticationContext: context,
    ]
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}
```

- Pass `kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSCheckTrustedAnchors` in static code checks, never `kSecCSBasicValidateOnly`
- Set `context.interactionNotAllowed = true` in non-UI daemons so locked keychain items fail cleanly with `errSecInteractionNotAllowed`
- Compare `context.evaluatedPolicyDomainState` across launches to detect biometric enrollment changes without prompting
- Use `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256` for hybrid post-quantum encryption of long-lived archives

## [06]-[SERVICE_MANAGEMENT_AND_APPINTENTS]

`ServiceManagement.SMAppService` registers embedded login items, launch agents, and daemons without external scripts. `AppIntents` executes `perform()` off-main and supports retry, foreground continuation, and `@Dependency` injection:

```swift
func ensureAgentRegistered(plistName: String) throws(NSError) -> SMAppService.Status {
    let service = SMAppService.agent(plistName: plistName)
    switch service.status {
        case .notRegistered, .notFound: do { try service.register() } catch { throw error as NSError }
        case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
        case .enabled: break
        @unknown default: break
    }
    return service.status
}

struct RefreshCatalogIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh Catalog"
    static let supportedModes: IntentModes = [.background]
    @Parameter(title: "Force Reload") var force: Bool
    func perform() async throws -> some IntentResult { .result() }
}
```

- Declare `supportedModes: IntentModes` explicitly in place of deprecated `openAppWhenRun`
- Register `@Dependency` actors once in `AppDependencyManager.shared` at launch; attach `@Dependency` strictly to `AppIntent` or `EntityQuery`
- Use `EntityCollection<Entity>` with `resolvedEntities()` for large stores instead of eager `[Entity]` arrays
- Run `xcrun appintentsmetadataprocessor` during SwiftPM app bundling with `-emit-const-values` so Shortcuts discovers intents

## [07]-[SPARKLE_UPDATES_AND_METRICKIT]

`Sparkle` verifies EdDSA (`SUPublicEDKey`) signatures over HTTPS `SUFeedURL` feeds and delegates privileged replacements to its XPC installer service. `MetricKit.MetricManager` streams `diagnosticReports` and `metricReports` grouped by `StateReportingDomain` without polling files:

```swift
@MainActor
final class UpdateCoordinator: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    func start() { controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil) }
    func allowedChannels(for updater: SPUUpdater) -> Set<String> { ["release"] }
}

func streamMetricDiagnostics(domains: Set<StateReportingDomain>) async {
    for await report in MetricManager(enabledStateReportingDomains: domains).diagnosticReports { _ = report }
}
```

- Reject plain HTTP appcast feeds and legacy DSA signatures; rotate Ed25519 keys via Keychain-stored `sign_update` secrets
- Increment `CFBundleVersion` monotonically per `<sparkle:version>` entry; Sparkle sorts updates by build number
- Keep `NSApplication.shared` lifecycle and AppKit menu actions decoupled from `SPUUpdater` via `SPUUserDriver` for headless or custom UI updates
