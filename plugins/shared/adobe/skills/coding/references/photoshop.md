# [PHOTOSHOP]

Photoshop's UXP DOM wraps Action Manager descriptors. `action.batchPlay` executes mutations inside a modal scope and reads anywhere, returning one descriptor per command. Apple event `do javascript` runs ExtendScript, where `new Function` on invalid syntax answers `undefined` while `eval` throws, and an `undefined` last value answers as text.

## [01]-[MODAL_SCOPES]

`core.executeAsModal` holds Photoshop's sole modal scope for an async callback, and refused commands resolve as error descriptors in the reply array:

```ts
import { action, app, core } from 'adobe:photoshop';
import type { ActionDescriptor, ExecutionContext } from 'photoshop/dom/CoreModules';

const Rejected = Schema.Struct({ number: Schema.Literals([2, 9]).transform(['Cancelled', 'Unavailable']) });
const ErrorDescriptor = Schema.Struct({ _obj: Schema.Literal('error'), message: Schema.String, result: Schema.Int });

const playCommands = (commands: ActionDescriptor[]) =>
    Effect.flatMap(
        Effect.tryPromise({ try: () => action.batchPlay(commands, {}), catch: HostError.refused(Array.map(commands, Struct.get('_obj')).join(', ')) }),
        (replies) =>
            Option.match(
                Array.findFirst(Array.zip(commands, replies), ([command, reply]) => Option.map(Schema.decodeUnknownOption(ErrorDescriptor)(reply), HostError.refused(command._obj))),
                { onNone: () => Effect.succeed(replies), onSome: Effect.fail },
            ),
    );

const awaitCancel = (context: ExecutionContext) =>
    Effect.callback<never>((resume) => {
        Object.assign(context, { onCancel: () => resume(Effect.interrupt) });
        return Effect.sync(() => Object.assign(context, { onCancel: undefined }));
    });

const runAsModal = Effect.fnUntraced(function* <A, E, R>(commandName: string, body: (context: ExecutionContext) => Effect.Effect<A, E, R>) {
    const [services, outcome] = yield* Effect.all([Effect.context<R>(), Deferred.make<A, E>()]);
    yield* Effect.tryPromise({
        try: (signal) =>
            core.executeAsModal(
                (context) =>
                    Effect.runPromiseWith(services)(
                        Effect.raceFirst(body(context), awaitCancel(context)).pipe(Deferred.into(outcome), Effect.asVoid),
                        { signal },
                    ),
                { commandName },
            ),
        catch: (cause) =>
            Option.match(Schema.decodeUnknownOption(Rejected)(cause), {
                onNone: () => HostError.refused(commandName)(cause),
                onSome: ({ number }) => HostError.of({ _tag: number }, commandName)(cause),
            }),
    });
    return yield* Deferred.await(outcome);
});

const runWithHistory = <A, E, R>(name: string, body: Effect.Effect<A, E | HostError, R>) =>
    runAsModal(name, ({ hostControl }) =>
        Effect.forEach(
            app.documents,
            ({ id }) =>
                Effect.acquireRelease(
                    Effect.tryPromise({ try: () => hostControl.suspendHistory({ documentID: id, name }), catch: HostError.refused(`suspendHistory of document ${id}`) }),
                    (suspension, exit) =>
                        Effect.tryPromise({ try: () => hostControl.resumeHistory(suspension, Exit.isSuccess(exit)), catch: HostError.refused(`resumeHistory of document ${id}`) }).pipe(
                            Effect.orDie,
                            Effect.when(Effect.succeed(action.validateReference({ _ref: 'document', _id: id }))),
                        ),
                ),
            { discard: true },
        ).pipe(Effect.andThen(body), Effect.scoped),
    );
```

`playCommands` fails on the first refused command descriptor. `runAsModal` pipes body outcomes into a `Deferred`, keeping the callback typed `Promise<void>` for `@types/photoshop` without casts, preserving typed failures past Photoshop's error stringification, and interrupting on caller cancellation or progress-window `onCancel`. `runWithHistory` acquires one history suspension per open document inside `Effect.scoped`, commits on success, rolls back on failure or interruption, and guards `resumeHistory` with `action.validateReference` when `body` closes a document.

| [INDEX] | [CALL]                                                 | [REPLY]                                                         |
| :-----: | :----------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Command, DOM setter, or method outside modal scope     | Throws `number` 1000 naming first played event                  |
|  [02]   | Unknown command, or `get`/`set`/`select` of no element | `result` -25920, reply array stops at that command              |
|  [03]   | `hide` of no element                                   | `result` -25922                                                 |
|  [04]   | `multiGet` of closed document or missing property      | `result` -25923                                                 |
|  [05]   | Dialog cancelled, or alert closed under `display`      | `result` -128 with empty `message`                              |
|  [06]   | Modal scope held by another plugin                     | Rejects `number` 9 after `timeOut` (1 s default) unless freed   |
|  [07]   | `executeAsModal` nested inside modal body              | Runs nested inside outer scope with own context                 |
|  [08]   | Cancel on progress window                              | `onCancel` runs, awaited plays throw, rejects `number` 2        |
|  [09]   | Body rejecting with `Error`                            | `executeAsModal` rejects with error text; other values pass raw |

- `resumeHistory({ ...suspension, finalName }, true)` renames states at commit; unchanged suspensions record nothing, open ones auto-commit
- Plays outside a suspension record individual Photoshop states (`New Layer`, `Master Opacity Change`) and persist after throws
- `Document.suspendHistory(callback, name)` wraps both calls in `executeAsModal`, passes `document` for `hostControl`, and resolves `undefined`
- `interactive: true` scopes permit `display` dialogs and hide progress windows; other scopes display delayed progress via `reportProgress`

## [02]-[DESCRIPTORS]

Descriptors are plain Action JSON records; one `multiGet` reads named fields across every matching target outside any modal scope:

```ts
const LayerList = Schema.Tuple([
    Schema.Struct({ list: Schema.Array(Schema.Struct({ layerID: Schema.Int, name: Schema.String, visible: Schema.Boolean })) }),
]);

const readLayers = (documentID: number) =>
    playCommands([
        {
            _obj: 'multiGet',
            _target: { _ref: 'document', _id: documentID },
            extendedReference: [['layerID', 'name', 'visible'], { _obj: 'layer', index: 1, count: -1 }],
            options: { failOnMissingProperty: false, failOnMissingElement: false },
        },
    ]).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(LayerList)),
        Effect.map(([{ list }]) => list),
    );
```

`index: 1` starts above any background layer, `count: -1` runs to the final element, and `failOnMissingProperty: false` omits absent fields.

| [INDEX] | [VALUE]     | [FORM]                                                             |
| :-----: | :---------- | :----------------------------------------------------------------- |
|  [01]   | Object      | `{ _obj: <class>, <key>: <value> }`                                |
|  [02]   | Enumeration | `{ _enum: <type>, _value: <member> }`                              |
|  [03]   | Unit number | `{ _unit: <unit>, _value: <number> }`                              |
|  [04]   | Reference   | `{ _ref: <class>, _id: <id> }`, outermost container last           |
|  [05]   | Property    | `[{ _property: <key> }, { _ref: <class>, _id: <id> }]` under `get` |
|  [06]   | Target      | `{ _ref: <class>, _enum: 'ordinal', _value: 'targetEnum' }`        |
|  [07]   | Dialog      | `_options: { dialogOptions: 'display' }`, `silent` when omitted    |

- Use `_id` across edits (`_index` and `_name` shift during user edits)
- Units are `pixelsUnit`, `pointsUnit`, `percentUnit`, `angleUnit`, `densityUnit`, `distanceUnit`, and `millimetersUnit`
- `get` exposes keys the Actions panel omits (`targetLayers`, `layerKind`, `documentID`)
- `set` sends only modified keys, bundling coupled preference keys (a color enum and custom color) together
- `batchPlay(commands, { synchronousExecution: true })` returns the reply array synchronously
- DOM calls pass `app.displayDialogs` as `dialogOptions`: `DialogModes.ERROR` (`'silent'`) suppresses alerts while `NONE` (`'dontDisplay'`) shows one

## [03]-[DOM]

DOM getters play synchronous `get` descriptors; setters and methods batch `saveDocumentSelection`, target `select`, and the command to preserve selection:

| [INDEX] | [NEED]                        | [FORM]                                     | [REASON]                                           |
| :-----: | :---------------------------- | :----------------------------------------- | :------------------------------------------------- |
|  [01]   | Many properties, many targets | One `multiGet`, getters for single reads   | One call reads every target                        |
|  [02]   | Enumeration comparison        | `constants` member under `===`             | Strings, numbers in `SaveOptions` and `SampleSize` |
|  [03]   | Preference read or write      | `app.preferences` member, writes in scope  | Plays application `get` or `set`                   |
|  [04]   | Tool selection                | `select` of `{ _ref: <tool ID> }` in scope | `app.currentTool` is read-only; `getActiveTool`    |
|  [05]   | Element by name               | `getByName`, then null check               | Returns `null` on miss                             |
|  [06]   | Element held across edits     | DOM object or `id`                         | One object per id; deleted object members throw    |

- DOM objects expose `typename` as class literal (`'Layer'`, `'TextFont'`, `'Layers'`) and parent via `document` or `parent` (`null` at root)
- Collections extend `Array` with `parent` naming their owner
- `document.layers` and group `layers` read ids via `getLayerTreeSync` or `getLayerGroupContentsSync`; `getByName` reads each layer's `name`
- `app.documents` and `app.fonts` play a `get` per `length` or index read, while array methods read the list once
- Application `get` reaches preference keys absent from `app.preferences` (`guidesPrefs`, `interfacePrefs`)
- `core.getActiveTool()` returns `classId` at runtime where `@types/photoshop` types `classID`; decode tool info with a `Schema`
- Unlocking a background layer assigns a new `id` that its DOM object adopts

