---
name: coding
description: "Use when writing or reviewing code that runs inside an Adobe application, covering UXP plugins, ExtendScript, Acrobat JavaScript, and host boundaries"
---

# [ADOBE_CODING]

Adobe applications run plugin and script source in UXP, ExtendScript, or Acrobat JavaScript.

Ranges and enumerations come from each host object model, localized names from running hosts, extents from measured items, unit ratios from their standard, created file names from their target, and every other value from callers.

[REFERENCES]:
- [01]-[INDESIGN](references/indesign.md): InDesign synchronous DOM, specifiers, undo steps, geometry, export, GREP, fonts, and preflight
- [02]-[PHOTOSHOP](references/photoshop.md): Photoshop modal scopes, Action Manager descriptors, DOM quirks, notifications, and export
- [03]-[PREMIERE](references/premiere.md): Premiere Pro action transactions, events, projects, export, and Media Encoder
- [04]-[AFTEREFFECTS](references/aftereffects.md): After Effects UXP DOM, 1-based collections, undo groups, dialog suppression, and frame export
- [05]-[ILLUSTRATOR](references/illustrator.md): Illustrator UXP gating, DOM identity, capture, ExtendScript object model, and error codes
- [06]-[EXTENDSCRIPT](references/extendscript.md): ES5 compilation pipeline, ES5 polyfills, AST rewrites, and Apple event reply envelopes
- [07]-[ACROBAT](references/acrobat.md): Acrobat SpiderMonkey 24 runtime, CARO Apple events, and dialog-suppression membranes

## [01]-[HOSTS]

Each host embeds one primary scripting runtime, and unlinked commands execute source without a loaded plugin:

| [INDEX] | [HOST]        | [RUNTIME]                       | [MODULE]       | [UNLINKED_SOURCE]                   |
| :-----: | :------------ | :------------------------------ | :------------- | :---------------------------------- |
|  [01]   | InDesign      | UXP                             | `indesign`     | `do script` in `uxpscript`          |
|  [02]   | Photoshop     | UXP                             | `photoshop`    | `do javascript`, ExtendScript alone |
|  [03]   | Premiere Pro  | UXP                             | `premierepro`  | None                                |
|  [04]   | Media Encoder | UXP                             | `mediaencoder` | None                                |
|  [05]   | After Effects | UXP                             | `aftereffects` | `DoScript`, ExtendScript alone      |
|  [06]   | Illustrator   | UXP under `EnableThirdPartyUXP` | `illustrator`  | `do javascript`, ExtendScript alone |
|  [07]   | Acrobat       | SpiderMonkey 24                 | None           | `CARO` `do script`                  |

## [02]-[RUNTIMES]

Source files separate by runtime suffix to enforce compiler library sets and bundle boundaries:

| [INDEX] | [SUFFIX]      | [RUNTIME]             | [TARGET_AND_LIB]                                       | [BOUNDARIES]                       |
| :-----: | :------------ | :-------------------- | :----------------------------------------------------- | :--------------------------------- |
|  [01]   | `*.node.ts`   | Node tooling          | `types: ["node"]`, Effect, `node:*`                    | Node APIs, bridges, compiler tools |
|  [02]   | `*.shared.ts` | Shared contracts      | `lib: ["es2023"]` (`"dom"` for `URL`), `types: []`     | Pure Effect/Schema, no host DOM    |
|  [03]   | `*.ts`        | UXP host              | `chrome118`, `es2023`, `es2024.*` (-`promise`), `dom`  | CJS bundle, `adobe:*`, no `node:*` |
|  [04]   | `*.es5.ts`    | ExtendScript, Acrobat | `lib: ["es5"]`, IIFE, swc `ie: "6"` or `firefox: "24"` | No Effect, ES5 polyfills, rewrites |

Node tooling (`*.node.ts`) runtime boundaries:
- `typescript/sync` runs build-time declaration extraction under `with { type: 'macro' }`, while `typescript/async` serves live checking
- `node:module` `SourceMap.findEntry` maps lowered ExtendScript and Acrobat thrown lines back to caller source lines
- `UserDirectories` (`effect/persistence`) resolves tool config/cache/state via XDG variables, distinct from fixed Adobe host paths

