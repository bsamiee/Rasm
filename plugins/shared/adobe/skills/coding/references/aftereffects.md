# [AFTER_EFFECTS]

After Effects UXP exposes `require('aftereffects')` holding `app`, DOM classes, and `ToolType` with synchronous calls. Unlinked Apple event `DoScript` runs ExtendScript alone and answers only `app.exitCode` (reset to `0` per script).

## [01]-[OBJECT_MODEL]

- `require('aftereffects')` exports `app`, concrete classes (`CompItem`, `FolderItem`, `FootageItem`), and `ToolType`
- `constructor.name` names an object's class, and `instanceof` matches concrete classes
- Collections (`app.project.items`, `comp.layers`) use 1-based indexing from `1` through `length`
- `app.project.itemByID(id)` resolves items by id; `app.project.layerByID(id)` searches across compositions
- Compare `layer.containingComp.id === comp.id` when scoping `layerByID` lookups to one composition
- `app.project.toolType` reads and writes numeric `ToolType` values; invert `ToolType` entries to map active tool numbers back to names
- `uxp.host.applicationPath` returns the running application bundle path
- AdobeDocs `uxp-after-effects` documents classes without enumerations; bundled `@dva/types` is confidential

## [02]-[SCOPES_AND_UNDO]

`app.beginUndoGroup(label)` and `app.endUndoGroup()` group edits into one History step with no rollback API, leaving prior mutations inside that group on failure. `app.beginSuppressDialogs()` suppresses alerts and `app.endSuppressDialogs(false)` restores dialogs without showing suppressed alerts:

```ts
const bracket = <T extends object>(
    target: T,
    subject: string,
    begin: (host: T) => unknown,
    end: (host: T) => unknown,
) =>
    Effect.acquireRelease(
        Effect.try({ try: () => begin(target), catch: HostError.refused(subject) }),
        () => Effect.ignore(Effect.try({ try: () => end(target), catch: HostError.refused(subject) }), { log: 'Debug' }),
    );

const suppressDialogs = (app: AfterEffectsApp) => bracket(app, 'dialog suppression', (host) => host.beginSuppressDialogs(), (host) => host.endSuppressDialogs(false));
const undoGroup = (app: AfterEffectsApp, label: string) => bracket(app, `undo group ${label}`, (host) => host.beginUndoGroup(label), (host) => host.endUndoGroup());
```

`AfterEffectsApp` is the typed `app` object decoded from `require('aftereffects')`. Passing `true` to `endSuppressDialogs` displays accumulated alerts on exit.

## [03]-[EXPORT]

`composition.saveFrameToPng(seconds, nativePath)` accepts a native file path and returns a `DeferredCall` holding `wait()`, `onComplete`, and `onError` (not a `Promise` and lacking `then`):

```ts
const DeferredCall = Schema.declare((value: unknown): value is { readonly wait: () => unknown } => Predicate.hasProperty(value, 'wait') && Predicate.isFunction(value.wait));

const renderFrame = Effect.fn('AfterEffects.renderFrame')(function* (composition: Composition, nativePath: string) {
    yield* preserve(composition, { resolutionFactor: [1, 1] });
    const deferred = yield* Effect.try({
        try: (): unknown => composition.saveFrameToPng(composition.time, nativePath),
        catch: HostError.refused(`saveFrameToPng to ${nativePath}`),
    }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(DeferredCall)));
    yield* Effect.try({ try: () => deferred.wait(), catch: HostError.refused(`wait of saveFrameToPng to ${nativePath}`) });
}, Effect.scoped);
```

- Calling `deferred.wait()` blocks synchronously until the PNG exists on disk
- `composition.resolutionFactor` takes an integer downsample `[x, y]` from `1` to `99`; preserve `[1, 1]` around `saveFrameToPng` for full resolution
