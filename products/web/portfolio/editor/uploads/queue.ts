import { ActionMenu } from '@rasm/web-ui/actions/menu';
import { FeedbackProgress } from '@rasm/web-ui/feedback/progress';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputSelect } from '@rasm/web-ui/input/select';
import type { Localized } from '@rasm/web-ui/localized';
import { Array, ByteSize, HashMap, Option, Result, String, Struct } from 'effect';
import { Mime } from 'effect/http';
import { Button, FileDrop } from 'effect/ui/kit';
import { EditorMessage } from '#/editor/message';
import { EditorState } from '#/editor/state';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const uploadProgress = EditorState.UploadStatus.match({
    Queued: () => ({ value: 0, text: 'Queued' }),
    Waiting: () => ({ value: 0, text: 'Waiting for other uploads' }),
    Converting: ({ progress }) => ({ value: progress * 100, text: `Converting ${Math.round(progress * 100)}%` }),
    Reading: () => ({ value: null, text: 'Reading file…' }),
    Uploading: ({ uploaded, total }) => {
        const value = ByteSize.isZero(total) ? null : Math.min(100, (ByteSize.toNumberUnsafe(uploaded) / ByteSize.toNumberUnsafe(total)) * 100);
        return { value, text: value === null ? 'Uploading…' : `Uploading ${Math.round(value)}%` };
    },
    Saving: () => ({ value: null, text: 'Saving file…' }),
    Done: () => ({ value: 100, text: 'Uploaded' }),
    Failed: ({ message }) => ({ value: 0, text: message, tone: 'danger' as const }),
});