UXP runs each plugin and script in one `chrome118` V8 context inside an Adobe host. `require` resolves only the running host DOM module, `uxp.host.name` names that host, and cross-host code takes host operations as arguments.

UXP context lifetime:

| [INDEX] | [CONTEXT] | [LIFETIME]   | [PERMISSIONS]                  | [HOLDS]                                                     |
| :-----: | :-------- | :----------- | :----------------------------- | :---------------------------------------------------------- |
|  [01]   | Plugin    | Host session | Manifest `requiredPermissions` | Listeners, sockets, timers, `localStorage`, `secureStorage` |
|  [02]   | Script    | One run      | Fixed by host                  | Run-local values, `sessionStorage` ending with run          |

UXP runtime exclusions and host differences:
- CJS bundles set `codeSplitting: false`, `minify: { mangle: false }`, and strip `adobe:` prefixes through output `paths`
- `chrome118` supports `Object.groupBy` and regex flag `v`, omitting `Promise.withResolvers`, `Set` algebra methods, `Array.fromAsync`, and `using`
- Absent APIs: `node:*`, `Buffer`, `MessageChannel`, `Worker`, `structuredClone`, `Error.isError` (`Predicate.isError`), `Temporal` (`DateTime`)
- Iterator helpers (`Iterator.zip`, `Iterator.concat`, `.map`, `.toArray`) are absent; use `Array` operations
- `RegExp.escape`, `Map.getOrInsert`, `Map.getOrInsertComputed`, `Math.sumPrecise`, and `Promise.try` are absent
- `Uint8Array.{fromBase64,toBase64,fromHex,toHex}` are absent; use `Base64` and `Hex` from `effect/encoding`
- `URL.canParse` requires `core-js/modules/web.url.can-parse.js`; `TextEncoder` and `TextDecoder` inject from `@exodus/bytes/encoding-lite.js`
- `process.hrtime.bigint` returns a number; host `Clock` computes monotonic nanoseconds via `performance.now()` and wall time via `currentTimeMillis`
- `fs` holds synchronous reads, `writeFileSync` (call on default import), and `lstatSync`, omitting `existsSync`, `mkdirSync`, `statSync`
- `fs.lstatSync` throws raw numeric `-2` for missing paths while `fs.readFileSync` throws `{ code: -2 }`
- `path` is a function with `resolve` and `basename`; Effect's POSIX `Path` service converts `file:` URLs, escaping `%`, `#`, `?`, and space
- Plugin `main` runs as a classic script without `<script type="module">` or top-level `await`; dependencies using top-level `await` WebAssembly fail
- Work outlasting a call belongs in a plugin; state a script persists sits in a document, file, or storage entry

## [03]-[ENTRY_POINTS]

Each entry point translates one `Exit` into the form its host expects:

| [INDEX] | [ENTRY]                        | [BEHAVIOR]                                                        |
| :-----: | :----------------------------- | :---------------------------------------------------------------- |
|  [01]   | Plugin `main` module           | One `serve` call building one `ManagedRuntime`                    |
|  [02]   | `entrypoints.setup`            | One call per plugin with `plugin`, `panels`, and `commands`       |
|  [03]   | Panel `create`, `show`, `hide` | Forks work and returns inside default 300 ms host timeout         |
|  [04]   | Command `run`, `cancel`        | Resolves on success, rejects with squashed cause on failure       |
|  [05]   | Script                         | One synchronous run answering once through `uxp.script.setResult` |

Hosts show nothing for a rejected command, and Photoshop logs nothing for it. One `serve` call registers every command and panel on one runtime that logs failures:

