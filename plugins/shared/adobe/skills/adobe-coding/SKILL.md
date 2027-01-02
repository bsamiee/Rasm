---
name: adobe-coding
description: "Use when writing or reviewing code that runs inside an Adobe application, covering UXP plugins, ExtendScript, Acrobat JavaScript, and host boundaries"
---

# [ADOBE_CODING]

Adobe applications run plugin and script source in UXP, ExtendScript, or Acrobat JavaScript.

Ranges and enumerations come from each host object model, localized names from running hosts, extents from measured items, unit ratios from their standard, created file names from their target, and every other value from callers.

[REFERENCES]:
- [01]-[INDESIGN](references/indesign.md): InDesign synchronous DOM, specifiers, undo steps, geometry, export, GREP, fonts, and preflight
- [02]-[PHOTOSHOP](references/photoshop.md): Photoshop modal scopes, Action Manager descriptors, DOM, notifications, and export
- [03]-[PREMIERE](references/premiere.md): Premiere Pro action transactions, events, projects, export, and Media Encoder
- [04]-[AFTEREFFECTS](references/aftereffects.md): After Effects UXP DOM, 1-based collections, undo groups, dialog suppression, and frame export
- [05]-[ILLUSTRATOR](references/illustrator.md): Illustrator UXP loading, DOM identity, capture, ExtendScript object model, and error codes
- [06]-[EXTENDSCRIPT](references/extendscript.md): ES3 compilation pipeline, ES5 polyfills, AST rewrites, and Apple event replies
- [07]-[ACROBAT](references/acrobat.md): Acrobat SpiderMonkey 24 runtime, CARO Apple events, and dialog-suppression membranes

## [01]-[HOSTS]

Each host embeds one primary scripting runtime, and Apple event commands run source with no plugin loaded:

| [INDEX] | [HOST]        | [RUNTIME]                       | [MODULE]       | [APPLE_EVENT]                       |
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

| [INDEX] | [SUFFIX]    | [RUNTIME]             | [TARGET_AND_LIB]                                       | [BOUNDARIES]                       |
| :-----: | :---------- | :-------------------- | :----------------------------------------------------- | :--------------------------------- |
|  [01]   | `*.node.ts` | Node tooling          | `types: ["node"]`, Effect, `node:*`                    | Node APIs, bridges, compiler tools |
|  [02]   | `*.ts`      | UXP host              | `chrome118`, `es2023`, `es2024.*` (-`promise`), `dom`  | CJS bundle, `adobe:*`, no `node:*` |
|  [03]   | `*.es5.ts`  | ExtendScript, Acrobat | `lib: ["es5"]`, IIFE, swc `ie: "6"` or `firefox: "24"` | No Effect, ES5 polyfills, rewrites |

Node tooling:
- `typescript/sync` extracts declarations at build time under `with { type: 'macro' }`, and `typescript/async` serves live checking
- `UserDirectories` (`effect/persistence`) resolves a tool's own config, cache, and state folders

UXP runs each plugin and script in one `chrome118` V8 context inside an Adobe host. `require` resolves only the running host DOM module, `uxp.host.name` names that host, and cross-host code takes host operations as arguments.

UXP context lifetime:

| [INDEX] | [CONTEXT] | [LIFETIME]   | [PERMISSIONS]                  | [HOLDS]                                                     |
| :-----: | :-------- | :----------- | :----------------------------- | :---------------------------------------------------------- |
|  [01]   | Plugin    | Host session | Manifest `requiredPermissions` | Listeners, sockets, timers, `localStorage`, `secureStorage` |
|  [02]   | Script    | One run      | Fixed by host                  | Run-local values, `sessionStorage` ending with run          |

UXP runtime differences:
- CJS bundles set `codeSplitting: false`, `minify: { mangle: false }`, and strip `adobe:` prefixes through output `paths`
- `chrome118` holds `Object.groupBy` and regex flag `v`, and lacks `using`, iterator helpers, `Promise.withResolvers`, `Promise.try`, and `Set` algebra methods. `@rasm/uxp/host` adds all but `using`
- Hosts withhold `node:*`, `Buffer`, `MessageChannel`, `Worker`, and `structuredClone`
- `effect` supplies `Array` for iterator helpers, `DateTime` for `Temporal`, `Predicate.isError`, and `Base64` and `Hex` (`effect/encoding`)
- `URL.canParse` requires `core-js/modules/web.url.can-parse.js`; `TextEncoder` and `TextDecoder` inject from `@exodus/bytes/encoding-lite.js`, or from `encoding.js` for Shift JIS, Big5 and GB18030
- `process.hrtime.bigint` returns a number, and nanosecond reads of Effect's default `Clock` throw on it
- `fs` holds synchronous reads, `writeFileSync` (call on default import), and `lstatSync`, omitting `existsSync`, `mkdirSync`, `statSync`
- `fs.lstatSync` throws raw numeric `-2` for missing paths while `fs.readFileSync` throws `{ code: -2 }`
- `fs` reports libuv error numbers, which differ on Windows (missing path `-4058`)
- Styles take named, hex, `rgb`, `rgba`, `hsl`, and `hsla` colors
- `path` is a function with `resolve` and `basename`; Effect's POSIX `Path` service converts `file:` URLs, escaping `%`, `#`, `?`, and space
- Plugin `main` runs as a classic script, where top-level `await` fails, WebAssembly dependencies loading through it included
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
import { entrypoints } from 'adobe:uxp';

const hostLayer = Layer.mergeAll(
    Layer.effect(
        Clock.Clock,
        Effect.map(Clock.Clock, (base): Clock.Clock => {
            const nanos = {
                currentTimeNanosUnsafe: () => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()),
                monotonicTimeNanosUnsafe: () => Duration.toNanosUnsafe(performance.now()),
            };
            return Object.assign(Object.create(base), nanos, {
                currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe),
                monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe),
            });
        }),
    ),
    Layer.succeed(Logger.LogToStderr, true),
    Path.layer,
    Socket.layerWebSocketConstructorGlobal,
);

interface Panel<F, R> {
    readonly show: (root: HTMLElement) => Effect.Effect<void, F, R | Scope.Scope>;
    readonly menu?: readonly { readonly id: string; readonly label: string; readonly run: Effect.Effect<void, F, R> }[];
}

const serve = <S = never, E = never, F = never>(
    layer: Layer.Layer<S, E, Path.Path | Socket.WebSocketConstructor>,
    {
        commands = {},
        panels = {},
    }: {
        readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, NoInfer<S>>>;
        readonly panels?: Record.ReadonlyRecord<string, Panel<F, NoInfer<S>>>;
    },
): void => {
    const runtime = layer.pipe(Layer.tapCause(Effect.logError), Layer.provideMerge(hostLayer), ManagedRuntime.make);
    const running = FiberMap.make<string, void, F | Schema.SchemaError>().pipe(Scope.provide(runtime.scope), Effect.runSync);
    const start = (id: string, work: Effect.Effect<void, F | Schema.SchemaError, S>) =>
        Effect.andThen(
            FiberMap.remove(running, id),
            FiberMap.run(running, id, Effect.tapCauseIf(work, Predicate.not(Cause.hasInterruptsOnly), Effect.logError), { startImmediately: false }),
        );
    const run = (id: string, work: Effect.Effect<void, F, S>) => runtime.runPromise(Effect.flatMap(start(id, work), Fiber.join));
    const stop = (id: string) => () => runtime.runPromise(FiberMap.remove(running, id));
    Reflect.apply(entrypoints.setup, entrypoints, [
        {
            plugin: { create: () => runtime.runPromise(Effect.void) },
            commands: Record.map(commands, (command, id) => ({ run: () => run(id, command), cancel: stop(id) })),
            panels: Record.map(panels, ({ show, menu = [] }, id) => {
                const decodeRoot = Schema.decodeUnknownEffect(Schema.instanceOf(HTMLElement));
                const mount = flow(decodeRoot, Effect.flatMap(show), Effect.andThen(Effect.never), Effect.scoped);
                return {
                    show: (root?: unknown) => runtime.runPromise(Effect.asVoid(start(id, mount(root)))),
                    hide: stop(id),
                    menuItems: menu.map(({ run: _, ...item }) => item),
                    invokeMenu: (chosen: string) =>
                        Option.match(Array.findFirst(menu, (item) => item.id === chosen), {
                            onNone: () => Promise.resolve(),
                            onSome: (item) => run(`${id}/${chosen}`, item.run),
                        }),
                };
            }),
        } satisfies Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>,
    ]);
};
```

Entry point rules:
- `plugin.create` builds `layer` over `hostLayer`, and `Layer.tapCause` logs its startup failure
- `Layer.provideMerge` keeps `hostLayer` in runtime context, so commands and panels read its `Clock` and log to stderr
- `NoInfer<S>` makes `layer` the source of every service commands and panels require
- `FiberMap.remove` awaits finalizers of an id's prior run before its rerun or next `show` starts
- `startImmediately: false` registers a fiber before its first step, so a cancel during that step ends it
- `menuItems` fills a panel's flyout menu, and `invokeMenu` receives the id of the item chosen
- Panel bodies fork listener work through `FiberSet.makeRuntime`, and `hide` closes their scope, interrupting every forked fiber
- Plugin records declare no `destroy` handler; InDesign invokes unload callbacks on its held main thread, where DOM calls or scope releases deadlock
- `Reflect.apply` passes `entrypoints.setup` its receiver, as typings merge its argument with `getCommand` and `getPanel`
- `entrypoints.setup` throws for missing `plugin.create`, undeclared ids, or repeat calls
- Hosts can run `main` at startup with no panel shown; `main` builds every panel state, and visibility changes fire `uxpcommand` on `document`
- `document.theme` holds `getCurrent` and `onUpdated` in every host; InDesign lacks `--uxp-host-*` variables and `matchMedia`, painting text black
- Controls store typed options as `[label, value]` tuples, reading `Array.get(options, element.selectedIndex)`

## [04]-[MANIFESTS]

One manifest serves one host (`host.app` set to `ID`, `PS`, `premierepro`, `ame`, `aftereffects`, or `AI`), and `host.data.loadEvent` runs `main` at host start (`"startup"`) or first use (`"use"`). Hosts enforce each permission and flag:

| [INDEX] | [KEY]                                   | [GRANTS]                                                  | [WITHOUT]                       |
| :-----: | :-------------------------------------- | :-------------------------------------------------------- | :------------------------------ |
|  [01]   | `network.domains`                       | Dial and fetch to listed origins or `"all"`               | Dial throws manifest denial     |
|  [02]   | `localFileSystem: "fullAccess"`         | Access outside plugin storage                             | Plugin storage alone            |
|  [03]   | `allowCodeGenerationFromStrings`        | `eval`, `new Function`, inline handlers                   | InDesign runs `new Function`    |
|  [04]   | `featureFlags.unhandledRejection`       | `unhandledrejection` events                               | Rejection logged, caller untold |
|  [05]   | `featureFlags.uncaughtException`        | `error` events for uncaught callbacks                     | No event                        |
|  [06]   | `launchProcess`                         | `shell.openPath`, `shell.openExternal`                    | Calls throw manifest denial     |
|  [07]   | `clipboard: "read"` or `"readAndWrite"` | System clipboard reads, or reads and writes               | No clipboard access             |
|  [08]   | `ipc.enablePluginCommunication`         | Calls to installed plugins via `pluginManager`            | No calls                        |
|  [09]   | `webview` `allow: "yes"` with `domains` | Modal dialog WebViews for listed origins or `"all"`       | No WebView                      |
|  [10]   | `enableUserInfo`                        | `userInfo.userId()` returns Adobe account GUID            | No user GUID                    |
|  [11]   | `enableAddon`                           | `.uxpaddon` in Photoshop, Premiere (`manifestVersion: 6`) | No addon load                   |
|  [12]   | `featureFlags.enableAlerts`             | `alert`, `prompt`, and `confirm` dialogs                  | No dialogs                      |

- Entrypoint rows require `type` (`panel`/`command`), `id`, and `label` (`string` or `{ default }`), with optional `description` and `hostUIContext`
- Illustrator alone rejects manifests declaring empty `entrypoints`; other hosts accept `main` without entrypoints
- Icon rows specify base `path` and `scale`; hosts resolve `<base>@<scale>x.<ext>` with 23 px `toolbar` and 24 px `pluginList` PNGs at 1x and 2x
- Theme icons declare one row per tone with `medium` in dark themes; InDesign ignores inherited `<svg>` fills, requiring `fill` per element
- `plugin-temp:` accesses `getTemporaryFolder()` under every permission level; `plugin:` is read-only; temporary files delete via `entry.delete()`
- Storage entries expose `url` (`string | URL`, decoded by `isEntry: true`) for UXP reads and `nativePath` for host-native writes
- Plugins read their own identity by decoding `plugin:/manifest.json` through a schema
- `domains` requires a top-level domain or `localhost` (`ws://localhost:<port>`); IP literals are discarded
- `shell.openPath` and `shell.openExternal` open behind a consent dialog with no process arguments or output
- Plugin data sits under `UXP/PluginsStorage/<product>/<major>/External/<pluginId>/PluginData`

## [05]-[TYPINGS_AND_OBJECT_MODELS]

Typings declare host modules by require name, under `adobe:` from an entry in tsconfig `types`, or as a type without a module, `protocol` naming the package's `./protocol` export:

| [INDEX] | [MODULES]                            | [PACKAGE]              | [DECLARES]                                                           |
| :-----: | :----------------------------------- | :--------------------- | :------------------------------------------------------------------- |
|  [01]   | `uxp`, `fs`, `os`, `path`, `process` | `@adobe-uxp-types/uxp` | `uxp` by name, each module under `adobe:` from `with-protocol`       |
|  [02]   | `photoshop`                          | `@types/photoshop`     | `photoshop` and `photoshop/dom/*`, `adobe:photoshop` from `protocol` |
|  [03]   | `indesign`                           | `indesign-uxp-types`   | `indesign` by name, `adobe:indesign` from `flat` through `protocol`  |
|  [04]   | `premierepro`                        | `@adobe/premierepro`   | Type `premierepro` of module object, no module                       |

Typing gaps close at read boundaries:
- Plain records the typings misstate decode through `Schema.Struct`
- Native host objects validate through `Schema.declare`, as `Schema.Struct` copies own keys and strips native receivers
- Module-less types enter as arguments, undeclared globals decode from `globalThis`, and enumeration values come from the live host module

`adobe:fs` types bytes as `Buffer` and failure `code` as `string`, where hosts return `ArrayBuffer` and numeric `code`:

```ts
import { readFileSync } from 'adobe:fs';

const isNotFound = Schema.is(Schema.Struct({ code: Schema.Literal(-2) }));

const readBytes = (path: string) =>
    Effect.try({
        try: () => new Uint8Array(readFileSync(path)),
        catch: (cause) =>
            PlatformError.systemError({
                _tag: isNotFound(cause) ? 'NotFound' : 'Unknown',
                module: 'FileSystem',
                method: 'readFile',
                pathOrDescriptor: path,
                cause,
            }),
    }).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );
```

Object models come from each host's declared source:

| [INDEX] | [HOST]        | [SOURCE]                                                                                           |
| :-----: | :------------ | :------------------------------------------------------------------------------------------------- |
|  [01]   | InDesign      | `indesign-uxp-types`                                                                               |
|  [02]   | Photoshop     | `@types/photoshop`                                                                                 |
|  [03]   | Premiere Pro  | `@adobe/premierepro`, installed `ScriptingAPIManifest.json` as cross-check                         |
|  [04]   | Media Encoder | Installed `ScriptingAPIManifest.json`, AdobeDocs `uxp-media-encoder`                               |
|  [05]   | After Effects | AdobeDocs `uxp-after-effects` (omits enumerations)                                                 |
|  [06]   | Illustrator   | Newest `Illustrator*/omv.xml` under `/Library/Application Support/Adobe/Scripting Dictionaries CC` |
|  [07]   | Acrobat       | AdobeDocs `acrobat-pdfl-sdk` `jsapiref`, `acrohelp` parameter help                                 |

- `types-for-adobe` `shared/` declares core JavaScript and ScriptUI, which Illustrator's `omv.xml` omits
- `OSACopyScriptingDefinitionFromURL` opens apps with dynamic dictionaries (InDesign, Illustrator) and can emit XInclude references
- InDesign `show`, `reveal in system`, and `reveal in Bridge`, Acrobat `bring to front`, and Premiere Pro `editoriginal` activate their host

