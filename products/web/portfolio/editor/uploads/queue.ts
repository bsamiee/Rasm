import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Choice } from '@rasm/web-ui/form/choice';
import { Array, ByteSize, Function, Option, Record, Result, Schema, String, Struct } from 'effect';
import { Mime } from 'effect/http';
import type { Html } from 'effect/ui/html';
import { Button, FileDrop, type FileDropRejectReason, Progress } from 'effect/ui/kit';
import { EditorState } from '#/editor/state';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const uploadProgress = EditorState.UploadStatus.match({
    Queued: () => ({ value: 0, valueText: 'Queued' }),
    Reading: () => ({ value: null, valueText: 'Reading file…' }),
    Uploading: ({ uploaded, total }) => {
        const percent = ByteSize.isZero(total) ? null : (ByteSize.toNumberUnsafe(uploaded) / ByteSize.toNumberUnsafe(total)) * 100;
        return percent === null ? { value: null, valueText: 'Uploading…' } : { value: Math.min(100, percent), valueText: `Uploading ${Math.round(percent)}%` };
    },
    Saving: () => ({ value: null, valueText: 'Saving file…' }),
    Done: () => ({ value: 100, valueText: 'Uploaded' }),
    Failed: ({ message }) => ({ value: 0, valueText: message }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UploadMenu = ActionMenu.of(EditorState.UploadItem);

const SheetsMenu = ActionMenu.of(Schema.Struct({ entry: Portfolio.Entry.fields.id, asset: Asset.Id }));

const DestinationChoice = Choice.of(EditorState.UploadDestination);

const Uploads = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: typeof Asset.Library.Service;
        readonly entries: readonly (typeof Portfolio.Entry)['Type'][];
        readonly destination: typeof EditorState.UploadDestination.Type;
        readonly files: readonly (typeof EditorState.UploadItem.Type)[];
        readonly notices: readonly string[];
        readonly selectedId: string | null;
        readonly onDestination: (target: typeof EditorState.UploadDestination.Type) => Msg;
        readonly onSelectFile: (id: string | null) => Msg;
        readonly onFileDestination: (id: string, target: typeof EditorState.UploadDestination.Type) => Msg;
        readonly onPicked: (files: readonly File[]) => Msg;
        readonly onRejected: (reason: FileDropRejectReason, files: readonly File[]) => Msg;
        readonly onStartAll: Msg;
        readonly onRetry: (id: string) => Msg;
        readonly onRemove: (id: string) => Msg;
        readonly onClearDone: Msg;
        readonly onPlace: (entryId: (typeof Portfolio.Entry)['Type']['id'], assetId: typeof Asset.Id.Type) => Msg;
    },
) => {
    const { assets, entries, destination, files, notices, selectedId, onDestination, onSelectFile, onFileDestination, onPicked, onRejected, onStartAll, onRetry, onRemove, onClearDone, onPlace } = options;
    const targets = Array.make(
        { value: EditorState.UploadDestination.cases.Library.make({}), label: 'Library' },
        { value: EditorState.UploadDestination.cases.Hero.make({}), label: 'Hero (one file)' },
        ...entries.map((entry) => ({ value: EditorState.UploadDestination.cases.Entry.make({ id: entry.id }), label: Labels.joinDetails([Labels.entryTitle(entry), String.capitalize(entry.kind)]) })),
    );
    const control = targets.length > 3 ? 'select' : 'radios';
    const byId = Record.fromIterableWith(targets, (option) => [EditorState.destinationKey(option.value), option]);
    const labelOf = (target: typeof EditorState.UploadDestination.Type) => Option.match(Record.get(byId, EditorState.destinationKey(target)), { onNone: () => 'Removed entry', onSome: Struct.get('label') });
    const queuedCount = files.filter(({ status }) => EditorState.UploadStatus.guards.Queued(status)).length;
    const documents = Array.filterMap(files, ({ status, destination: target }) => {
        const asset = EditorState.UploadStatus.guards.Done(status) ? assets[status.asset] : undefined;
        const entry = entries.find((candidate) => target._tag === 'Entry' && candidate.id === target.id);
        return Asset.guards.pdf(asset) && entry !== undefined ? Result.succeed({ value: { entry: entry.id, asset: asset.id }, label: Labels.joinDetails([asset.name, Labels.entryTitle(entry)]) }) : Result.failVoid;
    });
    const selectedFile = selectedId === null ? undefined : files.find((item) => item.id === selectedId);
    return [
        DestinationChoice(h, {
            key: 'upload-destination',
            props: { label: 'Destination for new files', control, value: destination, options: targets },
            onEmit: { Changed: ({ value }) => onDestination(value) },
        }),
        Array.isReadonlyArrayNonEmpty(files) &&
            UploadMenu(h, {
                key: 'file-destinations-menu',
                props: { label: 'File destinations', items: Array.map(files, (item) => ({ value: item, label: item.file.name })) },
                onEmit: { Picked: ({ value }) => onSelectFile(value.id) },
            }),
        selectedFile === undefined
            ? undefined
            : h.div(
                  h.p.class('file-name', 'hint').children(selectedFile.file.name),
                  EditorState.UploadStatus.guards.Queued(selectedFile.status)
                      ? DestinationChoice(h, {
                            key: `dest-${selectedFile.id}`,
                            props: {
                                label: 'File destination',
                                control,
                                value: selectedFile.destination,
                                options: Array.map(targets, (option) => ({ ...option, disabled: option.value._tag === 'Hero' && selectedFile.destination._tag !== 'Hero' && EditorState.isPendingHero(files, selectedFile.id) })),
                            },
                            onEmit: { Changed: ({ value }) => onFileDestination(selectedFile.id, value) },
                        })
                      : h.p.class('hint').children(Labels.joinDetails(['Destination', labelOf(selectedFile.destination), EditorState.UploadStatus.guards.Done(selectedFile.status) ? 'Uploaded' : 'Locked after processing starts'])),
              ),
        h.div
            .class('uploads')
            .attr('data-stack', 'xs')
            .children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.list(Array.filterMap(Asset.mediaTypes, (type) => Result.fromOption(Mime.getExtension(type), Function.constVoid)).map(String.toUpperCase), 'disjunction'), `Up to ${Labels.format.bytes(Asset.limit)} per file`])),
                FileDrop(h, {
                    key: 'portfolio-file-drop',
                    props: { accept: [...Asset.mediaTypes], multiple: true, maxSize: Asset.limit },
                    onEmit: {
                        Picked: ({ files: picked }) => onPicked(picked),
                        Rejected: ({ reason, files: rejected }) => onRejected(reason, rejected),
                    },
                    view: (drop) =>
                        drop
                            .root(h.div.class('file-drop').attrs({ 'data-stack': 'xs', 'data-surface': 'panel' }))
                            .children(h.p.class('hint').children(drop.dragOver ? 'Drop files to add to queue' : 'Drop files here or choose files from device'), drop.trigger(h.button.class('button', 'button-outline')).children('Choose files')),
                }),
                files.length > 0
                    ? h.div.attr('data-stack', 'xs').children(
                          h.div.attr('data-row', '').children(
                              queuedCount > 0
                                  ? Button(h, { onPress: onStartAll })
                                        .class('button')
                                        .children(`Upload ${Labels.format.count(queuedCount, { one: 'file', other: 'files' })}`)
                                  : undefined,
                              files.some(({ status }) => EditorState.UploadStatus.guards.Done(status)) ? Button(h, { onPress: onClearDone }).class('button', 'button-ghost').children('Done') : undefined,
                          ),
                          h.ul.class('upload-list').children(
                              files.map((item) =>
                                  h.li
                                      .key(item.id)
                                      .class('upload-row')
                                      .attr('data-row', 'between')
                                      .children(
                                          h.div.class('upload-meta').children(h.span.class('asset-name', 'caption').children(item.file.name), h.span.class('meta', 'meta-line').children(Labels.joinDetails([Labels.format.bytes(ByteSize.bytes(item.file.size)), labelOf(item.destination)]))),
                                          Progress(h, {
                                              key: `progress-${item.id}`,
                                              props: uploadProgress(item.status),
                                              view: (progress) =>
                                                  progress
                                                      .root(h.div.class('upload-progress').attr('aria-label', `${item.file.name} upload progress`))
                                                      .children(progress.value(h.span.class('meta', 'meta-line').attr('data-progress-value', '')), progress.track(h.div.attr('data-progress-track', '')).children(progress.indicator(h.div.attr('data-progress-indicator', '')))),
                                          }),
                                          h.div.attr('data-row', '').children(
                                              EditorState.UploadStatus.guards.Failed(item.status)
                                                  ? Button(h, { onPress: onRetry(item.id) })
                                                        .class('button', 'button-outline')
                                                        .children('Retry')
                                                  : undefined,
                                              EditorState.UploadStatus.isAnyOf(['Queued', 'Failed', 'Done'])(item.status)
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
                Array.isReadonlyArrayNonEmpty(documents) &&
                    SheetsMenu(h, {
                        key: 'choose-uploaded-sheets',
                        props: { label: 'Choose uploaded sheets', items: documents },
                        onEmit: { Picked: ({ value }) => onPlace(value.entry, value.asset) },
                    }),
                h.p.class('hint').children('Images and videos place directly. Choose PDF sheets after upload'),
                files.some(EditorState.isPendingUpload) ? h.p.class('hint').children('Keep tab open until uploads finish. Closing editor is safe') : undefined,
                h.p.class('hint').children('Publishing any sheet makes whole PDF public'),
                h.details.class('hint').children(h.summary('Upload guidance'), h.p('File destinations retargets queued files until processing starts'), h.p('Done clears queue. Uploaded files stay in library'), h.p('Export CAD and BIM files as PDF or images')),
            ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploads };
