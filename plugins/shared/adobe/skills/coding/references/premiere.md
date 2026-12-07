# [PREMIERE_PRO]

Premiere Pro's UXP module combines native classes with JavaScript wrappers (`lockedAccess`, `executeTransaction`, `cast`, `EventManager`, `Constants`), and async reads must finish before opening any lock.

## [01]-[MEMBERS]

`@adobe/premierepro` types module exports, and installed `ScriptingAPIManifest.json` verifies every native member on the running build:

```bash
jq -r --arg c <Class> '
    .[] | select(.name == $c) | (.properties[]?, .methods[]?)
    | (if has("params") then "(\([.params[] | "\(.name)\(if .optional == "true" then "?" else "" end): \(.dataType)"] | join(", ")))" else "" end)
        as $params
    | ["\(.name)\($params): \(.dataType)", .propKind, .propType // (if .async == "true" then "async" else "sync" end)]
    | @tsv' "<app>/Contents/Resources/json/ScriptingAPIManifest.json"
```

```text
TYPE_BIN: number	class	readOnly
createSetNameAction(inName: string): Action	instance	sync
getProject(): Project	instance	async
```

- `class` rows name static members and constants; `async` rows return promises
- JavaScript wrappers (`lockedAccess`, `executeTransaction`, `cast`, `EventManager`, `Constants`) sit in typings and outside the manifest
- Manifest entries list own members under internal names (`SourceMonitorAPI`), superseding `api_config.json` (which omits `isStill`)
- Dialog suppression uses per-call flags (`OpenProjectOptions.setShowWarningDialog`, `importFiles` `suppressUI`); no global dialog switch exists

## [02]-[READS]

Getters return base classes; each subclass static `cast` narrows an instance or returns `null` (typings omit `null`):

```ts
import type { Project, premierepro } from '@adobe/premierepro';

const listFolders = (host: premierepro, project: Project) =>
    Effect.tryPromise({ try: () => project.getRootItem(), catch: HostError.refused(project.name) }).pipe(
        Effect.flatMap((root) => Effect.tryPromise({ try: () => root.getItems(), catch: HostError.refused(root.name) })),
        Effect.map(Array.flatMap((item) => Array.fromNullishOr(host.FolderItem.cast(item)))),
    );
```

| [INDEX] | [NEED]         | [FORM]                                                 | [REASON]                                       |
| :-----: | :------------- | :----------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Active project | `await Project.getActiveProject()`                     | Returns `null` with none open                  |
|  [02]   | Bin contents   | `FolderItem.cast(item)`, then `getItems()`             | Items are `ProjectItem` with `name` and `type` |
|  [03]   | Clip members   | `ClipProjectItem.cast(item)`                           | Returns `null` for bins                        |
|  [04]   | Item kind      | `item.type` against `ProjectItem.TYPE_BIN`             | Sequences read `TYPE_CLIP`                     |
|  [05]   | Selection      | `ProjectUtils.getSelection(project)`, `getItems()`     | Holds imported items, misses bin-action bins   |
|  [06]   | Track items    | `track.getTrackItems(TrackItemType.CLIP, false)`       | Synchronous, concrete clip track item classes  |
|  [07]   | Markers        | `await Markers.getMarkers(owner)`, then `getMarkers()` | Returns `null` outside sequence or clip owners |

- Read newly imported or created items from their parent folder; handles reflect live state after edits
- `TrackItemType` belongs to `Constants`, and `Marker` getters are synchronous

## [03]-[TRANSACTIONS]

Mutations build actions and add them inside one synchronous `lockedAccess` and `executeTransaction` pair; `addAction`'s boolean return separates accepted actions from refusals:

