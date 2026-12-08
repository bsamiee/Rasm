import '#/editor/editor.css';
import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Icon } from '@rasm/web-ui/icon';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { ConfirmDialog } from '@rasm/web-ui/overlay/confirm-dialog';
import { Array, Effect, Match, Optic, Option, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Command, Mount, type Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button, Dialog, FileDropRejectReason, Form, FormFocusInvalid, Tabs, Toolbar } from 'effect/ui/kit';
import { ArrowLeft, X } from 'lucide';
import { Compositions } from '#/editor/compositions';
import { Entries } from '#/editor/entries';
import { Library } from '#/editor/library';
import { PlaceFile } from '#/editor/place-file';
import { Profile } from '#/editor/profile';
import { RequestAlert } from '#/editor/request-alert';
import { EditorState } from '#/editor/state';
import { UploadRecovery } from '#/editor/upload-recovery';
import { Uploader } from '#/editor/uploader';
import { Uploads } from '#/editor/uploads';
import { Labels } from '#/media/labels';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Composition, Entry, Portfolio } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORM_ID = 'portfolio-draft-form';
const UPLOADS_HINT_ID = 'portfolio-pending-uploads';

// --- [MODELS] --------------------------------------------------------------------------

const SaveRef = Html.ref('EditorSave', 'button');
const CreateRef = Html.ref('EditorCreate', 'button');
const HeadingRef = Html.ref('EditorHeading', 'h3');
const TitleRef = Html.ref('EditorTitle', 'input');
const ComposingRef = Html.ref('EditorComposing', 'div');
const FormRef = Html.ref('EditorForm', 'form');
const HeroHeadingRef = Html.ref('EditorHeroHeading', 'h3');
const FilesRef = Html.ref('EditorFiles', 'div');
const FileDetailRef = Html.ref('EditorFileDetail', 'h4');

const EditorProps = Schema.Struct({
    open: Schema.Boolean,
    popupId: Schema.String,
});

class EditorModel extends Schema.Opaque<EditorModel>()(
    Schema.Struct({
        document: EditorState.DraftLoad,
        workspace: EditorState.Workspace,
        tab: EditorState.Tab,
        entryDetailsOpen: Schema.Boolean,
        chosenAsset: Schema.NullOr(Asset.Id),
        busy: Schema.NullOr(Schema.Literals(['saving', 'reloading', 'deleting'])),
        pendingPublish: Schema.Boolean,
        saveResult: Schema.NullOr(Schema.Struct({ publish: Schema.Boolean })),
        saveError: Schema.NullOr(EditorState.SaveDraftOutcome.cases.Failed),
        reloadError: Schema.NullOr(EditorState.RequestError),
        deleteError: Schema.NullOr(EditorState.RequestError),
        recovery: EditorState.RecoveryLoad,
        discarding: Schema.Boolean,
        discardError: Schema.NullOr(EditorState.DiscardUploadOutcome.cases.Failed),
        uploadDestination: EditorState.UploadDestination,
        uploads: Schema.Array(EditorState.UploadItem),
        uploadNotices: Schema.Array(Schema.String),
        selectedUploadId: Schema.NullOr(Schema.String),
        selectedEntryIds: Schema.Array(Schema.String),
        selectedCompositionIds: Schema.Array(Schema.String),
        choosingComposition: Schema.Boolean,
    }),
) {}