const UploadQueue = (
    h: Localized<typeof EditorMessage.Type>,
    options: { readonly assets: typeof Asset.Library.Service; readonly entries: Portfolio['entries']; readonly destination: typeof EditorState.UploadDestination.Type; readonly files: readonly (typeof EditorState.UploadItem.Type)[]; readonly notices: readonly string[]; readonly selectedId: string | null },
) => {
    const { assets, entries, destination, files, notices, selectedId } = options;
    const targets: readonly { readonly value: typeof EditorState.UploadDestination.Type; readonly label: string }[] = [
        { value: EditorState.UploadDestination.cases.Library.make({}), label: 'Library' },
        { value: EditorState.UploadDestination.cases.Hero.make({}), label: 'Hero (one file)' },
        ...entries.map((entry) => ({ value: EditorState.UploadDestination.cases.Entry.make({ id: entry.id }), label: Labels.joinDetails([Portfolio.Entry.label(entry), String.capitalize(entry.kind)]) })),
    ];
    const DestinationInput = targets.length > 3 ? InputSelect : InputChoice;
    const labels = HashMap.fromIterable(targets.map(({ value, label }) => [value, label] as const));
    const labelOf = (target: typeof EditorState.UploadDestination.Type) => Option.getOrElse(HashMap.get(labels, target), () => 'Removed entry');
    const queuedCount = Array.countBy(files, ({ status }) => EditorState.UploadStatus.guards.Queued(status));
    const entriesById = new Map(entries.map((entry) => [entry.id, entry]));
    const documents = Array.filterMap(files, ({ id, status, destination: target }) => {
        const asset = EditorState.UploadStatus.guards.Done(status) ? assets[id] : undefined;
        const entry = target._tag === 'Entry' ? entriesById.get(target.id) : undefined;
        return asset?.kind === 'pdf' && entry !== undefined ? Result.succeed({ id: `${entry.id}-${asset.id}`, label: Labels.joinDetails([asset.name, Portfolio.Entry.label(entry)]), message: EditorMessage.OpenedPicker({ entryId: entry.id, assetId: asset.id }) }) : Result.failVoid;
    });
    const selectedFile = files.find((item) => item.id === selectedId);
    return [
        DestinationInput(h, { key: 'upload-destination', label: 'Destination for new files', value: destination, options: targets, onCommit: (target) => EditorMessage.SetUploadDestination({ destination: target }) }),
        Array.isReadonlyArrayNonEmpty(files) &&
            ActionMenu(h, { key: 'file-destinations-menu', label: 'File destinations', trigger: h.button.class('button', 'button-outline').children('File destinations'), actions: files.map(({ id, file }) => ({ id, label: file.name, message: EditorMessage.SelectedUploadItem({ id }) })) }),
        selectedFile === undefined
            ? undefined
            : h.div(
                  h.p.class('file-name', 'hint').children(selectedFile.file.name),
                  EditorState.UploadStatus.guards.Queued(selectedFile.status)
                      ? DestinationInput(h, {
                            key: `dest-${selectedFile.id}`,
                            label: 'File destination',
                            value: selectedFile.destination,
                            options: targets.map((option) => ({ ...option, disabled: option.value._tag === 'Hero' && selectedFile.destination._tag !== 'Hero' && EditorState.isPendingHero(files, selectedFile.id) })),
                            onCommit: (target) => EditorMessage.SetFileDestination({ id: selectedFile.id, destination: target }),
                        })
                      : h.p.class('hint').children(Labels.joinDetails(['Destination', labelOf(selectedFile.destination), EditorState.UploadStatus.guards.Done(selectedFile.status) ? 'Uploaded' : 'Locked after processing starts'])),
              ),
        h.div
            .class('uploads')
            .attr('data-stack', 'xs')
            .children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.list(Array.getSomes(Array.map(Asset.acceptedTypes, (type) => Mime.getExtension(type))).map(String.toUpperCase), { type: 'disjunction' }), `Up to ${Labels.format.bytes(Asset.maxSize)} per file`])),
                FileDrop(h, {
                    key: 'portfolio-file-drop',
                    props: { accept: [...Asset.acceptedTypes], multiple: true, maxSize: Asset.maxSize },
                    onEmit: { Picked: ({ files: picked }) => EditorMessage.PickedUploadFiles({ files: picked }), Rejected: ({ reason, files: rejectedFiles }) => EditorMessage.RejectedUploadFiles({ reason, names: rejectedFiles.map(Struct.get('name')) }) },
                    view: (drop) =>
                        drop
                            .root(h.div.class('file-drop').attrs({ 'data-stack': 'xs', 'data-surface': 'panel' }))
                            .children(h.p.class('hint').children(drop.dragOver ? 'Drop files to add to queue' : 'Drop files here or choose files from device'), drop.trigger(h.button.class('button', 'button-outline')).children('Choose files')),
                }),
                files.length > 0
                    ? h.div.attr('data-stack', 'xs').children(
                          h.div.attr('data-row', '').children(
                              queuedCount > 0
                                  ? Button(h, { onPress: EditorMessage.StartedUploads({ retry: null }) })
                                        .class('button')
                                        .children(`Upload ${Labels.format.count(queuedCount, { one: 'file', other: 'files' })}`)
                                  : undefined,
                              files.some(({ status }) => EditorState.UploadStatus.guards.Done(status))
                                  ? Button(h, { onPress: EditorMessage.RemovedUploads({ id: null }) })
                                        .class('button', 'button-ghost')
                                        .children('Done')
                                  : undefined,
                          ),
                          h.ul.class('upload-list').children(
                              files.map((item) =>
                                  h.li
                                      .key(item.id)
                                      .class('upload-row')
                                      .attr('data-row', 'between')
                                      .children(
                                          h.div.class('upload-meta').children(h.span.class('asset-name', 'caption').children(item.file.name), h.span.class('meta', 'meta-line').children(Labels.joinDetails([Labels.format.bytes(ByteSize.bytes(item.file.size)), labelOf(item.destination)]))),
                                          h.div.class('upload-progress').children(FeedbackProgress(h, { label: `${item.file.name} upload progress`, labels: 'value', maximum: 100, ...uploadProgress(item.status) })),
                                          h.div.attr('data-row', '').children(
                                              EditorState.UploadStatus.guards.Failed(item.status)
                                                  ? Button(h, { onPress: EditorMessage.StartedUploads({ retry: item.id }) })
                                                        .class('button', 'button-outline')
                                                        .children('Retry')
                                                  : undefined,
                                              EditorState.canRemove(item.status)
                                                  ? Button(h, { onPress: EditorMessage.RemovedUploads({ id: item.id }) })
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
                Array.isReadonlyArrayNonEmpty(documents) && ActionMenu(h, { key: 'choose-uploaded-sheets', label: 'Choose uploaded sheets', trigger: h.button.class('button', 'button-outline').children('Choose uploaded sheets'), actions: documents }),
                h.p.class('hint').children('Images and videos place directly. Choose PDF sheets after upload'),
                files.some(EditorState.isPendingUpload) ? h.p.class('hint').children('Keep tab open until uploads finish. Closing editor is safe') : undefined,
                h.p.class('hint').children('Publishing any sheet makes whole PDF public'),
                h.details.class('hint').children(h.summary('Upload guidance'), h.p('File destinations retargets queued files until processing starts'), h.p('Done clears queue. Uploaded files stay in library'), h.p('Export CAD and BIM files as PDF or images')),
            ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UploadQueue };