```ts
import type { Project, ProjectItem } from '@adobe/premierepro';

const renameItems = (project: Project, items: readonly ProjectItem[], { undo, name }: { readonly undo: string; readonly name: (item: ProjectItem) => string }) =>
    Effect.try({
        try: () => {
            const refused = MutableRef.make<readonly string[]>([]);
            project.lockedAccess(() => {
                const planned = Array.map(items, (item) => ({ label: item.name, action: item.createSetNameAction(name(item)) }));
                project.executeTransaction((compound) => {
                    MutableRef.set(refused, Array.filterMap(planned, ({ label, action }) => (compound.addAction(action) ? Result.failVoid : Result.succeed(label))));
                }, undo);
            });
            return MutableRef.get(refused);
        },
        catch: HostError.refused(undo),
    }).pipe(Effect.filterOrFail(Array.isReadonlyArrayEmpty, (refused) => HostError.refused(undo)({ refused })), Effect.as(items.length));
```

`renameItems` accepts items read before locking, builds every action before adding any (a throwing `name` adds none), and stores `refused` outside its callback where `lockedAccess` returns `true` and drops callback return values.

| [INDEX] | [CALL]                                   | [RESULT]                                               |
| :-----: | :--------------------------------------- | :----------------------------------------------------- |
|  [01]   | `create*Action` outside `lockedAccess`   | Throws, including inside unwrapped transaction calls   |
|  [02]   | `executeTransaction(callback, undo)`     | `true`, one History entry named `undo`                 |
|  [03]   | `executeTransaction` without `undo`      | History entry `"Edit Project"`                         |
|  [04]   | Action created in another `lockedAccess` | `addAction` returns `false`                            |
|  [05]   | `addAction(null)` or host-refused edit   | `addAction` returns `false`                            |
|  [06]   | `addAction` of non-action value          | Throws `"Illegal Parameter type"`                      |
|  [07]   | Throw inside transaction callback        | Propagates to caller; added actions execute            |
|  [08]   | Async getter inside callback             | Returns pending promise no callback can await          |
|  [09]   | Nested transaction inside callback       | Own History entry executing ahead of outer transaction |

- `create*Action` methods return synchronously without modifying state until their transaction executes
- `@adobe/eslint-plugin-premierepro` enforces lock rules (with `-type-checked` variants): `prefer-locked-access-wrapper`, `require-action-lock-scope`
- Additional plugin rules: `require-execute-transaction`, `prefer-undo-string`, `no-action-scope-escape`, `no-async-in-locked-access`
- Selection and transaction async rules: `no-async-in-execute-transaction`, `no-async-in-empty-selection`, `no-empty-selection-escape`

## [04]-[EVENTS]

`EventManager.addEventListener(target, name, handler)` invokes `subscribeToEvent` for track and render events before attaching; `addGlobalEventListener` subscribes on the global root:

```ts
import type { Project, premierepro } from '@adobe/premierepro';

const watchProjectDirty = (host: premierepro, project: Project) =>
    Stream.callback<object | undefined, HostError>((queue) => {
        const refused = HostError.refused('project dirty listener');
        const handler = (event?: object): void => {
            Queue.offerUnsafe(queue, event);
        };
        return Effect.acquireRelease(
            Effect.tryPromise({ try: () => Promise.resolve(host.EventManager.addEventListener(project, host.Constants.ProjectEvent.DIRTY, handler)), catch: refused }),
            () => Effect.tryPromise({ try: () => Promise.resolve(host.EventManager.removeEventListener(project, host.Constants.ProjectEvent.DIRTY, handler)), catch: refused }).pipe(Effect.orDie),
        );
    });
```

Handlers receive an event holding `type` matching the event name with no extra fields.

| [INDEX] | [EVENT]                              | [TARGET]                      | [RAISED_BY]                                         |
| :-----: | :----------------------------------- | :---------------------------- | :-------------------------------------------------- |
|  [01]   | `ProjectEvent.DIRTY`                 | `Project`                     | Each executed transaction, repeatedly, after return |
|  [02]   | `ProjectEvent.OPENED`, `CLOSED`      | Global listener               | `createProject`, `open`, and `close`                |
|  [03]   | `VideoTrackEvent`, `AudioTrackEvent` | `VideoTrack`, `AudioTrack`    | Edits to items on that track                        |
|  [04]   | `EncoderEvent`                       | `EncoderManager.getManager()` | Nothing for `IMMEDIATELY` exports                   |