const EditorMessage = UiSchema.TaggedEnum({
    OpenedDialog: {},
    RequestedClose: {},
    RetriedLoad: {},
    CompletedLoadDraft: { outcome: EditorState.DraftLoad },
    CompletedReloadDraft: { outcome: EditorState.DraftLoad },
    ArmedSubmit: { publish: Schema.Boolean },
    SubmittedForm: {},
    ConfirmedReplaceDraft: { revision: Schema.Natural },
    ConfirmedReloadDraft: {},
    CompletedSaveDraft: { outcome: EditorState.SaveDraftOutcome },
    ClickedPreview: {},
    SelectedTab: { tab: EditorState.Tab },
    OpenedEntry: { entry: Entry.fields.id, composition: Schema.NullOr(Composition.fields.id) },
    ReturnedToEntries: { last: Schema.NullOr(Entry.fields.id) },
    OpenedPlace: { entry: Entry.fields.id, asset: Schema.NullOr(Asset.Id) },
    ChangedPlaceAsset: { asset: Schema.NullOr(Asset.Id) },
    AddedPlacedCompositions: { entry: Entry.fields.id, compositions: Composition.pipe(Schema.toType, Schema.Array) },
    CreatedEntry: { kind: Entry.fields.kind },
    ToggledEntrySelection: { id: Schema.String, checked: Schema.Boolean },
    ReorderedEntries: { from: Schema.Int, to: Schema.Int },
    MovedEntries: { movedIds: Schema.Array(Schema.String), targetId: Schema.String },
    RemovedEntries: { keys: Schema.Array(Schema.String) },
    ToggledEntryDetails: { open: Schema.Boolean },
    UpdatedEntryField: { entry: Entry.fields.id, key: EditorState.EntryField, value: Schema.String },
    UpdatedEntryKind: { entry: Entry.fields.id, kind: Entry.fields.kind },
    ClearedEntryCover: { entry: Entry.fields.id },
    ToggledChoosingComposition: {},
    SelectedComposition: { entry: Entry.fields.id, composition: Composition.fields.id },
    ToggledCompositionSelection: { id: Schema.String, checked: Schema.Boolean },
    ReorderedCompositions: { entry: Entry.fields.id, from: Schema.Int, to: Schema.Int },
    MovedCompositions: { entry: Entry.fields.id, movedIds: Schema.Array(Schema.String), targetId: Schema.String },
    UpdatedCompositions: { entry: Entry.fields.id, compositions: Composition.pipe(Schema.toType, Schema.Array) },
    SetHero: { placement: Placement.pipe(Schema.toType, Schema.NullOr) },
    SetEntryCover: { entry: Entry.fields.id, placement: Schema.toType(Placement) },
    UpdatedProfileField: { name: EditorState.ProfileField, value: Schema.String },
    RequestedChooseHero: {},
    RequestedUploadForEntry: { entry: Entry.fields.id },
    ChoseLibraryAsset: { id: Schema.NullOr(Asset.Id) },
    ConfirmedDeleteAsset: { id: Asset.Id },
    CompletedDeleteAsset: { outcome: EditorState.DeleteAssetOutcome },
    RefreshedRecovery: {},
    CompletedLoadRecovery: { outcome: EditorState.RecoveryLoad },
    ConfirmedDiscardUpload: { upload: Api.Recovery },
    CompletedDiscardUpload: { outcome: EditorState.DiscardUploadOutcome },
    SetUploadDestination: { destination: EditorState.UploadDestination },
    SelectedUploadItem: { id: Schema.NullOr(Schema.String) },
    SetFileDestination: { id: Schema.String, destination: EditorState.UploadDestination },
    PickedUploadFiles: { files: Schema.Array(EditorState.PickedFile) },
    RejectedUploadFiles: { reason: FileDropRejectReason, names: Schema.Array(Schema.String) },
    StartedAllUploads: {},
    RetriedUpload: { id: Schema.String },
    RemovedUpload: { id: Schema.String },
    ClearedCompletedUploads: {},
    ReceivedUploadEvent: { id: Schema.String, event: Uploader.Event },
    LocatedField: { path: Schema.Array(Schema.PropertyKey), snapshot: Schema.toType(Portfolio) },
    CompletedFocus: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const MountUnsavedGuard = Mount.makeStream('UnsavedGuard', { args: { dirty: Schema.Boolean } }, (_node: HTMLElement, initial, changes) =>
    changes.pipe(
        Stream.prepend([initial]),
        Stream.map(Struct.get('dirty')),
        Stream.changes,
        Stream.switchMap((dirty) =>
            dirty
                ? Stream.fromEffect(
                      Effect.callback<never>((_, signal) => {
                          globalThis.addEventListener(
                              'beforeunload',
                              (event) => {
                                  event.preventDefault();
                              },
                              { signal },
                          );
                      }),
                  )
                : Stream.empty,
        ),
    ),
);

const focusControl = <T extends HTMLElement>(ref: Renderer.Ref<T>) => HtmlCommand.focus(ref, () => EditorMessage.CompletedFocus());

const loadDraftCommand = () => Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedLoadDraft({ outcome }));
const loadRecoveryCommand = () => Command.map(EditorState.LoadRecovery.make({}), (outcome) => EditorMessage.CompletedLoadRecovery({ outcome }));
const saveDraftCommand = (args: Parameters<typeof EditorState.SaveDraft.make>[0]) => Command.map(EditorState.SaveDraft.make(args), (outcome) => EditorMessage.CompletedSaveDraft({ outcome }));
const uploadFileCommand = ({ id, file, destination }: typeof EditorState.UploadItem.Type) => Command.map(Uploader.UploadFile.make({ file, destination }), (event) => EditorMessage.ReceivedUploadEvent({ id, event }));

const editDraft = (model: EditorModel, update: (draft: typeof EditorState.Draft.Type) => typeof EditorState.Draft.Type): EditorModel => (EditorState.DraftLoad.guards.Loaded(model.document) ? { ...model, document: EditorState.DraftLoad.Loaded({ draft: update(model.document.draft) }) } : model);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Editor = Html.component({
    name: 'Editor',
    props: EditorProps,
    model: EditorModel,
    message: EditorMessage,
    reads: { site: SiteState.key },
}).make({
    init: ($) =>
        $.set({
            document: EditorState.DraftLoad.Loading(),
            workspace: EditorState.Workspace.cases.Entries.make({ last: null }),
            tab: 'entries' as const,
            entryDetailsOpen: false,
            chosenAsset: null,
            busy: null,
            pendingPublish: false,
            saveResult: null,
            saveError: null,
            reloadError: null,
            deleteError: null,
            recovery: EditorState.RecoveryLoad.Loading(),
            discarding: false,
            discardError: null,
            uploadDestination: EditorState.UploadDestination.cases.Library.make({}),
            uploads: [],
            uploadNotices: [],
            selectedUploadId: null,
            selectedEntryIds: [],
            selectedCompositionIds: [],
            choosingComposition: false,
        }).run(loadDraftCommand(), loadRecoveryCommand()),
    onPropsChange: (props, prev) => (props.open && !prev.open ? EditorMessage.OpenedDialog() : undefined),
    update: {
        OpenedDialog: ($) => (EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadRecoveryCommand(), loadDraftCommand()) : $.run(loadRecoveryCommand())),
        RequestedClose: ($) => ($.model.busy === null ? $.send(SiteState.key, SiteState.SharedMessage.ClosedEditor()) : $.model),
        RetriedLoad: ($) => $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand()),
        CompletedLoadDraft: ($, { outcome }) => $.evolve({ document: outcome }),
        CompletedReloadDraft: ($, { outcome }) =>
            EditorState.DraftLoad.matchOrElse(
                outcome,
                {
                    Loaded: () => $.evolve({ busy: null, reloadError: null, saveError: null, saveResult: null, document: outcome }).run(focusControl(SaveRef)),
                    Failed: ({ error }) => $.evolve({ busy: null, reloadError: error }),
                },
                () => $.model,
            ),
        ArmedSubmit: ($, { publish }) => $.evolve({ pendingPublish: publish }),
        SubmittedForm: ($) =>
            EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null
                ? $.evolve({ busy: 'saving' as const, pendingPublish: false, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets', 'revision']), publish: $.model.pendingPublish && !$.model.uploads.some(EditorState.isPendingUpload) }))
                : $.model,
        ConfirmedReplaceDraft: ($, { revision }) => (EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.evolve({ busy: 'saving' as const, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets']), revision, publish: false })) : $.model),
        ConfirmedReloadDraft: ($) => ($.model.busy !== null || $.model.uploads.some(EditorState.isPendingUpload) ? $.model : $.evolve({ busy: 'reloading' as const, reloadError: null }).run(Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedReloadDraft({ outcome })))),
        CompletedSaveDraft: ($, { outcome }) =>
            EditorState.SaveDraftOutcome.match(outcome, {
                Saved: ({ portfolio, assets, revision, publish }) => {
                    const updated = $.set(editDraft($.model, Struct.assign({ saved: portfolio, revision }))).evolve({ busy: null, saveError: null, saveResult: { publish } });
                    return publish ? updated.send(SiteState.key, SiteState.SharedMessage.PublishedRevised({ published: { portfolio, assets } })) : updated;
                },
                Failed: (failed) => {
                    const next = $.evolve({ busy: null, saveError: failed });
                    return EditorState.RequestError.guards.SchemaError(failed.error) && ErrorSummary.lines(failed.error.issue).some(({ path }) => Schema.is(EditorState.ProfileField)(path[0])) ? next.run(FormFocusInvalid.make({ ref: FormRef })) : next;
                },
            }),
        ClickedPreview: ($) => (EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.send(SiteState.key, SiteState.SharedMessage.SetPreview({ preview: Struct.pick($.model.document.draft, ['portfolio', 'assets']) })).send(SiteState.key, SiteState.SharedMessage.ClosedEditor()) : $.model),
        SelectedTab: ($, { tab }) => $.evolve({ tab }),
        OpenedEntry: ($, { entry, composition }) =>
            $.evolve({
                tab: 'entries' as const,
                workspace: EditorState.Workspace.cases.Entry.make({ entry, composition }),
                entryDetailsOpen: !EditorState.DraftLoad.guards.Loaded($.model.document) || $.model.document.draft.portfolio.entries.find((item) => item.id === entry)?.title === undefined,
                uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry }),
                selectedCompositionIds: [],
                choosingComposition: false,
            }).run(focusControl(HeadingRef)),
        ReturnedToEntries: ($, { last }) => $.evolve({ workspace: EditorState.Workspace.cases.Entries.make({ last }), selectedCompositionIds: [], choosingComposition: false }),
        OpenedPlace: ($, { entry, asset }) => $.evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Place.make({ entry, asset }), uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry }) }).run(focusControl(HeadingRef)),
        ChangedPlaceAsset: ($, { asset }) => ($.model.workspace._tag === 'Place' ? $.evolve({ workspace: { ...$.model.workspace, asset } }) : $.model),
        AddedPlacedCompositions: ($, { entry, compositions }) =>
            $.set(editDraft($.model, EditorState.updateEntry(entry, Struct.evolve({ compositions: Array.appendAll(compositions) }))))
                .evolve({ workspace: EditorState.Workspace.cases.Entry.make({ entry, composition: compositions[0]?.id ?? null }), tab: 'entries' as const })
                .run(focusControl(HeadingRef)),
        CreatedEntry: ($, { kind }) => {
            const created = Entry.make({ id: Entry.fields.id.make(SecureRandom.uuidV7Unsafe()), kind });
            return $.set(editDraft($.model, EditorState.updatePortfolio(Optic.id<Portfolio>().key('entries').modify(Array.append(created)))))
                .evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Entry.make({ entry: created.id, composition: null }), entryDetailsOpen: true, uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: created.id }) })
                .run(focusControl(TitleRef));
        },
        ToggledEntrySelection: ($, { id, checked }) => $.evolve({ selectedEntryIds: Reorderable.toggleSelection($.model.selectedEntryIds, id, checked) }),
        ReorderedEntries: ($, { from, to }) =>
            editDraft(
                $.model,
                EditorState.updatePortfolio(
                    Optic.id<Portfolio>()
                        .key('entries')
                        .modify((entries) => Reorderable.moveByIndex(entries, from, to)),
                ),
            ),
        MovedEntries: ($, { movedIds, targetId }) =>
            editDraft(
                $.model,
                EditorState.updatePortfolio(
                    Optic.id<Portfolio>()
                        .key('entries')
                        .modify((entries) => Reorderable.moveSelection(entries, movedIds, targetId)),
                ),
            ),
        RemovedEntries: ($, { keys }) => {
            const removed = new Set(keys);
            return $.set(
                editDraft(
                    $.model,
                    EditorState.updatePortfolio(
                        Optic.id<Portfolio>()
                            .key('entries')
                            .modify(Array.filter((candidate) => !removed.has(candidate.id))),
                    ),
                ),
            )
                .evolve({
                    uploadDestination: (destination) => (destination._tag === 'Entry' && removed.has(destination.id) ? EditorState.UploadDestination.cases.Library.make({}) : destination),
                    selectedEntryIds: Array.filter((id) => !removed.has(id)),
                })
                .run(focusControl(CreateRef));
        },
        ToggledEntryDetails: ($, { open }) => $.evolve({ entryDetailsOpen: open }),
        UpdatedEntryField: ($, { entry, key, value }) => editDraft($.model, EditorState.updateEntry(entry, Optic.replace(Optic.id<Entry>().optionalKey(key), EditorState.entered(value)))),
        UpdatedEntryKind: ($, { entry, kind }) => editDraft($.model, EditorState.updateEntry(entry, Struct.assign({ kind }))),
        ClearedEntryCover: ($, { entry }) => editDraft($.model, EditorState.updateEntry(entry, Struct.omit(['cover']))),
        ToggledChoosingComposition: ($) => $.evolve({ choosingComposition: (choosing) => !choosing }),
        SelectedComposition: ($, { entry, composition }) => $.evolve({ workspace: EditorState.Workspace.cases.Entry.make({ entry, composition }), choosingComposition: false }),
        ToggledCompositionSelection: ($, { id, checked }) => $.evolve({ selectedCompositionIds: Reorderable.toggleSelection($.model.selectedCompositionIds, id, checked) }),
        ReorderedCompositions: ($, { entry, from, to }) => editDraft($.model, EditorState.updateEntry(entry, Struct.evolve({ compositions: (items) => Reorderable.moveByIndex(items, from, to) }))),
        MovedCompositions: ($, { entry, movedIds, targetId }) => editDraft($.model, EditorState.updateEntry(entry, Struct.evolve({ compositions: (items) => Reorderable.moveSelection(items, movedIds, targetId) }))),
        UpdatedCompositions: ($, { entry, compositions }) => editDraft($.model, EditorState.updateEntry(entry, Struct.assign({ compositions }))),
        SetHero: ($, { placement }) => editDraft($.model, EditorState.updateHero(placement ?? undefined)),
        SetEntryCover: ($, { entry, placement }) => editDraft($.model, EditorState.updateEntry(entry, Struct.assign({ cover: placement }))),
        UpdatedProfileField: ($, { name, value }) => editDraft($.model, EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey(name), EditorState.entered(value)))),
        RequestedChooseHero: ($) => $.evolve({ uploadDestination: EditorState.UploadDestination.cases.Hero.make({}), tab: 'files' as const }),
        RequestedUploadForEntry: ($, { entry }) => $.evolve({ uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry }), tab: 'files' as const }),
        ChoseLibraryAsset: ($, { id }) => $.evolve({ chosenAsset: id }).run(focusControl(id === null ? FilesRef : FileDetailRef)),
        ConfirmedDeleteAsset: ($, { id }) => ($.model.busy === null ? $.evolve({ busy: 'deleting' as const, deleteError: null }).run(Command.map(EditorState.DeleteAsset.make({ id }), (outcome) => EditorMessage.CompletedDeleteAsset({ outcome }))) : $.model),
        CompletedDeleteAsset: ($, { outcome }) =>
            EditorState.DeleteAssetOutcome.match(outcome, {
                Deleted: ({ id }) => $.set(editDraft($.model, Struct.evolve({ assets: Record.remove(id) }))).evolve({ busy: null, deleteError: null, chosenAsset: (chosen) => (chosen === id ? null : chosen) }),
                Failed: ({ error }) => $.evolve({ busy: null, deleteError: error }).run(loadRecoveryCommand()),
            }),
        RefreshedRecovery: ($) => $.evolve({ recovery: EditorState.RecoveryLoad.Loading() }).run(loadRecoveryCommand()),
        CompletedLoadRecovery: ($, { outcome }) => $.evolve({ recovery: outcome }),
        ConfirmedDiscardUpload: ($, { upload }) => $.evolve({ discarding: true, discardError: null }).run(Command.map(EditorState.DiscardUpload.make({ upload }), (outcome) => EditorMessage.CompletedDiscardUpload({ outcome }))),
        CompletedDiscardUpload: ($, { outcome }) =>
            EditorState.DiscardUploadOutcome.match(outcome, {
                Discarded: ({ upload }) =>
                    $.set(upload.status === 'removing' ? editDraft($.model, Struct.evolve({ assets: Record.remove(upload.id) })) : $.model)
                        .evolve({ discarding: false, discardError: null })
                        .run(loadRecoveryCommand()),
                Failed: (failed) => $.evolve({ discarding: false, discardError: failed }),
            }),
        SetUploadDestination: ($, { destination }) => $.evolve({ uploadDestination: destination }),
        SelectedUploadItem: ($, { id }) => $.evolve({ selectedUploadId: id }),
        SetFileDestination: ($, { id, destination }) => $.evolve({ uploads: Array.map((item) => (item.id === id && EditorState.UploadStatus.guards.Queued(item.status) ? { ...item, destination } : item)) }),
        PickedUploadFiles: ($, { files }) => {
            const accepted = $.model.uploadDestination._tag === 'Hero' ? Array.take(files, EditorState.isPendingHero($.model.uploads) ? 0 : 1) : files;
            return $.evolve({
                uploads: Array.appendAll(accepted.map((file) => ({ id: SecureRandom.uuidV7Unsafe(), file, destination: $.model.uploadDestination, status: EditorState.UploadStatus.cases.Queued.make({}) }))),
                uploadNotices: accepted.length < files.length ? ['Finish or remove queued hero file first'] : [],
            });
        },
        RejectedUploadFiles: ($, { reason, names }) =>
            $.evolve({ uploadNotices: [`${Labels.format.list(names)}: ${({ 'file-too-large': `Exceeds ${Labels.format.bytes(Asset.limit)} limit`, 'invalid-type': 'Unsupported file type', 'too-many-files': 'Too many files selected' } satisfies Record<FileDropRejectReason, string>)[reason]}`] }),
        StartedAllUploads: ($) => {
            const queued = $.model.uploads.filter(({ status }) => EditorState.UploadStatus.guards.Queued(status));
            return Array.isReadonlyArrayEmpty(queued) ? $.model : $.evolve({ uploadNotices: [], uploads: Array.map((item) => (EditorState.UploadStatus.guards.Queued(item.status) ? { ...item, status: EditorState.UploadStatus.cases.Reading.make({}) } : item)) }).run(...queued.map(uploadFileCommand));
        },
        RetriedUpload: ($, { id }) =>
            Option.match(
                Array.findFirst($.model.uploads, (candidate) => candidate.id === id),
                {
                    onNone: () => $.model,
                    onSome: (item) => $.evolve({ uploads: Array.map((candidate) => (candidate.id === id ? { ...candidate, status: EditorState.UploadStatus.cases.Reading.make({}) } : candidate)) }).run(uploadFileCommand(item)),
                },
            ),
        RemovedUpload: ($, { id }) => {
            const next = $.evolve({ uploads: Array.filter((candidate) => candidate.id !== id), selectedUploadId: (selected) => (selected === id ? null : selected) });
            return $.model.uploads.some((candidate) => candidate.id === id && Option.isSome(EditorState.pendingAsset(candidate.status))) ? next.run(loadRecoveryCommand()) : next;
        },
        ClearedCompletedUploads: ($) => {
            const doneIds = new Set($.model.uploads.filter(({ status }) => EditorState.UploadStatus.guards.Done(status)).map(Struct.get('id')));
            return $.evolve({ uploads: Array.filter(({ id }) => !doneIds.has(id)), selectedUploadId: (selected) => (selected !== null && doneIds.has(selected) ? null : selected) });
        },
        ReceivedUploadEvent: ($, { id, event }) =>
            Uploader.Event.matchOrElse(
                event,
                {
                    Completed: ({ asset, compositions }) => {
                        const index = $.model.uploads.findIndex((item) => item.id === id);
                        const following = new Set($.model.uploads.slice(index + 1).flatMap(({ status }) => (EditorState.UploadStatus.guards.Done(status) ? status.compositions : [])));
                        return $.set(
                            Option.match(Array.get($.model.uploads, index), {
                                onNone: () => $.model,
                                onSome: ({ destination }) =>
                                    editDraft($.model, (current) => {
                                        const draft = { ...current, assets: Record.set(current.assets, asset.id, asset) };
                                        return EditorState.UploadDestination.match(destination, {
                                            Library: () => draft,
                                            Hero: () => EditorState.updateHero(Array.headNonEmpty(Placement.fromAsset(asset)))(draft),
                                            Entry: ({ id: entry }) =>
                                                EditorState.updateEntry(
                                                    entry,
                                                    Struct.evolve({
                                                        compositions: (held) =>
                                                            Array.flatten(
                                                                Array.intersperse(
                                                                    Array.span(held, (composition) => !following.has(composition.id)),
                                                                    compositions,
                                                                ),
                                                            ),
                                                    }),
                                                )(draft),
                                        });
                                    }),
                            }),
                        )
                            .evolve({ uploads: Array.map((item) => (item.id === id ? { ...item, status: EditorState.UploadStatus.cases.Done.make({ asset: asset.id, compositions: compositions.map(Struct.get('id')) }) } : item)) })
                            .run(loadRecoveryCommand());
                    },
                    Failed: ({ message }) => $.evolve({ uploads: Array.map((item) => (item.id === id ? { ...item, status: EditorState.UploadStatus.cases.Failed.make({ message, asset: Option.getOrNull(EditorState.pendingAsset(item.status)) }) } : item)) }).run(loadRecoveryCommand()),
                },
                (status) => $.evolve({ uploads: Array.map((item) => (item.id === id ? { ...item, status } : item)) }),
            ),
        LocatedField: ($, { path, snapshot }) => {
            const [first, second, third, fourth] = path;
            const composition = third === 'compositions' && Predicate.isNumber(fourth);
            return Option.match(Option.fromUndefinedOr(first === 'entries' && Predicate.isNumber(second) ? snapshot.entries[second] : undefined), {
                onSome: (found) =>
                    $.evolve({
                        tab: 'entries' as const,
                        workspace: EditorState.Workspace.cases.Entry.make({ entry: found.id, composition: composition ? (found.compositions[fourth]?.id ?? null) : null }),
                        entryDetailsOpen: (open) => open || third === 'title',
                        uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: found.id }),
                    }).run(
                        Match.value({ composition, title: third === 'title' }).pipe(
                            Match.when({ composition: true }, () => focusControl(ComposingRef)),
                            Match.when({ title: true }, () => focusControl(TitleRef)),
                            Match.orElse(() => focusControl(HeadingRef)),
                        ),
                    ),
                onNone: () =>
                    Match.value(first).pipe(
                        Match.when('entries', () => $.evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Entries.make({ last: null }) }).run(focusControl(CreateRef))),
                        Match.when('hero', () => $.evolve({ tab: 'profile' as const }).run(focusControl(HeroHeadingRef))),
                        Match.orElse(() => $.evolve({ tab: 'profile' as const }).run(FormFocusInvalid.make({ ref: FormRef }))),
                    ),
            });
        },
        CompletedFocus: ($) => $.model,
    },
    view: (h, model) => {
        const { open, popupId } = h.props;
        const working = model.busy !== null;
        const pendingCount = model.uploads.filter(EditorState.isPendingUpload).length;
        const entriesList = (draft: typeof EditorState.Draft.Type, last: Entry['id'] | null) => [
            h.div.class('actions').children(
                Button(h, { element: h.button.ref(CreateRef), onPress: EditorMessage.CreatedEntry({ kind: 'project' }) })
                    .class('button', 'button-outline')
                    .children('New project'),
                Button(h, { onPress: EditorMessage.CreatedEntry({ kind: 'study' }) })
                    .class('button', 'button-ghost')
                    .children('New study'),
            ),
            Entries.List(h, {
                entries: draft.portfolio.entries,
                selectedIds: model.selectedEntryIds,
                last,
                isLocked: (keys) => model.uploads.some((item) => EditorState.isPendingUpload(item) && item.destination._tag === 'Entry' && keys.has(item.destination.id)),
                onSelect: (id) => EditorMessage.OpenedEntry({ entry: id, composition: null }),
                onToggle: (id, checked) => EditorMessage.ToggledEntrySelection({ id, checked }),
                onReorder: (from, to) => EditorMessage.ReorderedEntries({ from, to }),
                onMove: (movedIds, targetId) => EditorMessage.MovedEntries({ movedIds, targetId }),
                onRemove: (keys) => EditorMessage.RemovedEntries({ keys }),
            }),
            Array.isReadonlyArrayEmpty(draft.portfolio.entries) ? h.p.class('panel-empty', 'hint').children('Create a project or study to add files') : undefined,
        ];
        return Dialog(h, {
            key: 'editor-dialog',
            props: { open, id: popupId, disablePointerDismissal: working },
            onEmit: {
                RequestedOpen: () => undefined,
                RequestedClose: () => EditorMessage.RequestedClose(),
                Settled: () => undefined,
            },
            view: (dialog) =>
                h.div.children(
                    dialog.portal(h.div)?.children(
                        dialog.backdrop(h.div.class('modal-backdrop')),
                        dialog.viewport(h.div.class('modal-viewport', 'editor-viewport')).children(
                            dialog
                                .popup(h.div.class('editor'))
                                .onMount(MountUnsavedGuard({ dirty: pendingCount > 0 || (EditorState.DraftLoad.guards.Loaded(model.document) && model.document.draft.portfolio !== model.document.draft.saved) }))
                                .children(
                                    h.header(
                                        dialog.title(h.h2).children('Portfolio editor', h.span.class('accent').children('.')),
                                        EditorState.DraftLoad.match(model.document, {
                                            Loading: () => dialog.description(h.p).children('Loading draft…'),
                                            Failed: () => dialog.description(h.p).children('Draft failed to load'),
                                            Loaded: () => undefined,
                                        }),
                                        dialog.close(h.button.class('icon-button').attrs({ 'aria-label': 'Close portfolio editor', disabled: working ? '' : undefined })).children(Icon(h, X, { size: 20 })),
                                    ),
                                    EditorState.DraftLoad.match(model.document, {
                                        Loading: () => undefined,
                                        Failed: ({ error }) => h.div.class('editor-failure').children(RequestAlert(h, { error }), Button(h, { onPress: EditorMessage.RetriedLoad() }).class('button').children('Try again')),
                                        Loaded: ({ draft }) => [
                                            h.div.class('draft-bar').children(
                                                Toolbar(h, {
                                                    key: 'draft-toolbar',
                                                    props: {
                                                        items: [
                                                            { value: 'save', disabled: working },
                                                            { value: 'preview', disabled: working },
                                                            { value: 'publish', disabled: working || pendingCount > 0 },
                                                        ],
                                                    },
                                                    view: (toolbar) =>
                                                        toolbar.root(h.div.class('draft-toolbar').attr('aria-label', 'Draft')).children(
                                                            toolbar
                                                                .button({ element: h.button.ref(SaveRef).class('button', 'button-ghost'), value: 'save' })
                                                                .attrs({ form: FORM_ID, type: 'submit', disabled: working ? '' : undefined })
                                                                .on('click', EditorMessage.ArmedSubmit({ publish: false }))
                                                                .children('Save draft'),
                                                            toolbar
                                                                .button({ element: h.button.class('button', 'button-ghost'), value: 'preview' })
                                                                .attrs({ type: 'button', disabled: working ? '' : undefined })
                                                                .on('click', EditorMessage.ClickedPreview())
                                                                .children('Preview draft'),
                                                            toolbar
                                                                .button({ element: h.button.class('button'), value: 'publish' })
                                                                .attrs({
                                                                    'aria-describedby': pendingCount > 0 ? UPLOADS_HINT_ID : undefined,
                                                                    form: FORM_ID,
                                                                    type: 'submit',
                                                                    disabled: working || pendingCount > 0 ? '' : undefined,
                                                                })
                                                                .on('click', EditorMessage.ArmedSubmit({ publish: true }))
                                                                .children('Publish'),
                                                        ),
                                                }),
                                                h.output(
                                                    Match.value({ busy: model.busy, dirty: draft.portfolio !== draft.saved, saved: model.saveResult }).pipe(
                                                        Match.when({ busy: 'reloading' }, () => 'Loading latest draft…'),
                                                        Match.when({ busy: 'saving' }, () => 'Saving…'),
                                                        Match.when({ dirty: true }, () => 'Unsaved draft'),
                                                        Match.when({ saved: { publish: true } }, () => 'Draft saved and published'),
                                                        Match.when({ saved: { publish: false } }, () => 'Draft saved. Published work unchanged'),
                                                        Match.orElse(() => 'Private draft'),
                                                    ),
                                                ),
                                                Option.match(Option.fromNullOr(model.saveError), {
                                                    onNone: () => undefined,
                                                    onSome: ({ error, portfolio }) =>
                                                        h.div(
                                                            RequestAlert(h, { error, onField: (path) => EditorMessage.LocatedField({ path, snapshot: portfolio }) }),
                                                            EditorState.RequestError.matchOrElse(
                                                                error,
                                                                {
                                                                    PreconditionFailed: ({ revision }) =>
                                                                        h.div.class('actions').children(
                                                                            ConfirmDialog(h, {
                                                                                key: 'confirm-reload-draft',
                                                                                props: {
                                                                                    ...Labels.confirmation,
                                                                                    description: 'Discards unsaved edits. Uploaded files stay in library. Edits stay if reload fails',
                                                                                    triggerLabel: 'Reload latest draft',
                                                                                    title: 'Reload latest draft',
                                                                                    confirmLabel: 'Reload latest draft',
                                                                                    disabled: working || pendingCount > 0,
                                                                                },
                                                                                onEmit: { Confirmed: () => EditorMessage.ConfirmedReloadDraft() },
                                                                            }),
                                                                            ConfirmDialog(h, {
                                                                                key: `confirm-replace-${revision}`,
                                                                                props: {
                                                                                    ...Labels.confirmation,
                                                                                    description: `Saves these edits over draft revision ${revision}. Published work changes on next publish`,
                                                                                    triggerLabel: 'Replace newer draft',
                                                                                    title: 'Replace newer draft',
                                                                                    confirmLabel: 'Replace newer draft',
                                                                                    disabled: working,
                                                                                },
                                                                                onEmit: { Confirmed: () => EditorMessage.ConfirmedReplaceDraft({ revision }) },
                                                                            }),
                                                                        ),
                                                                },
                                                                () => undefined,
                                                            ),
                                                        ),
                                                }),
                                                model.reloadError === null ? undefined : RequestAlert(h, { error: model.reloadError }),
                                                model.deleteError === null ? undefined : RequestAlert(h, { error: model.deleteError, conflict: 'Saved or published work uses file. Remove its placements and publish before deleting' }),
                                                pendingCount > 0
                                                    ? h.p.attr('id', UPLOADS_HINT_ID).children(
                                                          `${Labels.format.count(pendingCount, { one: 'file not uploaded', other: 'files not uploaded' })}. Upload or remove before publishing or reloading `,
                                                          Button(h, { onPress: EditorMessage.SelectedTab({ tab: 'files' }) })
                                                              .class('quiet-link')
                                                              .children('View uploads'),
                                                      )
                                                    : undefined,
                                            ),
                                            h.fieldset.attr('disabled', working ? '' : undefined).children(
                                                Tabs(h, {
                                                    key: 'editor-tabs',
                                                    props: {
                                                        value: model.tab,
                                                        tabs: [
                                                            { value: 'entries', disabled: working },
                                                            { value: 'files', disabled: working },
                                                            { value: 'profile', disabled: working, keepMounted: true },
                                                        ],
                                                    },
                                                    onEmit: { Selected: ({ value }) => (Schema.is(EditorState.Tab)(value) ? EditorMessage.SelectedTab({ tab: value }) : undefined) },
                                                    view: (tabs) =>
                                                        tabs.root(h.div.class('editor-tabs')).children(
                                                            tabs
                                                                .list(h.div.class('editor-tablist').attr('aria-label', 'Portfolio editing'))
                                                                .children(
                                                                    tabs.tab({ element: h.button.class('editor-tab'), value: 'entries' }).children('Projects and studies'),
                                                                    tabs.tab({ element: h.button.class('editor-tab'), value: 'files' }).children(pendingCount > 0 ? `Files (${pendingCount})` : 'Files'),
                                                                    tabs.tab({ element: h.button.class('editor-tab'), value: 'profile' }).children('Profile and hero'),
                                                                ),
                                                            tabs.panel({ element: h.div.class('editor-tabpanel'), value: 'entries' })?.children(
                                                                EditorState.Workspace.match(model.workspace, {
                                                                    Entries: ({ last }) => entriesList(draft, last),
                                                                    Place: (place) =>
                                                                        Option.match(
                                                                            Array.findFirst(draft.portfolio.entries, ({ id }) => id === place.entry),
                                                                            {
                                                                                onNone: () => entriesList(draft, null),
                                                                                onSome: (entry) => [
                                                                                    h.div.class('panel-heading').children(
                                                                                        h.h3
                                                                                            .ref(HeadingRef)
                                                                                            .attr('tabindex', '-1')
                                                                                            .children(`Add to ${Labels.entryTitle(entry)}`),
                                                                                        Button(h, { onPress: EditorMessage.OpenedEntry({ entry: entry.id, composition: null }) })
                                                                                            .class('button', 'button-ghost')
                                                                                            .children(Icon(h, ArrowLeft, { size: 16 }), 'Back to entry'),
                                                                                    ),
                                                                                    PlaceFile(h, {
                                                                                        key: `place-${entry.id}-${place.asset ?? 'none'}`,
                                                                                        props: { assets: draft.assets, assetId: place.asset },
                                                                                        onEmit: {
                                                                                            SelectedAsset: ({ assetId }) => EditorMessage.ChangedPlaceAsset({ asset: assetId }),
                                                                                            AddedCompositions: ({ compositions }) => EditorMessage.AddedPlacedCompositions({ entry: entry.id, compositions }),
                                                                                        },
                                                                                    }),
                                                                                ],
                                                                            },
                                                                        ),
                                                                    Entry: (opened) =>
                                                                        Option.match(
                                                                            Array.findFirst(draft.portfolio.entries, ({ id }) => id === opened.entry),
                                                                            {
                                                                                onNone: () => entriesList(draft, null),
                                                                                onSome: (entry) =>
                                                                                    h.div
                                                                                        .key(entry.id)
                                                                                        .class('entry-editor')
                                                                                        .children(
                                                                                            h.div.class('panel-heading').children(
                                                                                                h.h3.ref(HeadingRef).attr('tabindex', '-1').children(Labels.entryTitle(entry)),
                                                                                                Button(h, { onPress: EditorMessage.ReturnedToEntries({ last: entry.id }) })
                                                                                                    .class('button', 'button-ghost')
                                                                                                    .children('Back to entries'),
                                                                                            ),
                                                                                            Entries.Fields(h, {
                                                                                                entry,
                                                                                                detailsOpen: model.entryDetailsOpen,
                                                                                                titleRef: TitleRef,
                                                                                                onToggleDetails: (isOpen) => EditorMessage.ToggledEntryDetails({ open: isOpen }),
                                                                                                onField: (key, value) => EditorMessage.UpdatedEntryField({ entry: entry.id, key, value }),
                                                                                                onKind: (kind) => EditorMessage.UpdatedEntryKind({ entry: entry.id, kind }),
                                                                                                onClearCover: EditorMessage.ClearedEntryCover({ entry: entry.id }),
                                                                                            }),
                                                                                            Compositions(h, {
                                                                                                assets: draft.assets,
                                                                                                entry,
                                                                                                selected: opened.composition,
                                                                                                selectedIds: model.selectedCompositionIds,
                                                                                                choosing: model.choosingComposition,
                                                                                                editorRef: ComposingRef,
                                                                                                onToggleChoosing: EditorMessage.ToggledChoosingComposition(),
                                                                                                onSelect: (composition) => EditorMessage.SelectedComposition({ entry: entry.id, composition }),
                                                                                                onUpload: EditorMessage.RequestedUploadForEntry({ entry: entry.id }),
                                                                                                onPlace: EditorMessage.OpenedPlace({ entry: entry.id, asset: null }),
                                                                                                onToggle: (id, checked) => EditorMessage.ToggledCompositionSelection({ id, checked }),
                                                                                                onReorder: (from, to) => EditorMessage.ReorderedCompositions({ entry: entry.id, from, to }),
                                                                                                onMove: (movedIds, targetId) => EditorMessage.MovedCompositions({ entry: entry.id, movedIds, targetId }),
                                                                                                onUpdateCompositions: (compositions) => EditorMessage.UpdatedCompositions({ entry: entry.id, compositions }),
                                                                                                onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                                                                onUseCover: (placement) => EditorMessage.SetEntryCover({ entry: entry.id, placement }),
                                                                                            }),
                                                                                        ),
                                                                            },
                                                                        ),
                                                                }),
                                                            ),
                                                            tabs.panel({ element: h.div.class('editor-tabpanel'), value: 'files' })?.children(
                                                                Uploads(h, {
                                                                    assets: draft.assets,
                                                                    entries: draft.portfolio.entries,
                                                                    destination: model.uploadDestination,
                                                                    files: model.uploads,
                                                                    notices: model.uploadNotices,
                                                                    selectedId: model.selectedUploadId,
                                                                    onDestination: (destination) => EditorMessage.SetUploadDestination({ destination }),
                                                                    onSelectFile: (id) => EditorMessage.SelectedUploadItem({ id }),
                                                                    onFileDestination: (id, destination) => EditorMessage.SetFileDestination({ id, destination }),
                                                                    onPicked: (files) => EditorMessage.PickedUploadFiles({ files }),
                                                                    onRejected: (reason, files) => EditorMessage.RejectedUploadFiles({ reason, names: files.map(Struct.get('name')) }),
                                                                    onStartAll: EditorMessage.StartedAllUploads(),
                                                                    onRetry: (id) => EditorMessage.RetriedUpload({ id }),
                                                                    onRemove: (id) => EditorMessage.RemovedUpload({ id }),
                                                                    onClearDone: EditorMessage.ClearedCompletedUploads(),
                                                                    onPlace: (entry, asset) => EditorMessage.OpenedPlace({ entry, asset }),
                                                                }),
                                                                UploadRecovery(h, {
                                                                    recovery: model.recovery,
                                                                    discarding: model.discarding,
                                                                    discardError: model.discardError,
                                                                    queued: model.uploads,
                                                                    onRefresh: EditorMessage.RefreshedRecovery(),
                                                                    onDiscard: (upload) => EditorMessage.ConfirmedDiscardUpload({ upload }),
                                                                }),
                                                                Library(h, {
                                                                    assets: draft.assets,
                                                                    portfolio: draft.portfolio,
                                                                    published: h.reads.site.published.portfolio,
                                                                    chosenId: model.chosenAsset,
                                                                    filesRef: FilesRef,
                                                                    detailRef: FileDetailRef,
                                                                    onChoose: (id) => EditorMessage.ChoseLibraryAsset({ id }),
                                                                    onPlace: (entry, asset) => EditorMessage.OpenedPlace({ entry, asset }),
                                                                    onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                                    onDelete: (id) => EditorMessage.ConfirmedDeleteAsset({ id }),
                                                                }),
                                                            ),
                                                            tabs.panel({ element: h.div.class('editor-tabpanel'), value: 'profile' })?.children(
                                                                Form(h, {
                                                                    key: 'draft-form',
                                                                    onEmit: { Submitted: () => EditorMessage.SubmittedForm() },
                                                                    view: (form) =>
                                                                        form.root(h.form.ref(FormRef).attr('id', FORM_ID)).children(
                                                                            ...Profile(h, {
                                                                                portfolio: draft.portfolio,
                                                                                assets: draft.assets,
                                                                                issue: Option.fromNullOr(model.saveError).pipe(Option.map(Struct.get('error')), Option.filter(EditorState.RequestError.guards.SchemaError), Option.map(Struct.get('issue'))),
                                                                                heroHeadingRef: HeroHeadingRef,
                                                                                onField: (name, value) => EditorMessage.UpdatedProfileField({ name, value }),
                                                                                onHero: (placement) => EditorMessage.SetHero({ placement: placement ?? null }),
                                                                                onChooseHero: EditorMessage.RequestedChooseHero(),
                                                                            }),
                                                                        ),
                                                                }),
                                                            ),
                                                        ),
                                                }),
                                            ),
                                        ],
                                    }),
                                ),
                        ),
                    ),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