## [06]-[HOST_ERRORS]

Hosts throw localized `Error` values and return selected failures as values. `HostError` holds failures outside `PlatformError` and `HttpClientError`: `subject` names the refused step, `cause` keeps the host value, and one reason stands for each caller response:

| [INDEX] | [REASON]      | [HOST_OUTCOME]                                                     |
| :-----: | :------------ | :----------------------------------------------------------------- |
|  [01]   | `Refused`     | Call refused or failure returned as a value                        |
|  [02]   | `Unavailable` | Host or bridge serves no call (modal scope held, no plugin loaded) |
|  [03]   | `Cancelled`   | User cancelled progress window                                     |
|  [04]   | `Thrown`      | Evaluated source threw, `line` holding body line from stack frame  |

`HostError.refused(subject)` is a call's `catch` handler, and `message` derives from fields, as loggers print `cause` beneath it:

```ts
class HostError extends Schema.TaggedError<HostError, { readonly brand: unique symbol }>()('HostError', {
    reason: Schema.TaggedUnion({ Refused: {}, Unavailable: {}, Cancelled: {}, Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) } }),
    subject: Schema.String,
    number: Schema.OptionFromOptionalKey(Schema.Int),
    cause: Schema.optionalKey(Schema.Defect()),
}) {
    static readonly #numbered = Schema.decodeUnknownOption(Schema.Struct({ number: Schema.Int }));
    static readonly of = (reason: HostError['reason'], subject: string) => (cause?: unknown) =>
        HostError.make({ reason, subject, number: Option.map(HostError.#numbered(cause), Struct.get('number')), ...(cause === undefined ? {} : { cause }) });
    static readonly refused = (subject: string) => HostError.of({ _tag: 'Refused' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => HostError.of({ _tag: 'Thrown', line }, subject);
    override get message(): string {
        const line = this.reason._tag === 'Thrown' ? this.reason.line : Option.none();
        const codes = Record.toEntries(Record.getSomes({ line, error: this.number }));
        return [`${this.subject}: ${String.noCase(this.reason._tag)}`, ...codes.map(([name, code]) => `${name} ${code}`)].join(', ');
    }
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
    }
}
```

Independent property writes accumulate every refusal into one cause:

```ts
const isPlainRecord = (value: unknown): value is object =>
    Predicate.isObject(value) && [Object.prototype, null].includes(Object.getPrototypeOf(value));

const writeFields = (target: object, values: object): Effect.Effect<readonly string[], HostError> =>
    Effect.validate(
        Object.entries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = HostError.refused(field);
            const inner = isPlainRecord(value) ? yield* Effect.try({ try: (): unknown => Reflect.get(target, field), catch: refused }) : undefined;
            return isPlainRecord(value) && Predicate.isObject(inner)
                ? Array.map(yield* writeFields(inner, value), (name) => `${field}.${name}`)
                : [yield* Effect.try({ try: () => Object.assign(target, { [field]: value }), catch: refused }).pipe(Effect.as(field))];
        }, Effect.sandbox),
    ).pipe(Effect.map(Array.flatten), Effect.catch(flow(Array.reduce(Cause.empty, Cause.combine<HostError, HostError>), Effect.failCause)));
```

- `Object.assign` throws on every refused write, where `Reflect.set` returns `false` for getter-only fields and `true` for absent keys
- `isPlainRecord` recurses plain nested records into host preference objects and assigns DOM objects, arrays, and enumerators whole
- Evaluated source ends with `//# sourceURL=<name>` with a name random per call, and its line follows that name in `error.stack`
- Hooks on `Error.prepareStackTrace` break under concurrent bodies, as the first to end removes the hook the others need
- `evaluate` gives source its scope through constant text, as a parameter list built from scope names runs a name such as `a = b()`
- Scope functions called by their name receive the scope as `this`, so a host function is bound before it enters

```ts
const evaluate = (scope: Record.ReadonlyRecord<string, unknown>, source: string): unknown =>
    Reflect.apply(
        new Function('with (arguments[0]) { return (function () { return eval(arguments[0]); })(arguments[1]); }'),
        undefined,
        [{ __proto__: null, ...scope }, source],
    );
```