```ts
import fs from 'adobe:fs';
import uxp, { entrypoints } from 'adobe:uxp';

const MANIFEST_PATH = 'plugin:/manifest.json';

class PluginIdentity extends Schema.Class<PluginIdentity>('PluginIdentity')({
    id: Schema.NonEmptyString,
    host: Schema.Struct({ app: Schema.NonEmptyString }),
}) {}
const ManifestIdentity = Schema.fromJsonString(PluginIdentity);
const Entrypoints = Schema.declare(
    (value: unknown): value is { readonly setup: (config: Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>) => void } =>
        Predicate.hasProperty(value, 'setup') && Predicate.isFunction(value.setup),
);
const HostElement = Schema.instanceOf(HTMLElement);

class HostRuntime extends Context.Service<HostRuntime, { readonly uxp: typeof uxp; readonly fs: typeof fs }>()('adobe/HostRuntime') {
    static readonly layer = (modules: HostRuntime['Service']) =>
        Layer.mergeAll(
            Effect.map(Clock.Clock, (base) => {
                const nanos = {
                    currentTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()),
                    monotonicTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(performance.now()),
                };
                return {
                    ...nanos,
                    currentTimeMillisUnsafe: base.currentTimeMillisUnsafe.bind(base),
                    currentTimeMillis: base.currentTimeMillis,
                    sleep: base.sleep.bind(base),
                    currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe),
                    monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe),
                };
            }).pipe(Layer.effect(Clock.Clock)),
            Layer.succeed(HostRuntime, modules),
            Layer.succeed(Logger.LogToStderr, true),
            Path.layer,
            Socket.layerWebSocketConstructorGlobal,
        );
}
class PluginManifest extends Context.Service<PluginManifest, PluginIdentity>()('adobe/PluginManifest') {}

type HostEnv = HostRuntime | PluginManifest;
type PanelHandler<S, F> = (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, S | HostEnv>) => void) => Effect.Effect<void, F, Scope.Scope | S | HostEnv>;

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => effect.pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError));

const serve = <S = never, E = never, F = never>({
    layer: pluginLayer,
    commands = {},
    panels = {},
}: {
    readonly layer: Layer.Layer<S, E, HostEnv | Path.Path | Socket.WebSocketConstructor>;
    readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, NoInfer<S> | HostEnv>>;
    readonly panels?: Record.ReadonlyRecord<string, PanelHandler<NoInfer<S>, F>>;
}): void => {
    const hostLayer = HostRuntime.layer({ uxp, fs });
    Effect.gen(function* () {
        const [manifest, hostEntrypoints] = yield* Effect.all([
            Effect.try({
                try: () => fs.readFileSync(MANIFEST_PATH, 'utf-8'),
                catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: MANIFEST_PATH, cause }),
            }).pipe(Effect.flatMap(Schema.decodeEffect(ManifestIdentity))),
            Schema.decodeUnknownEffect(Entrypoints)(entrypoints),
        ]);
        const runtime = pluginLayer.pipe(
            Layer.tapCause(Effect.logError),
            Layer.provideMerge(Layer.succeed(PluginManifest, manifest)),
            Layer.provideMerge(hostLayer),
            ManagedRuntime.make,
        );
        const runPanel = <X>(effect: Effect.Effect<unknown, X, S | HostEnv>): Promise<void> => runtime.runPromise(effect.pipe(logFailure, Effect.asVoid));
        const mountPanel = Effect.fnUntraced(
            function* (panel: PanelHandler<S, F>, element: HTMLElement) {
                const runFork = yield* FiberSet.makeRuntime<S | HostEnv, unknown, never>();
                return yield* panel(element, flow(logFailure, Effect.ignoreCause, runFork, Function.constVoid));
            },
            (effect) => effect.pipe(logFailure, Effect.forkScoped, Effect.asVoid),
        );
        const makePanel = Effect.fnUntraced(function* (panel: PanelHandler<S, F>) {
            const slot = yield* ScopedRef.fromAcquire(Effect.void);
            return {
                show: (root?: unknown): Promise<void> => runPanel(Schema.decodeUnknownEffect(HostElement)(root).pipe(Effect.flatMap((element) => ScopedRef.set(slot, mountPanel(panel, element))))),
                hide: (): Promise<void> => runPanel(ScopedRef.set(slot, Effect.void)),
            };
        });
        const [runningCommands, panelHandlers] = yield* Effect.all([FiberMap.make<string, unknown, F>(), Effect.all(Record.map(panels, makePanel))]).pipe(Scope.provide(runtime.scope));
        const commandHandlers = Record.map(commands, (command, id) => ({
            run: () => runtime.runPromise(FiberMap.run(runningCommands, id, logFailure(command)).pipe(Effect.flatMap(Fiber.join))),
            cancel: () => runtime.runPromise(FiberMap.remove(runningCommands, id)),
        }));
        yield* Effect.sync(() =>
            hostEntrypoints.setup.call(entrypoints, { plugin: { create: () => runtime.runPromise(Effect.void) }, commands: commandHandlers, panels: panelHandlers } satisfies Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>),
        );
    }).pipe(Effect.tapCause(Effect.logError), Effect.provide(hostLayer), Effect.runFork);
};
```

