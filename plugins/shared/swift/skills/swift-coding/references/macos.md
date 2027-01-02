# [MACOS]

macOS app services: peers and secrets, login items and intents, updates and metrics, screen capture, changes that outlive their process, event taps, and calls into other processes.

## [01]-[PEERS_AND_SECRETS]

`XPCListener` checks each peer against its `XPCPeerRequirement`, and the data protection keychain (`kSecUseDataProtectionKeychain`) holds credentials behind an access control that an `LAContext` satisfies:

```swift
func createTeamXPCListener(service: String, peerSigningID: String) throws(any Error) -> XPCListener {
    try XPCListener(service: service, requirement: .isFromSameTeam(andMatchesSigningIdentifier: peerSigningID)) { request in
        request.accept { (_: Data) in Data() }
    }
}

func storeBiometricSecret(_ secret: Data, service: String, account: String, context: LAContext) throws(NSError) {
    let access = try withUnsafeTemporaryAllocation(of: Unmanaged<CFError>?.self, capacity: 1) { failure throws(NSError) in
        unsafe failure.initialize(repeating: nil)
        return switch unsafe SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.biometryCurrentSet], failure.baseAddress) {
        case let access?: access
        case nil: throw unsafe failure[0]?.takeRetainedValue() as NSError? ?? NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam))
        }
    }
    let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account, kSecValueData: secret, kSecAttrAccessControl: access,
        kSecUseDataProtectionKeychain: true, kSecUseAuthenticationContext: context
    ]
    return switch SecItemAdd(query as CFDictionary, nil) {
    case errSecSuccess: ()
    case let status: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}
```

- Static code checks take `[.checkTrustedAnchors, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)]`
- `kSecCSBasicValidateOnly` skips the main executable and resources, so it answers nothing about tampering
- Set `context.interactionNotAllowed = true` in non-UI daemons so locked keychain items fail cleanly with `errSecInteractionNotAllowed`
- `context.domainState.biometry.stateHash` changes with biometric enrollment, and a major OS release can change it too
- Use `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256` for hybrid post-quantum encryption of long-lived archives

## [02]-[LOGIN_ITEMS_AND_INTENTS]

`SMAppService` registers login items, agents, and daemons embedded in an app bundle, and `AppIntents` runs `perform()` off the main actor with `@Dependency` values:

```swift
func registeredAgent(plistName: String) throws(NSError) -> SMAppService.Status {
    let service = SMAppService.agent(plistName: plistName)
    return switch service.status {
    case .notRegistered, .notFound: try Result { try service.register() }.mapError { $0 as NSError }.map { service.status }.get()
    case let status: status
    }
}

struct RefreshCatalogIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh Catalog"
    static let supportedModes: IntentModes = [.background]
    @Parameter(title: "Force Reload") var force: Bool
    func perform() async -> some IntentResult { .result() }
}
```

- `.requiresApproval` answers until a person enables the item in the Login Items pane, which `SMAppService.openSystemSettingsLoginItems()` opens
- Declare `supportedModes: IntentModes` explicitly in place of `openAppWhenRun`, which other platforms deprecate and macOS accepts silently
- Register `@Dependency` actors once in `AppDependencyManager.shared` at launch; attach `@Dependency` strictly to `AppIntent` or `EntityQuery`
- Use `EntityCollection<Entity>` with `resolvedEntities()` for large stores instead of eager `[Entity]` arrays
- Run `xcrun appintentsmetadataprocessor` during SwiftPM app bundling with `-emit-const-values` so Shortcuts discovers intents

## [03]-[UPDATES_AND_METRICS]

`Sparkle` verifies each archive of its `SUFeedURL` feed against `SUPublicEDKey`, and `MetricManager` streams `diagnosticReports` and `metricReports`, each tagged with states its app reported under a `StateReportingDomain`:

```swift
@MainActor final class ReleaseChannel: NSObject, SPUUpdaterDelegate {
    let names: Set<String>
    init(_ names: Set<String>) { self.names = names }
    func allowedChannels(for updater: SPUUpdater) -> Set<String> { names }
}

@MainActor func startedUpdater(channel: ReleaseChannel) -> SPUStandardUpdaterController {
    SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: channel, userDriverDelegate: nil)
}

func diagnosticEvents<Event>(from manager: MetricManager, as event: @escaping @Sendable (DiagnosticReport) -> Event) -> some AsyncSequence<Event, Never> {
    manager.diagnosticReports.map(event)
}
```