DOM failure behaviors:

| [INDEX] | [CASE]                                                                      | [ANSWER]                                       |
| :-----: | :-------------------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Wrong argument type, bad constant, or checked range violation               | Throws `RangeError` or `Error` before playing  |
|  [02]   | Unchecked numeric range (`Layer.opacity = 500`)                             | Truncated or wrapped in 8-bit storage silently |
|  [03]   | Error descriptor in setter reply (`characterStyle.font` of family name)     | Ignored with value unchanged                   |
|  [04]   | Error descriptor in `app.preferences` reply                                 | Throws descriptor `message`                    |
|  [05]   | Refused `createLayer`, `createTextLayer`, `createLayerGroup`, `groupLayers` | Resolves `null`                                |
|  [06]   | Refused `createDocument`                                                    | Throws fixed message hiding Photoshop's error  |
|  [07]   | `document.paste`                                                            | Resolves `null` without awaiting play          |

## [04]-[EVENTS]

`action.addNotificationListener(events, handler)` invokes `handler(event, descriptor)` per event; `removeNotificationListener` removes matching names and handler:
- User commands set `_isCommand: true` in the descriptor
- Plays from a plugin's own modal scope (interactive included) and from ExtendScript trigger no listener in that plugin
- `core.addNotificationListener('UI', events, handler)` delivers UI events (`panelVisibilityChanged` with `panelID` and `visible`)
- Group `'OS'` delivers system events (`displayConfigurationChanged`)

## [05]-[EXPORT]

`document.saveAs` exposes `psd`, `psb`, `jpg`, `gif`, `png`, and `bmp` taking `(file, options, asCopy)` in a modal scope with a UXP `File` entry (typings mismatch against DOM `File`):
- Create entries under `fullAccess` via `localFileSystem.getEntryWithUrl('file:<folder>')` then `createFile(<name>, { overwrite: true })`
- `asCopy: true` leaves `title` and `path` unchanged; `close()` prompts under `PROMPTTOSAVECHANGES`, while `closeWithoutSaving()` discards at once
- `hostControl.registerAutoCloseDocument(documentID)` (omitted from `@types/photoshop`) closes working documents unsaved when scope ends
- `save` descriptors take `in: { _path: localFileSystem.createSessionToken(file), _kind: 'local' }`; plain paths reject `"invalid file token used"`
- `exportmanager` (omitted from `@types/photoshop`) runs outside modal scopes via `exportImageAsync`
- `exportImageAsync` takes `{ documentID, exportPath, exportOptions, formatOptions, exportTaskID }` (`scaleHorizontal`, `scaleVertical`, `png24`)
- `imaging` calls other than `createImageDataFromBuffer` throw `number` 1000 outside a modal scope, and `putPixels` adds a history state
- `imaging.getPixels` with `targetSize` reads the smallest cache level at least that size (`level` `n` at 1/2^n scale)
- `imaging.encodeImageData` outputs JPEG as `Uint8Array` (typed `number[]`) or base64 text under `base64: true`

## [06]-[FONTS]

One `get` of application property `fontList` returns parallel arrays `fontName`, `fontPostScriptName`, `fontFamilyName`, and `fontStyleName`:
- `app.fonts.getByName(<PostScript name>)` plays `findFontByName`, returning `TextFont` or `null`
- `characterStyle` and `paragraphStyle` read the first `textKey` run then `baseParentStyle`; `characterStyle.font` takes a PostScript name
- DOM text sizes are pixels and `textKey` sizes are points (`textStyle.size = domSize * 72 / resolution`)

## [07]-[PLUGINS]

Manifest `host.data` controls plugin loading and modal enforcement:

| [INDEX] | [KEY]                     | [EFFECT]                                                                          |
| :-----: | :------------------------ | :-------------------------------------------------------------------------------- |
|  [01]   | `host.data.apiVersion: 2` | Document, UI, and preference writes require modal scopes (default on every build) |
|  [02]   | `host.data.loadEvent`     | Runs `main` at startup under `"startup"`, at first use under `"use"`              |

- `host.data.enableMenuRecording` records `command` entrypoints as Action steps
- Load runs panel `create` and `show`; quit runs panel `hide`, `destroy`, then plugin `destroy` regardless of visibility
- Toggling panel visibility fires `uxpcommand` (`uxpshowpanel`, `uxphidepanel`) without calling handlers
- `.psjs` scripts require user confirmation on JavaScript load warnings, allow absolute `fs` writes, and throw `EvalError` on `eval` or `new Function`
- `require('uxp').script.executionContext` exposes `hostControl`, `reportProgress`, and `onCancel`; `Object.keys(require('uxp').script)` reads empty