Entry point rules:
- `HostRuntime.layer` provides `uxp`, `fs`, host `Clock`, `Logger.LogToStderr` (`true`), `Path.layer`, and `Socket.layerWebSocketConstructorGlobal`
- `PluginManifest` holds decoded manifest identity; `Layer.tapCause(Effect.logError)` logs `pluginLayer` startup failures during `plugin.create`
- `Layer.provideMerge` preserves host `Clock` inside runtime context, and `NoInfer<S>` lets `layer` drive service requirements for commands and panels
- `FiberMap` interrupts prior runs of one command id on rerun and clears on `cancel`
- `ScopedRef` replaces panel scopes on `show` and closes them on `hide`, interrupting every forked fiber
- Plugin records declare no `destroy` handler; InDesign invokes unload callbacks on its held main thread, where DOM calls or scope releases deadlock
- `entrypoints.setup` runs via `.call(entrypoints, ...)` around merged typings and throws for missing `plugin.create`, undeclared ids, or repeat calls
- `featureFlags.unhandledRejection` emits `unhandledrejection` events; `featureFlags.uncaughtException` emits `error` events for uncaught callbacks
- Hosts can run `main` at startup without showing panels; `main` builds every panel state, and visibility changes fire `uxpcommand` on `document`
- `document.theme` holds `getCurrent` and `onUpdated` in every host; InDesign lacks `--uxp-host-*` variables and `matchMedia`, painting text black
- Controls store typed options as `[label, value]` tuples, reading `Array.get(options, element.selectedIndex)`

## [04]-[MANIFESTS]

One manifest serves one host (`host.app` set to `ID`, `PS`, `premierepro`, `ame`, `aftereffects`, or `AI`), and `host.data.loadEvent: "startup"` loads at host start. Hosts enforce each permission and flag:

| [INDEX] | [KEY]                                   | [GRANTS]                                            | [WITHOUT]                       |
| :-----: | :-------------------------------------- | :-------------------------------------------------- | :------------------------------ |
|  [01]   | `network.domains`                       | Dial and fetch to listed origins or `"all"`         | Dial throws manifest denial     |
|  [02]   | `localFileSystem: "fullAccess"`         | Access outside plugin storage                       | Defaults to plugin storage      |
|  [03]   | `allowCodeGenerationFromStrings`        | `eval`, `new Function`, inline handlers             | InDesign runs `new Function`    |
|  [04]   | `featureFlags.unhandledRejection`       | `unhandledrejection` events                         | Rejection logged, caller untold |
|  [05]   | `launchProcess`                         | `shell.openPath`, `shell.openExternal`              | Calls throw manifest denial     |
|  [06]   | `clipboard: "read"` or `"readAndWrite"` | System clipboard reads, or reads and writes         | No clipboard access             |
|  [07]   | `ipc.enablePluginCommunication`         | Calls to installed plugins via `pluginManager`      | Defaults to `false`             |
|  [08]   | `webview` `allow: "yes"` with `domains` | Modal dialog WebViews for listed origins or `"all"` | No WebView                      |
|  [09]   | `enableUserInfo`                        | `userInfo.userId()` returns Adobe account GUID      | No user GUID                    |
|  [10]   | `enableAddon`                           | Native `.uxpaddon` loads (`manifestVersion: 6`)     | No addon load                   |
|  [11]   | `featureFlags.enableAlerts`             | `alert`, `prompt`, and `confirm` dialogs            | No dialogs                      |