- `Sparkle` at most logs a plain HTTP `SUFeedURL`, so a build check refuses one
- One update changes its EdDSA key or its Developer ID team, never both, as an old key or an old team has to validate it
- `SUEnableInstallerLauncherService` starts the installer of a sandboxed app through XPC, and an unsandboxed app leaves it out
- `SUVerifyUpdateBeforeExtraction` validates an archive before it unpacks, and `SURequireSignedFeed` fails updater start without it
- Increment `CFBundleVersion` monotonically per `<sparkle:version>` entry; Sparkle sorts updates by build number
- `SPUUpdater` takes any `SPUUserDriver`, so a headless or custom interface replaces the standard driver and keeps update checks
- Hold the updater and its delegates at the same app service. Sparkle references the delegates weakly
- Use one `MetricManager` for metric and diagnostic subscriptions. Aggregate app-wide metrics separately from signpost interval entries

## [04]-[CAPTURE]

`SCStream` delivers screen samples backed by a `CVPixelBuffer`. Bound the time the consumer holds the capture surface. Copy pixels into a consumer-owned pool when asynchronous work or history would hold the capture queue's surfaces.

- Set `queueDepth` (3 to 8) above the frames a reader holds at once, as a stream out of surfaces stalls
- Filter by `excludingApplications:` with every other app, as a stream that includes an app's window adds a sharing overlay window to that app
- Carry the buffer owner through every deferred image render or GPU use that reads its pixels
- Convert `contentRect` from surface points with `scaleFactor`. Map `dirtyRects` from surface pixels through the same pixel-to-destination transform
- Flip rectangles between AppKit and Core Graphics by one screen's `frame` and `CGDisplayBounds`, as each learns of a display change at its own time
- Apply `contentScale` when relating original content to the captured surface. It describes a separate conversion from point-to-pixel scaling
- Keep display time in its Mach host timebase for ordering. Project to wall time through one captured anchor when a timestamp needs a calendar date

## [05]-[PERSISTENT_CHANGES]

Changes to the login session or to another app can stay after a crash, and no handler runs after `SIGKILL`:

| [INDEX] | [CHANGE]                                                               | [AFTER_ITS_PROCESS_DIES]                   |
| :-----: | :--------------------------------------------------------------------- | :----------------------------------------- |
|  [01]   | Key mapping (`kIOHIDUserKeyUsageMapKey`)                               | Stays until restart or its keyboard leaves |
|  [02]   | Attribute set on another app or its window (`AXEnhancedUserInterface`) | Stays until that app changes it or quits   |
|  [03]   | Pasteboard contents, `launchctl` jobs, defaults of another domain      | Stays                                      |
|  [04]   | Event tap, power assertion, windows of the process                     | Ends                                       |

- Write the former value and the value about to replace it to one file per user before the change, and delete it once undone
- Undo from that file at launch before any new change, as the system then answers the process's own value in place of the person's
- Undo at launch only what still reads as written, as the person can have changed it since
- State that locks a person out goes to a child in its own session (`setsid`) that undoes it once its pipe closes, which every kind of exit does
- Hold such state for one step under a time limit, as work inside it can wait on an app that hangs

## [06]-[EVENT_TAPS]

Active taps (`CGEventTapOptions.defaultTap`) hold each event of the session until their callback returns, so a slow callback freezes input in every app:
- Use `.listenOnly` for events a callback never changes, pointer moves among them, and `RegisterEventHotKey` for a fixed shortcut
- Run the tap on a thread with a run loop of its own, over values prepared elsewhere: no lock held across a call, no question to another process
- Text input calls (`NSEvent.charactersIgnoringModifiers`, `TISGetInputSourceProperty`) assert the main queue and end the process in a callback
- Copy layout data on the main thread, again on `kTISNotifySelectedKeyboardInputSourceChanged`, and translate key codes from that copy
- Measure holds in the callback and disable a slow tap through `tapEnable(tap:enable:)`, as macOS steps in only after seconds of held input
- Enable it again after a pause that grows, as enabling at every `tapDisabledByTimeout` repeats the freeze for as long as its cause lasts
- Read `tapIsEnabled(tap:)` on a timer, as a tap can go off with no event to its callback

## [07]-[CALLS_INTO_OTHER_PROCESSES]

Accessibility reads, Apple events, `SecItemCopyMatching`, and window lists block their thread until another process answers:
- Run them on a dispatch queue through `withTaskExecutorPreference`, as one hung app per pool thread stops every task of the process
- `AXUIElementSetMessagingTimeout` holds for one element object, equal ones excluded, and for the whole process on `AXUIElementCreateSystemWide()`
- `.cannotComplete` from `AXUIElementPerformAction` is no failure by itself, as an app opening a dialog answers once it closes
- Read state after a change, as `NSRunningApplication.unhide()` can answer `false`, and writing `AXManualAccessibility` an error, though each worked
- `NSWorkspace.runningApplications` omits an app until it checks in, while `NSRunningApplication(processIdentifier:)` finds one still launching