## [07]-[SCOPES_AND_UNDO]

Host state outlasting a call (listener, preference outside undo, temporary file, socket) pairs acquisition and release in one `Scope`:

```ts
const listen = <Args extends readonly unknown[]>(
    subject: string,
    { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>,
) =>
    Stream.callback<Args, HostError>((queue) => {
        const refused = HostError.refused(subject);
        const listener = (...args: Args) => void Queue.offerUnsafe(queue, args);
        return Effect.acquireRelease(
            Effect.tryPromise({ try: async () => add(listener), catch: refused }),
            () => Effect.orDie(Effect.tryPromise({ try: async () => remove(listener), catch: refused })),
        );
    });

const preserve = <T extends object>(target: T, replacements: Partial<T>) =>
    Effect.acquireRelease(
        Effect.try({
            try: () => Record.fromIterableWith(Struct.keys(replacements), (key) => [key, Reflect.get(target, key)]),
            catch: HostError.refused(`read of ${Struct.keys(replacements).join(', ')}`),
        }),
        (saved) => Effect.orDie(writeFields(target, saved)),
    ).pipe(Effect.andThen(writeFields(target, replacements)));
```

`listen` serves host registration calls that take or return promises, and `Stream.fromEventListener` serves a DOM `EventTarget`. `preserve` reads keys via `Reflect.get`, as `Struct.pick` skips prototype accessors, and its release restores every key before dying with the accumulated refusals.

Each host groups mutations into one undo step through one call:

| [INDEX] | [HOST]        | [CALL]                                            | [BODY]                  | [UNDO_STEP]                     |
| :-----: | :------------ | :------------------------------------------------ | :---------------------- | :------------------------------ |
|  [01]   | InDesign      | `app.doScript` under `UndoModes.ENTIRE_SCRIPT`    | Synchronous function    | One step named by argument      |
|  [02]   | Photoshop     | `core.executeAsModal` with `suspendHistory`       | Async function, awaited | One state per open document     |
|  [03]   | Premiere Pro  | `project.lockedAccess`, then `executeTransaction` | Synchronous callbacks   | One entry named by transaction  |
|  [04]   | Illustrator   | One `do javascript` call                          | Synchronous source      | One step per call               |
|  [05]   | After Effects | `app.beginUndoGroup(label)`, `app.endUndoGroup()` | Synchronous calls       | One step per group, no rollback |

`commit` runs a body inside the synchronous step its host opens and answers its typed failure, which the host replaces with its own:

```ts
const commit = <A, E, R>(
    label: string,
    step: (run: () => void) => void,
    body: Effect.Effect<A, E, R>,
): Effect.Effect<A, E | HostError, R> =>
    Effect.gen(function* () {
        const services = yield* Effect.context<R>();
        const ended = MutableRef.make(Option.none<Exit.Exit<A, E | HostError>>());
        const awaited = HostError.refused(label)(new Cause.IllegalArgumentError('body awaits inside a synchronous undo step'));
        const stepped = yield* Effect.try({
            try: () => {
                step(() => {
                    const fiber = Effect.runForkWith(services)(body, { scheduler: new Scheduler.MixedScheduler('sync') });
                    fiber.currentDispatcher.flush();
                    const exit: Exit.Exit<A, E | HostError> = fiber.pollUnsafe() ?? Exit.fail(awaited);
                    fiber.interruptUnsafe();
                    fiber.currentDispatcher.flush();
                    MutableRef.set(ended, Option.some(exit));
                    Option.map(Exit.getCause(exit), (cause) => {
                        throw Cause.squash(cause);
                    });
                });
            },
            catch: HostError.refused(label),
        }).pipe(Effect.exit);
        return yield* Option.match(MutableRef.get(ended), {
            onNone: () => Effect.andThen(stepped, HostError.refused(label)()),
            onSome: (exit) => Effect.flatMap(exit, (value) => Effect.as(stepped, value)),
        });
    });
```

- `commit` throws a failed body's cause inside the step, so a host with rollback takes its edits back
- Bodies that await are interrupted and refused before their step closes, so none edits outside it
- Network, file, and decode work completes before an undo step opens and enters as plain data
- Reads needing no undo step run outside these calls where their host permits