- Entrypoint rows require `type` (`panel`/`command`), `id`, and `label` (`string` or `{ default }`), with optional `description` and `hostUIContext`
- Illustrator alone rejects manifests declaring empty `entrypoints`; other hosts accept `main` without entrypoints
- Icon rows specify base `path` and `scale`; hosts resolve `<base>@<scale>x.<ext>` with 23 px `toolbar` and 24 px `pluginList` PNGs at 1x and 2x
- Theme icons declare one row per tone with `medium` in dark themes; InDesign ignores inherited `<svg>` fills, requiring `fill` per element
- `plugin-temp:` accesses `getTemporaryFolder()` under every permission level; `plugin:` is read-only; temporary files delete via `entry.delete()`
- Storage entries expose `url` (`string | URL`, decoded by `isEntry: true`) for UXP reads and `nativePath` for host-native writes
- Typings declare `manifest` as `never`; plugins decode `plugin:/manifest.json` through a schema
- `domains` requires a top-level domain or `localhost` (`ws://localhost:<port>`); IP literals are discarded
- `shell.openPath` and `shell.openExternal` open behind a consent dialog with no process arguments or output
- Plugin data sits under `UXP/PluginsStorage/<product>/<major>/External/<pluginId>/PluginData`
- Native `.uxpaddon` libraries load in Photoshop and Premiere Pro alone

## [05]-[TYPINGS_AND_OBJECT_MODELS]

Typings declare host modules by require name, under `adobe:`, or as a type without a module:

| [INDEX] | [MODULES]                            | [PACKAGE]              | [DECLARES]                                                        |
| :-----: | :----------------------------------- | :--------------------- | :---------------------------------------------------------------- |
|  [01]   | `uxp`, `fs`, `os`, `path`, `process` | `@adobe-uxp-types/uxp` | `uxp` by name, each module under `adobe:` from `with-protocol`    |
|  [02]   | `photoshop`                          | `@types/photoshop`     | `photoshop` and `photoshop/dom/*` (`adobe:photoshop` via `paths`) |
|  [03]   | `indesign`                           | `indesign-uxp-types`   | `indesign` by name, `adobe:indesign` from `flat` through `paths`  |
|  [04]   | `premierepro`                        | `@adobe/premierepro`   | Type `premierepro` of module object, no module                    |

Close typing gaps at read boundaries: decode mismatched plain records through `Schema`, validate native host objects holding prototype methods with `Schema.declare` in place of `Schema.Struct` (which copies own keys and strips native receivers), pass module-less types as arguments, decode undeclared globals from `globalThis`, and read enumeration values from the live host module.

`adobe:fs` types bytes as `Buffer` and failure `code` as `string`, where hosts return `ArrayBuffer` and numeric `code`:

```ts
import { readFileSync } from 'adobe:fs';

const NotFound = Schema.Struct({ code: Schema.Literal(-2) });

const readBytes = (path: string) =>
    Effect.try({
        try: () => Option.some(new Uint8Array(readFileSync(path))),
        catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFile', pathOrDescriptor: path, cause }),
    }).pipe(Effect.catchIf(({ cause }) => Schema.is(NotFound)(cause), () => Effect.succeedNone));
```

Object models come from each host's declared source, never live-object reflection or hand lists:

| [INDEX] | [HOST]        | [SOURCE]                                                                                           |
| :-----: | :------------ | :------------------------------------------------------------------------------------------------- |
|  [01]   | InDesign      | `indesign-uxp-types`                                                                               |
|  [02]   | Photoshop     | `@types/photoshop`                                                                                 |
|  [03]   | Premiere Pro  | `@adobe/premierepro`, installed `ScriptingAPIManifest.json` as cross-check                         |
|  [04]   | Media Encoder | Installed `ScriptingAPIManifest.json`, AdobeDocs `uxp-media-encoder`                               |
|  [05]   | After Effects | AdobeDocs `uxp-after-effects` (omits enumerations)                                                 |
|  [06]   | Illustrator   | Newest `Illustrator*/omv.xml` under `/Library/Application Support/Adobe/Scripting Dictionaries CC` |
|  [07]   | Acrobat       | AdobeDocs `acrobat-pdfl-sdk` `jsapiref`, `acrohelp` parameter help                                 |

- `OSACopyScriptingDefinitionFromURL` opens apps with dynamic dictionaries (InDesign, Illustrator) and can emit XInclude references
- InDesign `show`, `reveal in system`, and `reveal in Bridge`, Acrobat `bring to front`, and Premiere Pro `editoriginal` activate their host

## [06]-[HOST_ERRORS]

Hosts throw localized `Error` values and return selected failures as values. `HostError` models failures outside `PlatformError` and `HttpClientError` with refused step as `subject`, host value as `cause`, `ErrorReporter.severity` set to `Warn` for `Unavailable` and `Info` otherwise, and one reason per caller response:

| [INDEX] | [REASON]      | [HOST_OUTCOME]                                                     |
| :-----: | :------------ | :----------------------------------------------------------------- |
|  [01]   | `Refused`     | Call refused or failure returned as a value                        |
|  [02]   | `Unavailable` | Host or bridge serves no call (modal scope held, no linked plugin) |
|  [03]   | `Cancelled`   | User cancelled progress window                                     |
|  [04]   | `Thrown`      | Evaluated source threw, `line` holding body line from stack frame  |

`HostError.refused(subject)` returns a call's `catch` handler, `HostError.of(reason, subject)` constructs tagged outcomes, and `HostError.thrown(subject, line)` records evaluated throws:

```ts
class HostError extends Schema.TaggedError<HostError, { readonly brand: unique symbol }>()('HostError', {
    reason: Schema.TaggedUnion({
        Refused: {},
        Unavailable: {},
        Cancelled: {},
        Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) },
    }),
    subject: Schema.String,
    number: Schema.OptionFromOptionalKey(Schema.Int),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly #hasNumber = Schema.is(Schema.Struct({ number: Schema.Int }));
    static readonly #hasMessage = Schema.is(Schema.Struct({ message: Schema.String.check(Schema.makeFilter(String.hasNonWhitespace)) }));
    static readonly of = (reason: HostError['reason'], subject: string) => (cause?: unknown) => {
        const number = HostError.#hasNumber(cause) ? Option.some(cause.number) : Option.none();
        const detail = HostError.fields.reason.matchOrElse(
            reason,
            { Thrown: ({ line }) => Option.match(line, { onNone: () => subject, onSome: (lineNumber) => `line ${lineNumber}: ${subject}` }) },
            ({ _tag }) => {
                const heading = `${subject} ${String.toLowerCase(_tag)}`;
                const text = !Predicate.isError(cause) && HostError.#hasMessage(cause) ? cause.message : Formatter.format(cause);
                return cause === undefined ? heading : `${heading}: ${text}`;
            },
        );
        return HostError.make({
            reason,
            subject,
            number,
            ...(cause === undefined ? {} : { cause }),
            message: Option.match(number, { onNone: () => detail, onSome: (code) => `${detail} (error ${code})` }),
        });
    };
    static readonly refused = (subject: string) => HostError.of({ _tag: 'Refused' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => HostError.of({ _tag: 'Thrown', line }, subject);
    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
}
```

Independent property writes accumulate every refusal into one cause:

```ts
const isPlainRecord = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => {
    const prototype: unknown = Predicate.isObject(value) && !Array.isArray(value) ? Object.getPrototypeOf(value) : false;
    return prototype === Object.prototype || prototype === null;
};

const writeFields = (target: object, values: Record.ReadonlyRecord<string, unknown>): Effect.Effect<readonly string[], HostError> =>
    Effect.validate(
        Record.toEntries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = HostError.refused(field);
            const inner: unknown = isPlainRecord(value) && Predicate.hasProperty(target, field) ? yield* Effect.try({ try: () => Reflect.get(target, field), catch: refused }) : undefined;
            return yield* isPlainRecord(value) && Predicate.isObject(inner)
                ? Effect.map(writeFields(inner, value), Array.map((name) => `${field}.${name}`))
                : Effect.try({ try: () => Object.assign(target, { [field]: value }), catch: refused }).pipe(Effect.as([field]));
        }, Effect.sandbox),
    ).pipe(Effect.map(Array.flatten), Effect.catch((causes) => Effect.failCause(Cause.fromReasons(causes.flatMap(Struct.get('reasons'))))));
```

- `Object.assign` throws on every refused write, where `Reflect.set` returns `false` for getter-only fields and `true` for absent keys
- `isPlainRecord` assigns DOM objects, arrays, and enumerators directly while recursing plain nested records into host preference objects
- Evaluated source ends with `//# sourceURL=<name>` and installs a scoped `Error.prepareStackTrace` before compilation
- Scope bindings enter via `new Function('{ <keys> }', 'return eval(arguments[1])')`; lowered bodies pass `sourceMaps: true` for `SourceMap.findEntry`

## [07]-[SCOPES_AND_UNDO]

Host state outlasting a call (listener, preference outside undo, temporary file, socket) pairs acquisition and release in one `Scope`:

```ts
const listen = (target: EventTarget, type: string, fork: (work: Effect.Effect<void, HostError>) => void, work: Effect.Effect<void, HostError>) => {
    const handler = (): void => {
        fork(work);
    };
    return Effect.acquireRelease(
        Effect.sync(() => target.addEventListener(type, handler)),
        () => Effect.sync(() => target.removeEventListener(type, handler)),
    );
};

const restore = (target: object, saved: Record.ReadonlyRecord<string, unknown>) =>
    Effect.validate(Record.toEntries(saved), ([key, value]) => Effect.try({ try: () => Object.assign(target, { [key]: value }), catch: HostError.refused(`restore of ${key}`) }), { discard: true }).pipe(Effect.orDie);

const preserve = <T extends object>(target: T, replacements: Partial<T>, held: readonly string[] = Struct.keys(replacements)) => {
    const refused = HostError.refused(`preferences ${held.join(', ')}`);
    return Effect.acquireRelease(
        Effect.try({ try: () => Record.fromIterableWith(held, (key): readonly [string, unknown] => [key, Reflect.get(target, key)]), catch: refused }),
        (saved) => restore(target, saved),
    ).pipe(Effect.tap(Effect.try({ try: () => Object.assign(target, replacements), catch: refused })));
};
```

`preserve` reads every `held` key via `Reflect.get` (reaching prototype accessors `Struct.pick` skips) before writing `replacements`, and `restore` accumulates refusals with `Effect.orDie` for infallible finalizers.

Each host groups mutations into one undo step through one call:

| [INDEX] | [HOST]        | [CALL]                                            | [BODY]                  | [UNDO_STEP]                     |
| :-----: | :------------ | :------------------------------------------------ | :---------------------- | :------------------------------ |
|  [01]   | InDesign      | `app.doScript` under `UndoModes.ENTIRE_SCRIPT`    | Synchronous function    | One step named by argument      |
|  [02]   | Photoshop     | `core.executeAsModal` with `suspendHistory`       | Async function, awaited | One state per open document     |
|  [03]   | Premiere Pro  | `project.lockedAccess`, then `executeTransaction` | Synchronous callbacks   | One entry named by transaction  |
|  [04]   | Illustrator   | One `do javascript` call                          | Synchronous source      | One step per call               |
|  [05]   | After Effects | `app.beginUndoGroup(label)`, `app.endUndoGroup()` | Synchronous calls       | One step per group, no rollback |

- Network, file, and decode work completes before an undo step opens and enters as plain data
- Awaited work scheduled inside a synchronous body runs after its step closes, where rejections roll back no edits
- Reads needing no undo step run outside these calls where their host permits
