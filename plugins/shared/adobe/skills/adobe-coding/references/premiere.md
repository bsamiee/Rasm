# [PREMIERE_PRO]

Premiere Pro's UXP module combines native classes with JavaScript wrappers (`lockedAccess`, `executeTransaction`, `cast`, `EventManager`, `Constants`), and async reads finish before a lock opens.

## [01]-[MEMBERS]

`@adobe/premierepro` types module exports, and installed `ScriptingAPIManifest.json` verifies every native member on the running build:

```bash
jq -r --arg c <Class> '
    .[] | select(.name == $c) | (.properties[]?, .methods[]?)
    | ((.params | values | "(\(map(add(.name, (select(.optional == "true") | "?"), ": \(.dataType)")) | join(", ")))") // "") as $params
    | ["\(.name)\($params): \(.dataType)", .propKind, .propType // (select(.async == "true") | "async") // "sync"]
    | @tsv' "<app>/Contents/Resources/json/ScriptingAPIManifest.json"
```

```text
TYPE_BIN: number	class	readOnly
createSetNameAction(inName: string): Action	instance	sync
getProject(): Project	instance	async
```

- `class` rows name static members and constants; `async` rows return promises
- JavaScript wrappers sit in typings and outside the manifest
- Manifest entries list own members under internal names (`SourceMonitorAPI`), superseding `api_config.json` (which omits `isStill`)
- Dialogs suppress per call (`OpenProjectOptions.setShowWarningDialog`, `importFiles` `suppressUI`)

## [02]-[READS]

Getters return base classes; each subclass static `cast` narrows an instance or returns `null` (typings omit `null`):

```ts
import type { Project, premierepro } from '@adobe/premierepro';

const listFolders = ({ FolderItem }: premierepro, project: Project) =>
    Effect.tryPromise({ try: () => project.getRootItem(), catch: HostError.refused(project.name) }).pipe(
        Effect.flatMap((root) => Effect.tryPromise({ try: () => root.getItems(), catch: HostError.refused(root.name) })),
        Effect.map(Array.flatMap((item) => Array.fromNullishOr(FolderItem.cast(item)))),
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

- Imported and created items read from their parent folder, and handles reflect live state after edits
- `TrackItemType` belongs to `Constants`, and `Marker` getters are synchronous
- `Transcript.transcribeClipProjectItem(clip, {})` answers `true` once `exportToJSON(clip)` holds text, and runs without a language
- `exportToJSON` states `{ language, segments, speakers }` with times in seconds, `segments[].words[]` holding `text`, `start`, `duration`, `confidence`, `eos`, and `type`

## [03]-[TRANSACTIONS]

Mutations build actions and add them inside one synchronous `lockedAccess` and `executeTransaction` pair; `addAction`'s boolean return separates accepted actions from refusals:

```ts
import type { Project, ProjectItem } from '@adobe/premierepro';

const renameItems = (project: Project, items: readonly ProjectItem[], undo: string, name: (item: ProjectItem) => string) =>
    Effect.try({
        try: () => {
            const refused = MutableRef.make<readonly string[]>([]);
            project.lockedAccess(() => {
                const planned = items.map((item) => ({ label: item.name, action: item.createSetNameAction(name(item)) }));
                project.executeTransaction((compound) => {
                    MutableRef.set(refused, planned.filter(({ action }) => !compound.addAction(action)).map(Struct.get('label')));
                }, undo);
            });
            return MutableRef.get(refused);
        },
        catch: HostError.refused(undo),
    }).pipe(Effect.filterOrFail(Array.isReadonlyArrayEmpty, (refused) => HostError.refused(undo)({ refused })), Effect.asVoid);
```

`items` come from reads finished before the lock. Every action builds before one is added, so a throwing `name` adds none, and `refused` sits outside both callbacks, as `lockedAccess` returns `true` in place of its callback's value.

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
- `@adobe/eslint-plugin-premierepro` enforces lock, undo label, and async rules, with `-type-checked` variants

## [04]-[EVENTS]

`EventManager.addEventListener(target, name, handler)` invokes `subscribeToEvent` for track and render events before attaching; `addGlobalEventListener` subscribes on the global root:

```ts
import type { Project, premierepro } from '@adobe/premierepro';

const watchProjectDirty = ({ EventManager, Constants: { ProjectEvent } }: premierepro, project: Project) =>
    listen<[event?: object]>('project dirty listener', {
        add: (listener) => EventManager.addEventListener(project, ProjectEvent.DIRTY, listener),
        remove: (listener) => EventManager.removeEventListener(project, ProjectEvent.DIRTY, listener),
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
- Await `project.closeSequence(sequence)` before `project.close()`. With an active sequence, Beta 27.2.0.17 can block the next project teardown in `ML::PlayerHost::Reset` waiting for `ThreadedWorkQueue::Flush`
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

Media Encoder loads plugins from `ame.json`, `uxp.host.name` reads `"ame"`, and `require('mediaencoder')` resolves without `premierepro`:
- Queue queries: `RenderQueue.getInstance()`, `RenderQueue.getJob(batchItemID)`, `RenderQueue.getJobGroup(id)`, and `WatchFolder.getInstance()`
- `await RenderQueue.enqueueFile(source, preset, output, options)` adds a job, and `await RenderQueue.start()` starts the queue
- `enqueueProjectItem(project, id, preset, output, options)` takes a sequence or composition `await RenderQueue.getProjectItems(project)` lists
- `stitchFiles(sources, preset, output)` joins files into one job
- Replies hold `jobId`, `jobGroupId`, `outputPath`, `message`, and `result`, and refused calls reject with `{ result, message }`
- `new RenderOptions()` takes `setRotation`, `setWorkAreaType`, `setCustomInAndOutPoints`, and `setOverwriteOutputFile` before the call
- Jobs answer `getStatus()` in their `STATUS_*` constants, `getEncodeProgress()` from 0 to 100, and `getErrorText()`
- `PresetManager.getPresetsForFormat(format)` takes a name of `getFormatNameList()`, and `getFilePath()` of its presets is the `preset` argument
- `ProgressCategoryContainer.getContainer()` holds progress categories (`getAllProgressCategories()`, `getProgressItems()`)
- Emitters require `subscribeToEvent(name)` returning `true` before `addEventListener(name, handler)` delivers events
- `RenderQueue` events: `RENDER_QUEUE_STATUS_CHANGED`, `NEXT_JOB_ENCODING_EVENT`, `MEDIA_ITEM_CREATED_EVENT`, `ENCODE_COMPLETE_EVENT`
- `AUDIO_PREPROGRESS_VALUE_CHANGED` of `RenderQueue` reports audio analysis by `jobId`, `inProgressText`, and `value` from 0 to 1
- `WatchFolder` event: `WATCH_FOLDER_ENCODER_STATUS_CHANGED`
- Module JavaScript defines `Constants()` as a function returning `RenderQueueStatus`, `Result`, and `Workarea`
- Media Encoder exposes no dialog suppression API