- `Constants` groups hold runtime strings (`"ProjectEvent.Dirty"`) where typings declare numeric enums

## [05]-[PROJECTS]

| [INDEX] | [STEP]        | [CALL]                                                    | [RESULT]                                    |
| :-----: | :------------ | :-------------------------------------------------------- | :------------------------------------------ |
|  [01]   | Create        | `await Project.createProject(path)`                       | New project becomes active                  |
|  [02]   | Root          | `await project.getRootItem()`                             | Returns `FolderItem`                        |
|  [03]   | Import        | `await project.importFiles(paths, true)`                  | Places selected items in root               |
|  [04]   | Sequence      | `await project.createSequenceFromMedia(name, clips, bin)` | New sequence becomes active                 |
|  [05]   | Save          | `await project.save()`                                    | `true` once written                         |
|  [06]   | Close         | `await project.close()`                                   | Discards unsaved changes without prompt     |
|  [07]   | After close   | `await Project.getActiveProject()`                        | Returns prior open project (same handle)    |
|  [08]   | Closed handle | Reads and transactions on closed project                  | Continue answering (`true` per transaction) |

- `CloseProjectOptions()` constructs without `new`, defaults `promptIfDirty` to `false`, and chains setters on the same instance
- Save and export display a progress dialog that closes when their promise resolves

## [06]-[EXPORT]

| [INDEX] | [OUTPUT]       | [CALL]                                                                           | [RESULT]                  |
| :-----: | :------------- | :------------------------------------------------------------------------------- | :------------------------ |
|  [01]   | Sequence file  | `exportSequence(sequence, Constants.ExportType.IMMEDIATELY, path, preset, true)` | `true` with file complete |
|  [02]   | File extension | `EncoderManager.getExportFileExtension(sequence, preset)`                        | Extension preset writes   |
|  [03]   | One frame      | `Exporter.exportSequenceFrame(sequence, time, name, folder, width, height)`      | Writes `<folder><name>`   |

- `exportSequence` runs on `EncoderManager.getManager()`; `exportSequenceFrame` requires a trailing path separator on `folder`
- `.epr` presets reside under `<app>/Contents/Settings/EncoderPresets` and `Settings/Frame.io/EncoderPresets`
- `TickTime.createWithSeconds` constructs times; `ticks` holds 254016000000 ticks per second as a string

## [07]-[MEDIA_ENCODER]

Media Encoder loads plugins with `host.app: "ame"` from `ame.json`; `uxp.host.name` reads `"ame"` and `require('mediaencoder')` resolves without `premierepro`:
- Installed `Contents/Resources/json/ScriptingAPIManifest.json` declares every class, property, parameter, and async flag (`api_config.json` is empty)
- Queue queries: `RenderQueue.getInstance()`, `RenderQueue.getJob(batchItemID)`, `RenderQueue.getJobGroup(id)`, and `WatchFolder.getInstance()`
- Progress and presets: `ProgressCategoryContainer.getContainer()` (`getAllProgressCategories()`, `getProgressItems()`) and `PresetManager`
- `PresetManager.getFormatNameList()` lists format names passed to `PresetManager.getPresetsForFormat(format)`
- Emitters require `subscribeToEvent(name)` returning `true` before `addEventListener(name, handler)` delivers events
- `RenderQueue` events: `RENDER_QUEUE_STATUS_CHANGED`, `NEXT_JOB_ENCODING_EVENT`, `MEDIA_ITEM_CREATED_EVENT`, `ENCODE_COMPLETE_EVENT`
- `WatchFolder` event: `WATCH_FOLDER_ENCODER_STATUS_CHANGED`
- Module JavaScript defines `Constants()` as a function returning `RenderQueueStatus`, `Result`, and `Workarea`
- Media Encoder exposes no global dialog suppression API
