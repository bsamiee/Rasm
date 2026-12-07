import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { Array, ByteSize, Match, Result, String } from 'effect';
import type { Html } from 'effect/ui/html';
import { Button, FileDrop, Progress } from 'effect/ui/kit';
import { Choice } from '#/editor/choice';
import { EditorState } from '#/editor/state';
import { Labels } from '#/media/labels';
import { Asset, type Assets, uploadLimit } from '#/model/asset';
import type { Entry } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const statusText = (item: typeof EditorState.UploadItem.Type): string =>
    Match.value(item.status).pipe(
        Match.when('queued', () => 'Queued'),
        Match.when('reading', () => 'Reading file…'),
        Match.when('uploading', () => (item.total > 0 ? `Uploading ${Math.round((item.uploaded / item.total) * 100)}%` : 'Uploading…')),
        Match.when('saving', () => 'Saving file…'),
        Match.when('done', () => 'Uploaded'),
        Match.when('failed', () => item.error ?? 'Upload failed'),
        Match.exhaustive,
    );

const progressValue = (item: typeof EditorState.UploadItem.Type): number | null =>
    Match.value(item.status).pipe(
        Match.when('queued', () => 0),
        Match.when('reading', () => null),
        Match.when('uploading', () => (item.total > 0 ? Math.min(100, (item.uploaded / item.total) * 100) : null)),
        Match.when('saving', () => null),
        Match.when('done', () => 100),
        Match.when('failed', () => 0),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploads = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: Assets['Service'];
        readonly entries: readonly Entry[];
        readonly destination: typeof EditorState.UploadDestination.Type;
        readonly files: readonly (typeof EditorState.UploadItem.Type)[];
        readonly notices: readonly string[];
        readonly selectedId: string | null;
        readonly onDestination: (target: typeof EditorState.UploadDestination.Type) => Msg;
        readonly onSelectFile: (id: string | null) => Msg;
        readonly onFileDestination: (id: string, target: typeof EditorState.UploadDestination.Type) => Msg;
        readonly onPicked: (files: readonly File[]) => Msg;
        readonly onRejected: (reason: 'file-too-large' | 'invalid-type' | 'too-many-files', files: readonly File[]) => Msg;
        readonly onStartAll: Msg;
        readonly onRetry: (id: string) => Msg;
        readonly onRemove: (id: string) => Msg;
        readonly onClearDone: Msg;
        readonly onPlace: (entryId: Entry['id'], assetId: keyof Assets['Service']) => Msg;
    },
) => {
    const { assets, entries, destination, files, notices, selectedId, onDestination, onSelectFile, onFileDestination, onPicked, onRejected, onStartAll, onRetry, onRemove, onClearDone, onPlace } = options;
    const targets = [
        { target: { _tag: 'Library' as const }, label: 'Library' },
        { target: { _tag: 'Hero' as const }, label: 'Hero (one file)' },
        ...entries.map((entry) => ({
            target: { _tag: 'Entry' as const, id: entry.id },
            label: Labels.joinDetails([Labels.entryTitle(entry), String.capitalize(entry.kind)]),
        })),
    ].map((option) => ({ ...option, id: EditorState.destinationKey(option.target) }));
    const findTarget = (id: string) => targets.find((option) => option.id === id)?.target;
    const pending = files.filter(EditorState.isPendingUpload);
    const queuedCount = files.filter(({ status }) => status === 'queued').length;
    const documents = Array.filterMap(files, (item) => {
        const asset = item.assetId === null ? undefined : assets[item.assetId];
        const entry = entries.find((candidate) => item.destination._tag === 'Entry' && candidate.id === item.destination.id);
        return item.status === 'done' && Asset.guards.pdf(asset) && entry !== undefined ? Result.succeed({ value: item.id, label: Labels.joinDetails([asset.name, Labels.entryTitle(entry)]), entryId: entry.id, assetId: asset.id }) : Result.failVoid;
    });
    const selectedFile = selectedId === null ? undefined : files.find((item) => item.id === selectedId);
    return [
        Choice(h, {
            key: 'upload-destination',
            props: {
                label: 'Destination for new files',
                value: EditorState.destinationKey(destination),
                options: targets.map(({ id, label }) => ({ id, label })),
            },
            onEmit: {
                Picked: ({ id }) => {
                    const target = findTarget(id);
                    return target === undefined ? undefined : onDestination(target);
                },
            },
        }),
        files.length > 0
            ? ActionMenu(h, {
                  key: 'file-destinations-menu',
                  props: {
                      label: 'File destinations',
                      items: files.map((item) => ({ value: item.id, label: item.name })),
                      triggerClass: 'menu-trigger',
                      positionerClass: 'popup-positioner',
                      popupClass: 'popup-surface',
                      itemClass: 'popup-item',
                  },
                  onEmit: { Picked: ({ value }) => onSelectFile(value) },
              })
            : undefined,
        selectedFile === undefined
            ? undefined
            : h.div(
                  h.p.class('file-name', 'hint').children(selectedFile.name),
                  selectedFile.status === 'queued' && selectedFile.assetId === null
                      ? Choice(h, {
                            key: `dest-${selectedFile.id}`,
                            props: {
                                label: 'File destination',
                                value: EditorState.destinationKey(selectedFile.destination),
                                options: targets.map(({ id, label, target }) => ({
                                    id,
                                    label,
                                    disabled: target._tag === 'Hero' && selectedFile.destination._tag !== 'Hero' && EditorState.isPendingHero(files, selectedFile.id),
                                })),
                            },
                            onEmit: {
                                Picked: ({ id }) => {
                                    const target = findTarget(id);
                                    return target === undefined ? undefined : onFileDestination(selectedFile.id, target);
                                },
                            },
                        })
                      : h.p.class('hint').children(Labels.joinDetails(['Destination', targets.find((option) => option.id === EditorState.destinationKey(selectedFile.destination))?.label ?? 'Removed entry', selectedFile.status === 'done' ? 'Uploaded' : 'Locked after processing starts'])),
              ),
        h.div.class('uploads').children(
            h.p.class('hint').children(
                Labels.joinDetails([
                    Labels.format.list(
                        Asset.mediaTypes.map((type) => type.slice(type.indexOf('/') + 1).toUpperCase()),
                        'disjunction',
                    ),
                    `Up to ${Labels.format.bytes(uploadLimit)} per file`,
                ]),
            ),
            FileDrop(h, {
                key: 'portfolio-file-drop',
                props: { accept: [...Asset.mediaTypes], multiple: true, maxSize: uploadLimit },
                onEmit: {
                    Picked: ({ files: picked }) => onPicked(picked),
                    Rejected: ({ reason, files: rejected }) => onRejected(reason, rejected),
                },
                view: (drop) =>
                    drop.root(h.div.class('file-drop').attr('data-filled', `${files.length > 0}`)).children(h.p.class('hint').children(drop.dragOver ? 'Drop files to add to queue' : 'Drop files here or choose files from device'), drop.trigger(h.button.class('button', 'button-outline')).children('Choose files')),
            }),
            files.length > 0
                ? h.div.class('upload-queue').children(
                      h.div.class('actions').children(
                          queuedCount > 0
                              ? Button(h, { onPress: onStartAll })
                                    .class('button')
                                    .children(`Upload ${Labels.format.count(queuedCount, { one: 'file', other: 'files' })}`)
                              : undefined,
                          files.some(({ status }) => status === 'done') ? Button(h, { onPress: onClearDone }).class('button', 'button-ghost').children('Done') : undefined,
                      ),
                      h.ul.class('upload-list').children(
                          files.map((item) =>
                              h.li
                                  .key(item.id)
                                  .class('upload-row')
                                  .attr('data-status', item.status)
                                  .children(
                                      h.div
                                          .class('upload-meta')
                                          .children(h.span.class('asset-name').children(item.name), h.span.class('meta-line').children(Labels.joinDetails([Labels.format.bytes(ByteSize.bytes(item.size)), targets.find((option) => option.id === EditorState.destinationKey(item.destination))?.label ?? 'Removed entry']))),
                                      Progress(h, {
                                          key: `progress-${item.id}`,
                                          props: { value: progressValue(item), valueText: statusText(item) },
                                          view: (progress) =>
                                              progress.root(h.div.class('upload-progress').attr('aria-label', `${item.name} upload progress`)).children(progress.value(h.span.class('meta-line')), progress.track(h.div.class('upload-progress-track')).children(progress.indicator(h.div.class('upload-progress-fill')))),
                                      }),
                                      h.div.class('actions').children(
                                          item.status === 'failed'
                                              ? Button(h, { onPress: onRetry(item.id) })
                                                    .class('button', 'button-outline')
                                                    .children('Retry')
                                              : undefined,
                                          item.status === 'queued' || item.status === 'failed' || item.status === 'done'
                                              ? Button(h, { onPress: onRemove(item.id) })
                                                    .class('button', 'button-ghost')
                                                    .children('Remove')
                                              : undefined,
                                      ),
                                  ),
                          ),
                      ),
                  )
                : undefined,
            notices.map((text) => h.p.key(text).class('hint').attr('role', 'alert').children(text)),
            documents.length > 0
                ? ActionMenu(h, {
                      key: 'choose-uploaded-sheets',
                      props: {
                          label: 'Choose uploaded sheets',
                          items: documents.map(({ value, label }) => ({ value, label })),
                          triggerClass: 'menu-trigger',
                          positionerClass: 'popup-positioner',
                          popupClass: 'popup-surface',
                          itemClass: 'popup-item',
                      },
                      onEmit: {
                          Picked: ({ value }) => {
                              const chosen = documents.find((doc) => doc.value === value);
                              return chosen === undefined ? undefined : onPlace(chosen.entryId, chosen.assetId);
                          },
                      },
                  })
                : undefined,
            h.p.class('hint').children('Images and videos place directly. Choose PDF sheets after upload'),
            pending.length > 0 ? h.p.class('hint').children('Keep tab open until uploads finish. Closing editor is safe') : undefined,
            h.p.class('hint').children('Publishing any sheet makes whole PDF public'),
            h.details.class('hint').children(h.summary('Upload guidance'), h.p('File destinations retargets queued files until processing starts'), h.p('Done clears queue. Uploaded files stay in library'), h.p('Export CAD and BIM files as PDF or images')),
        ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploads };
