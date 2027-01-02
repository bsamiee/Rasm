# [AFTER_EFFECTS]

`require('aftereffects')` exports `app`, concrete classes (`CompItem`, `FolderItem`, `FootageItem`), and `ToolType`, and every call is synchronous. Apple event `DoScript` answers only `app.exitCode`, reset to `0` per script.

## [01]-[OBJECT_MODEL]

- `constructor.name` names an object's class, and `instanceof` matches concrete classes
- Collections (`app.project.items`, `comp.layers`) use 1-based indexing from `1` through `length`
- `app.project.itemByID(id)` resolves items by id
- `app.project.layerByID(id)` searches every composition, and `layer.containingComp.id` names the one holding its result
- `app.project.toolType` reads and writes numeric `ToolType` values; invert `ToolType` entries to map active tool numbers back to names
- `uxp.host.applicationPath` returns the running application bundle path

## [02]-[SCOPES_AND_UNDO]

`app.endSuppressDialogs(false)` restores dialogs and discards alerts suppressed since `app.beginSuppressDialogs()`, and `true` displays them:

```ts
const suppressDialogs = (app: AfterEffectsApp) =>
    Effect.acquireRelease(
        Effect.try({ try: () => app.beginSuppressDialogs(), catch: HostError.refused('dialog suppression') }),
        () => Effect.orDie(Effect.try({ try: () => app.endSuppressDialogs(false), catch: HostError.refused('dialog suppression') })),
    );

const commitGroup = <A, E, R>(app: AfterEffectsApp, label: string, body: Effect.Effect<A, E, R>) =>
    commit(
        label,
        (run) => {
            app.beginUndoGroup(label);
            try {
                run();
            } finally {
                app.endUndoGroup();
            }
        },
        body,
    );
```

`AfterEffectsApp` types `app`, and `commit` is the synchronous step of the skill's undo section.

- Undo groups open and close inside one synchronous call, as a group held over an `await` takes in edits a person makes meanwhile
- Bodies that await are interrupted and refused, so network and file work completes before `commitGroup`

## [03]-[EXPORT]

`composition.saveFrameToPng(seconds, nativePath)` returns a `DeferredCall` holding `wait()`, `onComplete`, and `onError` with no `then`, and `wait()` blocks until its PNG exists on disk:

```ts
const DeferredCall = Schema.declare(
    (value: unknown): value is { readonly wait: () => unknown } => Predicate.hasProperty(value, 'wait') && Predicate.isFunction(value.wait),
);

const renderFrame = Effect.fn('AfterEffects.renderFrame')(function* (composition: Composition, nativePath: string) {
    yield* preserve(composition, { resolutionFactor: [1, 1] });
    const deferred = yield* Effect.try({
        try: (): unknown => composition.saveFrameToPng(composition.time, nativePath),
        catch: HostError.refused(`saveFrameToPng to ${nativePath}`),
    }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(DeferredCall)));
    yield* Effect.try({ try: () => deferred.wait(), catch: HostError.refused(`wait of saveFrameToPng to ${nativePath}`) });
}, Effect.scoped);
```

`Composition` types one `CompItem`, with integer downsample `resolutionFactor` from `1` to `99` per axis.
