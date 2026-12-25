import '#/editor/panel.css';
import { Session } from '@rasm/web-hosting/auth/session';
import { Icon } from '@rasm/web-ui/display/icon';
import { FormField } from '@rasm/web-ui/form/field';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Overlay, OverlayConfirm } from '@rasm/web-ui/overlay/host';
import { Array, Function, Layer, Match, Optic, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Command, Component, type Renderer, Router, Subscription, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlSubscription } from 'effect/ui/html';
import { Button, FileDropRejectReason, Form, Tabs, Toolbar } from 'effect/ui/kit';
import { ArrowLeft } from 'lucide';
import { Compositions } from '#/editor/compositions';
import { Entries } from '#/editor/entries';
import { Library } from '#/editor/library';
import { PlaceFile } from '#/editor/place-file';
import { Profile } from '#/editor/profile';
import { RequestAlert } from '#/editor/request-alert';
import { EditorState } from '#/editor/state';
import { Uploads } from '#/editor/uploads/queue';
import { UploadRecovery } from '#/editor/uploads/recovery';
import { UploadFile } from '#/editor/uploads/upload-file';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const signOut = Labels.confirm('Sign out without saving', 'Edits stay on this device. Files not uploaded have to be added again');
const discard = Labels.confirm('Discard edits', 'Loads the saved draft. Uploaded files stay in library');
const reload = Labels.confirm('Reload', 'Discards unsaved edits. Uploaded files stay in library. Edits stay if reload fails');

const SaveRef = Html.ref('EditorSave', 'button');
const CreateRef = Html.ref('EditorCreate', 'button');
const EntryRowRef = Html.ref('EditorEntryRow', 'button');
const HeadingRef = Html.ref('EditorHeading', 'h3');
const EntryRef = Html.ref('EditorEntry', 'div');
const ComposingRef = Html.ref('EditorComposing', 'div');
const focusTitle = FormField.Focus.make({ ref: EntryRef, path: ['title'] });
const FormRef = Html.ref('EditorForm', 'form');
const HeroHeadingRef = Html.ref('EditorHeroHeading', 'h3');
const FilesRef = Html.ref('EditorFiles', 'div');
const FileDetailRef = Html.ref('EditorFileDetail', 'h4');

// --- [TYPES] ---------------------------------------------------------------------------

const EditorProps = Schema.Struct({ open: Schema.Boolean, popupId: Schema.String, published: Schema.toType(Portfolio) });

const EditorEvents = UiSchema.TaggedEnum({ Published: { published: Portfolio.Document }, Previewed: { preview: Portfolio.Document }, RequestedClose: {} });

const EditorModel = Schema.Struct({
    document: EditorState.DraftLoad,
    workspace: EditorState.Workspace,
    tab: EditorState.Tab,
    entryDetailsOpen: Schema.Boolean,
    chosenAsset: Schema.NullOr(Asset.Id),
    busy: Schema.NullOr(Schema.Literals(['saving', 'reloading', 'deleting'])),
    pendingPublish: Schema.Boolean,
    saveResult: Schema.NullOr(Schema.Boolean),
    saveError: Schema.NullOr(EditorState.SaveDraftOutcome.cases.Failed),
    reloadError: Schema.NullOr(EditorState.RequestError),
    deleteError: Schema.NullOr(EditorState.RequestError),
    recovery: EditorState.RecoveryLoad,
    discarding: Schema.Boolean,
    discardError: Schema.NullOr(EditorState.DiscardUploadOutcome.cases.Failed),
    uploadDestination: EditorState.UploadDestination,
    uploads: Schema.Array(EditorState.UploadItem),
    uploadNotices: Schema.Array(Schema.String),
    selectedUploadId: Schema.NullOr(Asset.Id),
    choosingComposition: Schema.Boolean,
    restored: Schema.Boolean,
    online: Schema.Boolean,
    leaving: Schema.Boolean,
});

const confirmedCases = {
    ConfirmedReplaceDraft: { revision: Schema.Natural },
    ConfirmedReloadDraft: {},
    ConfirmedSignOut: {},
    RemovedEntries: { keys: Schema.Array(Schema.String) },
    UpdatedCompositions: { entry: Portfolio.Entry.fields.id, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array) },
    ConfirmedDeleteAsset: { id: Asset.Id },
    ConfirmedDiscardUpload: { upload: Api.IncompleteUpload },
};

const ConfirmedAction = UiSchema.TaggedEnum(confirmedCases);

const EditorMessage = UiSchema.TaggedEnum({
    ...confirmedCases,
    Confirming: { prompt: OverlayConfirm.args, action: ConfirmedAction },
    OpenedDialog: {},
    RequestedClose: {},
    RetriedLoad: {},
    CompletedLoadDraft: { outcome: EditorState.DraftLoad },
    CompletedReloadDraft: { outcome: EditorState.DraftLoad },
    RestoredEdits: EditorState.RestoredEdits.fields,
    ChangedConnection: { online: Schema.Boolean },
    ArmedSubmit: { publish: Schema.Boolean },
    SubmittedForm: {},
    CompletedSaveDraft: { outcome: EditorState.SaveDraftOutcome },
    ClickedPreview: {},
    SelectedTab: { tab: EditorState.Tab },
    OpenedEntry: { entry: Portfolio.Entry.fields.id, composition: Schema.NullOr(Portfolio.Composition.fields.id) },
    ReturnedToEntries: { last: Schema.NullOr(Portfolio.Entry.fields.id) },
    OpenedPlace: { entry: Portfolio.Entry.fields.id, asset: Schema.NullOr(Asset.Id) },
    ChangedPlaceAsset: { asset: Schema.NullOr(Asset.Id) },
    AddedPlacedCompositions: { entry: Portfolio.Entry.fields.id, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array) },
    RequestedEntry: { kind: Portfolio.Entry.fields.kind },
    CreatedEntry: Struct.pick(Portfolio.Entry.fields, ['id', 'kind']),
    ReorderedEntries: { entries: Portfolio.Entry.pipe(Schema.toType, Schema.Array) },
    ToggledEntryDetails: { open: Schema.Boolean },
    UpdatedEntryField: { entry: Portfolio.Entry.fields.id, key: EditorState.EntryField, value: Schema.String },
    RequestedUnpair: { entry: Portfolio.Entry.fields.id, composition: Portfolio.Composition.fields.id },
    UnpairedComposition: { entry: Portfolio.Entry.fields.id, composition: Portfolio.Composition.fields.id, second: Portfolio.Composition.fields.id },
    UpdatedEntryKind: { entry: Portfolio.Entry.fields.id, kind: Portfolio.Entry.fields.kind },
    ClearedEntryCover: { entry: Portfolio.Entry.fields.id },
    ToggledChoosingComposition: {},
    SelectedComposition: { entry: Portfolio.Entry.fields.id, composition: Portfolio.Composition.fields.id },
    SetHero: { placement: Placement.pipe(Schema.toType, Schema.NullOr) },
    SetEntryCover: { entry: Portfolio.Entry.fields.id, placement: Schema.toType(Placement) },
    UpdatedProfileField: { name: EditorState.ProfileField, value: Schema.String },
    RequestedChooseHero: {},
    RequestedUploadForEntry: { entry: Portfolio.Entry.fields.id },
    ChoseLibraryAsset: { id: Schema.NullOr(Asset.Id) },
    CompletedDeleteAsset: { outcome: EditorState.DeleteAssetOutcome },
    RefreshedRecovery: {},
    CompletedLoadRecovery: { outcome: EditorState.RecoveryLoad },
    CompletedDiscardUpload: { outcome: EditorState.DiscardUploadOutcome },
    SetUploadDestination: { destination: EditorState.UploadDestination },
    SelectedUploadItem: { id: Schema.NullOr(Asset.Id) },
    SetFileDestination: { id: Asset.Id, destination: EditorState.UploadDestination },
    PickedUploadFiles: { files: Schema.Array(EditorState.UploadItem.fields.file) },
    RejectedUploadFiles: { reason: FileDropRejectReason, names: Schema.Array(Schema.String) },
    StartedAllUploads: {},
    RetriedUpload: { id: Asset.Id },
    RemovedUpload: { id: Asset.Id },
    ClearedCompletedUploads: {},
    ReceivedUploadEvent: { id: Asset.Id, event: UploadFile.Event },
    LocatedField: { path: FormField.Path, snapshot: Schema.toType(Portfolio) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTab = Schema.is(EditorState.Tab);

const warnOnUnload = Subscription.direct<null, never>('Editor.UnloadWarning', undefined, null, () => {
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    globalThis.addEventListener('beforeunload', warn);
    return () => globalThis.removeEventListener('beforeunload', warn);
});

const isUnsaved = ({ document, uploads }: typeof EditorModel.Type) => uploads.some(EditorState.isPendingUpload) || (EditorState.DraftLoad.guards.Loaded(document) && document.draft.portfolio !== document.draft.saved);

const focusControl = <T extends HTMLElement>(ref: Renderer.Ref<T>) => HtmlCommand.Focus.make({ ref }).pipe(Command.asNoop);

const loadDraftCommand = () => Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedLoadDraft({ outcome }));
const loadRecoveryCommand = () => Command.map(EditorState.LoadRecovery.make({}), (outcome) => EditorMessage.CompletedLoadRecovery({ outcome }));
const saveDraftCommand = (args: Parameters<typeof EditorState.SaveDraft.make>[0]) => Command.map(EditorState.SaveDraft.make(args), (outcome) => EditorMessage.CompletedSaveDraft({ outcome }));
const markUpload = (id: (typeof EditorState.UploadItem.Type)['id'], status: (previous: typeof EditorState.UploadStatus.Type) => typeof EditorState.UploadStatus.Type) => Array.map((item: typeof EditorState.UploadItem.Type) => (item.id === id ? { ...item, status: status(item.status) } : item));

const uploadFileCommand = ({ id, file, destination }: typeof EditorState.UploadItem.Type) => Command.map(UploadFile.make({ id, file, destination }), (event) => EditorMessage.ReceivedUploadEvent({ id, event }));

const editDraft = (model: typeof EditorModel.Type, update: (draft: typeof EditorState.Draft.Type) => typeof EditorState.Draft.Type): typeof EditorModel.Type => (EditorState.DraftLoad.guards.Loaded(model.document) ? { ...model, document: EditorState.DraftLoad.Loaded({ draft: update(model.document.draft) }) } : model);

const draftStatus = Match.type<{ readonly busy: (typeof EditorModel.Type)['busy']; readonly dirty: boolean; readonly online: boolean; readonly restored: boolean; readonly saved: (typeof EditorModel.Type)['saveResult'] }>().pipe(
    Match.when({ busy: 'reloading' }, () => 'Loading latest draft…'),
    Match.when({ busy: 'saving' }, () => 'Saving…'),
    Match.when({ dirty: true, restored: true }, () => 'Unsaved edits restored from this device'),
    Match.when({ dirty: true, online: false }, () => 'Unsaved draft. Browser is offline, edits stay on this device'),
    Match.when({ dirty: true }, () => 'Unsaved draft'),
    Match.when({ saved: true }, () => 'Draft saved and published'),
    Match.when({ saved: false }, () => 'Draft saved. Published work unchanged'),
    Match.orElse(() => 'Private draft'),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Panel = Html.component({ name: 'Editor', props: EditorProps, model: EditorModel, message: EditorMessage, events: EditorEvents, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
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
            choosingComposition: false,
            restored: false,
            online: true,
            leaving: false,
        }).run(loadDraftCommand(), loadRecoveryCommand()),
    subscriptions: ({ model }) => [HtmlSubscription.onConnectivity((online) => EditorMessage.ChangedConnection({ online })), isUnsaved(model) && !model.leaving && warnOnUnload],
    onPropsChange: (props, prev) => (props.open && !prev.open ? EditorMessage.OpenedDialog() : undefined),
    update: {
        OpenedDialog: ($) => (EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadRecoveryCommand(), loadDraftCommand()) : $.run(loadRecoveryCommand())),
        RequestedClose: ($) => $.emit(EditorEvents.RequestedClose()),
        RetriedLoad: ($) => $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand()),
        CompletedLoadDraft: ($, { outcome }) => {
            const loaded = $.evolve({ document: outcome });
            return EditorState.DraftLoad.guards.Loaded(outcome) ? loaded.run(Command.map(EditorState.RestoreEdits.make({ draft: outcome.draft }), (restored) => (restored === null ? Component.noop : EditorMessage.RestoredEdits(restored)))) : loaded;
        },
        RestoredEdits: ($, { draft, conflict }) => $.evolve({ document: EditorState.DraftLoad.Loaded({ draft }), restored: draft.portfolio !== draft.saved, saveError: conflict === null ? null : EditorState.SaveDraftOutcome.cases.Failed.make({ error: conflict, portfolio: draft.portfolio }) }),
        ChangedConnection: ($, { online }) => (online && EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ online, document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand()) : $.evolve({ online })),
        ConfirmedSignOut: ($) => $.evolve({ leaving: true }).run(Router.Load.make({ href: Session.paths.signOut }).pipe(Command.asNoop)),
        CompletedReloadDraft: ($, { outcome }) =>
            EditorState.DraftLoad.matchOrElse(
                outcome,
                { Loaded: () => $.evolve({ busy: null, reloadError: null, restored: false, saveError: null, saveResult: null, document: outcome }).run(focusControl(SaveRef), EditorState.DropEdits.make({})), Failed: ({ error }) => $.evolve({ busy: null, reloadError: error }) },
                () => $.model,
            ),
        ArmedSubmit: ($, { publish }) => $.evolve({ pendingPublish: publish }),
        SubmittedForm: ($) =>
            EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null
                ? $.evolve({ busy: 'saving' as const, pendingPublish: false, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets', 'revision']), publish: $.model.pendingPublish && !$.model.uploads.some(EditorState.isPendingUpload) }))
                : $.model,
        Confirming: ($, { prompt, action }) => $.run(OverlayConfirm.make(prompt).pipe(Command.map((accepted) => (accepted ? action : Component.noop)))),
        ConfirmedReplaceDraft: ($, { revision }) => (EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.evolve({ busy: 'saving' as const, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets']), revision, publish: false })) : $.model),
        ConfirmedReloadDraft: ($) => ($.model.busy !== null || $.model.uploads.some(EditorState.isPendingUpload) ? $.model : $.evolve({ busy: 'reloading' as const, reloadError: null }).run(Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedReloadDraft({ outcome })))),
        CompletedSaveDraft: ($, { outcome }) =>
            EditorState.SaveDraftOutcome.match(outcome, {
                Saved: ({ portfolio, assets, revision, publish }) => {
                    const updated = $.set(editDraft($.model, Struct.assign({ saved: portfolio, revision }))).evolve({ busy: null, restored: false, saveError: null, saveResult: publish });
                    return publish ? updated.emit(EditorEvents.Published({ published: { portfolio, assets } })) : updated;
                },
                Failed: (failed) => $.evolve({ busy: null, saveError: failed }),
            }),
        ClickedPreview: ($) => (EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.emit(EditorEvents.Previewed({ preview: Struct.pick($.model.document.draft, ['portfolio', 'assets']) })) : $.model),
        SelectedTab: ($, { tab }) => $.evolve({ tab }),
        OpenedEntry: ($, { entry, composition }) =>
            $.evolve({
                tab: 'entries' as const,
                workspace: EditorState.Workspace.cases.Entry.make({ entry, composition }),
                entryDetailsOpen: !EditorState.DraftLoad.guards.Loaded($.model.document) || $.model.document.draft.portfolio.entries.find((item) => item.id === entry)?.title === undefined,
                uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry }),
                choosingComposition: false,
            }).run(focusControl(HeadingRef)),
        ReturnedToEntries: ($, { last }) => $.evolve({ workspace: EditorState.Workspace.cases.Entries.make({ last }), choosingComposition: false }).run(focusControl(last === null ? CreateRef : EntryRowRef.at(last))),
        OpenedPlace: ($, { entry, asset }) => $.evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Place.make({ entry, asset }), uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry }) }).run(focusControl(HeadingRef)),
        ChangedPlaceAsset: ($, { asset }) => ($.model.workspace._tag === 'Place' ? $.evolve({ workspace: { ...$.model.workspace, asset } }) : $.model),
        AddedPlacedCompositions: ($, { entry, compositions }) =>
            $.set(editDraft($.model, EditorState.updateEntry(entry, Struct.evolve({ compositions: Array.appendAll(compositions) }))))
                .evolve({ workspace: EditorState.Workspace.cases.Entry.make({ entry, composition: compositions[0]?.id ?? null }), tab: 'entries' as const })
                .run(focusControl(HeadingRef)),
        RequestedEntry: ($, { kind }) => $.run(Command.map(EditorState.MakeIds.make({ count: 1 }), ([id]) => EditorMessage.CreatedEntry({ kind, id: Portfolio.Entry.fields.id.make(id) }))),
        CreatedEntry: ($, { id, kind }) => {
            const created = Portfolio.Entry.make({ id, kind });
            return $.set(editDraft($.model, EditorState.updatePortfolio(Optic.id<Portfolio>().key('entries').modify(Array.append(created)))))
                .evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Entry.make({ entry: created.id, composition: null }), entryDetailsOpen: true, uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: created.id }) })
                .run(focusTitle);
        },
        ReorderedEntries: ($, { entries }) => editDraft($.model, EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().key('entries'), entries))),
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
                .evolve({ uploadDestination: (destination) => (destination._tag === 'Entry' && removed.has(destination.id) ? EditorState.UploadDestination.cases.Library.make({}) : destination) })
                .run(focusControl(CreateRef));
        },
        ToggledEntryDetails: ($, { open }) => $.evolve({ entryDetailsOpen: open }),
        UpdatedEntryField: ($, { entry, key, value }) => editDraft($.model, EditorState.updateEntry(entry, Optic.replace(Optic.id<(typeof Portfolio.Entry)['Type']>().optionalKey(key), EditorState.entered(value)))),
        UpdatedEntryKind: ($, { entry, kind }) => editDraft($.model, EditorState.updateEntry(entry, Struct.assign({ kind }))),
        ClearedEntryCover: ($, { entry }) => editDraft($.model, EditorState.updateEntry(entry, Struct.omit(['cover']))),
        ToggledChoosingComposition: ($) => $.evolve({ choosingComposition: (choosing) => !choosing }),
        SelectedComposition: ($, { entry, composition }) => $.evolve({ workspace: EditorState.Workspace.cases.Entry.make({ entry, composition }), choosingComposition: false }),
        RequestedUnpair: ($, { entry, composition }) => $.run(Command.map(EditorState.MakeIds.make({ count: 1 }), ([id]) => EditorMessage.UnpairedComposition({ entry, composition, second: Portfolio.Composition.fields.id.make(id) }))),
        UnpairedComposition: ($, { entry, composition, second }) =>
            editDraft(
                $.model,
                EditorState.updateEntry(entry, Struct.evolve({ compositions: Array.flatMap((candidate: (typeof Portfolio.Composition)['Type']) => (candidate.id === composition ? candidate.items.map((item, slot) => ({ ...candidate, id: slot === 0 ? candidate.id : second, items: [item] as const })) : [candidate])) })),
            ),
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
                uploads: Array.appendAll(accepted.map((file) => ({ id: Asset.Id.make(SecureRandom.uuidV7Unsafe()), file, destination: $.model.uploadDestination, status: EditorState.UploadStatus.cases.Queued.make({}) }))),
                uploadNotices: accepted.length < files.length ? ['Finish or remove queued hero file first'] : [],
            });
        },
        RejectedUploadFiles: ($, { reason, names }) =>
            $.evolve({ uploadNotices: [`${Labels.format.list(names)}: ${({ 'file-too-large': `Exceeds ${Labels.format.bytes(Asset.maxSize)} limit`, 'invalid-type': 'Unsupported file type', 'too-many-files': 'Too many files selected' } satisfies Record<FileDropRejectReason, string>)[reason]}`] }),
        StartedAllUploads: ($) => {
            const queued = $.model.uploads.filter(({ status }) => EditorState.UploadStatus.guards.Queued(status));
            return Array.isReadonlyArrayEmpty(queued) ? $.model : $.evolve({ uploadNotices: [], uploads: Array.map((item) => (EditorState.UploadStatus.guards.Queued(item.status) ? { ...item, status: EditorState.UploadStatus.cases.Reading.make({}) } : item)) }).run(...queued.map(uploadFileCommand));
        },
        RetriedUpload: ($, { id }) =>
            Option.match(
                Array.findFirst($.model.uploads, (candidate) => candidate.id === id),
                { onNone: () => $.model, onSome: (item) => $.evolve({ uploads: markUpload(id, () => EditorState.UploadStatus.cases.Reading.make({})) }).run(uploadFileCommand(item)) },
            ),
        RemovedUpload: ($, { id }) => {
            const next = $.evolve({ uploads: Array.filter((candidate) => candidate.id !== id), selectedUploadId: (selected) => (selected === id ? null : selected) });
            return $.model.uploads.some((candidate) => candidate.id === id && Option.isSome(EditorState.pendingAsset(candidate.status))) ? next.run(loadRecoveryCommand()) : next;
        },
        ClearedCompletedUploads: ($) => {
            const doneIds = new Set(
                $.model.uploads
                    .values()
                    .filter(({ status }) => EditorState.UploadStatus.guards.Done(status))
                    .map(Struct.get('id')),
            );
            return $.evolve({ uploads: Array.filter(({ id }) => !doneIds.has(id)), selectedUploadId: (selected) => (selected !== null && doneIds.has(selected) ? null : selected) });
        },
        ReceivedUploadEvent: ($, { id, event }) =>
            UploadFile.Event.matchOrElse(
                event,
                {
                    Completed: ({ asset, compositions }) => {
                        const { uploads } = $.model;
                        const index = uploads.findIndex((item) => item.id === id);
                        const destination = uploads[index]?.destination;
                        const updated =
                            destination === undefined
                                ? $.model
                                : editDraft($.model, (draft) => {
                                      const attached = { ...draft, assets: Record.set(draft.assets, asset.id, asset) };
                                      return EditorState.UploadDestination.match(destination, {
                                          Library: () => attached,
                                          Hero: () => EditorState.updateHero(Array.headNonEmpty(Placement.fromAsset(asset)))(attached),
                                          Entry: ({ id: entry }) => {
                                              const following = new Set(uploads.slice(index + 1).flatMap(({ status }) => (EditorState.UploadStatus.guards.Done(status) ? status.compositions : [])));
                                              return EditorState.updateEntry(
                                                  entry,
                                                  Struct.evolve({
                                                      compositions: (existing) => {
                                                          const [preceding, trailing] = Array.span(existing, (composition) => !following.has(composition.id));
                                                          return [...preceding, ...compositions, ...trailing];
                                                      },
                                                  }),
                                              )(attached);
                                          },
                                      });
                                  });
                        return $.set(updated)
                            .evolve({ uploads: markUpload(id, () => EditorState.UploadStatus.cases.Done.make({ asset: asset.id, compositions: compositions.map(Struct.get('id')) })) })
                            .run(loadRecoveryCommand());
                    },
                    Failed: ({ message }) => $.evolve({ uploads: markUpload(id, (status) => EditorState.UploadStatus.cases.Failed.make({ message, asset: Option.getOrNull(EditorState.pendingAsset(status)) })) }).run(loadRecoveryCommand()),
                },
                (status) => $.evolve({ uploads: markUpload(id, Function.constant(status)) }),
            ),
        LocatedField: ($, { path, snapshot }) => {
            const [first, second, third, fourth] = path;
            const composition = third === 'compositions' && Predicate.isNumber(fourth);
            const fallback = third === 'title' ? focusTitle : focusControl(HeadingRef);
            return UndefinedOr.match(first === 'entries' && Predicate.isNumber(second) ? snapshot.entries[second] : undefined, {
                onDefined: (found) =>
                    $.evolve({
                        tab: 'entries' as const,
                        workspace: EditorState.Workspace.cases.Entry.make({ entry: found.id, composition: composition ? (found.compositions[fourth]?.id ?? null) : null }),
                        entryDetailsOpen: (open) => open || third === 'title',
                        uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: found.id }),
                    }).run(composition ? focusControl(ComposingRef) : fallback),
                onUndefined: () =>
                    first === 'entries' ? $.evolve({ tab: 'entries' as const, workspace: EditorState.Workspace.cases.Entries.make({ last: null }) }).run(focusControl(CreateRef)) : $.evolve({ tab: 'profile' as const }).run(first === 'hero' ? focusControl(HeroHeadingRef) : FormField.Focus.make({ ref: FormRef, path })),
            });
        },
    },
    view: (h, model) => {
        const { open, popupId } = h.props;
        const isBusy = model.busy !== null;
        const pendingCount = model.uploads.filter(EditorState.isPendingUpload).length;
        const formId = h.id(FormRef.name);
        const uploadsHintId = pendingCount > 0 ? h.id('pending-uploads') : undefined;
        const tabLabels = { entries: 'Projects and studies', files: pendingCount > 0 ? `Files (${pendingCount})` : 'Files', profile: 'Profile and hero' } satisfies Record<typeof EditorState.Tab.Type, string>;
        const heading = (title: string, back: View.Content<typeof EditorMessage.Type>) => h.div.class('panel-heading').attr('data-row', 'between').children(h.h3.ref(HeadingRef).class('heading').attr('tabindex', '-1').children(title), back);
        const entriesList = (draft: typeof EditorState.Draft.Type, last: Portfolio['entries'][number]['id'] | null) => [
            h.div.attr('data-row', '').children(
                Portfolio.Entry.fields.kind.literals.map((kind) =>
                    Button(h, { ...(kind === 'project' && { element: h.button.ref(CreateRef) }), onPress: EditorMessage.RequestedEntry({ kind }) })
                        .class('button', kind === 'project' ? 'button-outline' : 'button-ghost')
                        .children(`New ${kind}`),
                ),
            ),
            Entries.List(h, {
                entries: draft.portfolio.entries,
                last,
                rowRef: EntryRowRef,
                isLocked: (keys) => model.uploads.some((item) => EditorState.isPendingUpload(item) && EditorState.UploadDestination.guards.Entry(item.destination) && keys.has(item.destination.id)),
                onSelect: (entry) => EditorMessage.OpenedEntry({ entry, composition: null }),
                onReorder: (entries) => EditorMessage.ReorderedEntries({ entries }),
                onRemove: (prompt, keys) => EditorMessage.Confirming({ prompt, action: ConfirmedAction.RemovedEntries({ keys }) }),
            }),
            draft.portfolio.entries.length === 0 ? h.p.class('panel-empty', 'hint').children('Create a project or study to add files') : undefined,
        ];
        return OverlayDialog(h, {
            key: 'editor-dialog',
            props: {
                open,
                id: popupId,
                title: 'Portfolio editor',
                presentation: 'sheet',
                surface: 'glass',
                ...(model.busy !== null && { refusal: ({ saving: 'Close once the draft saves', reloading: 'Close once the latest draft loads', deleting: 'Close once the file is deleted' } satisfies Record<NonNullable<(typeof EditorModel.Type)['busy']>, string>)[model.busy] }),
                ...EditorState.DraftLoad.match(model.document, { Loading: () => ({ description: 'Loading draft…' }), Failed: () => ({ description: 'Draft failed to load' }), Loaded: () => ({}) }),
            },
            onEmit: { RequestedClose: () => EditorMessage.RequestedClose(), Settled: () => undefined },
            slots: {
                body: h.div
                    .class('editor')
                    .attr('data-scroll', '')
                    .onMount(EditorState.KeepEdits({ draft: EditorState.DraftLoad.guards.Loaded(model.document) ? model.document.draft : null }))
                    .children(
                        Overlay.Host(h, { key: 'overlay' }),
                        EditorState.DraftLoad.match(model.document, {
                            Loading: () => undefined,
                            Failed: ({ error }) =>
                                h.div
                                    .class('editor-failure')
                                    .attr('data-stack', '')
                                    .children(RequestAlert(h, { error }), Button(h, { onPress: EditorMessage.RetriedLoad() }).class('button').children('Retry')),
                            Loaded: ({ draft }) => [
                                h.div
                                    .class('draft-bar')
                                    .attr('data-row', '')
                                    .children(
                                        Toolbar(h, {
                                            key: 'draft-toolbar',
                                            props: {
                                                items: [
                                                    { value: 'save', disabled: isBusy },
                                                    { value: 'preview', disabled: isBusy },
                                                    { value: 'publish', disabled: isBusy || pendingCount > 0 },
                                                ],
                                            },
                                            view: (toolbar) =>
                                                toolbar.root(h.div.attrs({ 'aria-label': 'Draft', 'data-row': '' })).children(
                                                    toolbar
                                                        .button({ element: h.button.ref(SaveRef).class('button', 'button-ghost'), value: 'save' })
                                                        .attrs({ form: formId, type: 'submit', disabled: isBusy ? '' : undefined })
                                                        .on('click', EditorMessage.ArmedSubmit({ publish: false }))
                                                        .children('Save draft'),
                                                    toolbar
                                                        .button({ element: h.button.class('button', 'button-ghost'), value: 'preview' })
                                                        .attrs({ type: 'button', disabled: isBusy ? '' : undefined })
                                                        .on('click', EditorMessage.ClickedPreview())
                                                        .children('Preview draft'),
                                                    toolbar
                                                        .button({ element: h.button.class('button'), value: 'publish' })
                                                        .attrs({ 'aria-describedby': uploadsHintId, form: formId, type: 'submit', disabled: isBusy || pendingCount > 0 ? '' : undefined })
                                                        .on('click', EditorMessage.ArmedSubmit({ publish: true }))
                                                        .children('Publish'),
                                                ),
                                        }),
                                        h.output(draftStatus({ ...Struct.pick(model, ['busy', 'online', 'restored']), dirty: draft.portfolio !== draft.saved, saved: model.saveResult })),
                                        model.restored
                                            ? Button(h, { props: { disabled: isBusy }, onPress: EditorMessage.Confirming({ prompt: discard, action: ConfirmedAction.ConfirmedReloadDraft() }) })
                                                  .class('button', 'button-ghost')
                                                  .children(discard.title)
                                            : undefined,
                                        Option.match(Option.fromNullOr(model.saveError), {
                                            onNone: () => undefined,
                                            onSome: ({ error, portfolio }) =>
                                                h.div(
                                                    RequestAlert(h, { error, onField: (path) => EditorMessage.LocatedField({ path, snapshot: portfolio }) }),
                                                    EditorState.RequestError.matchOrElse(
                                                        error,
                                                        {
                                                            PreconditionFailed: ({ revision }) => {
                                                                const replaceConfirmation = Labels.confirm('Replace newer draft', `Saves these edits over draft revision ${revision}. Published work changes on next publish`);
                                                                return h.div.attr('data-row', '').children(
                                                                    Button(h, { props: { disabled: isBusy || pendingCount > 0 }, onPress: EditorMessage.Confirming({ prompt: reload, action: ConfirmedAction.ConfirmedReloadDraft() }) })
                                                                        .class('button', 'button-ghost')
                                                                        .children(reload.title),
                                                                    Button(h, { props: { disabled: isBusy }, onPress: EditorMessage.Confirming({ prompt: replaceConfirmation, action: ConfirmedAction.ConfirmedReplaceDraft({ revision }) }) })
                                                                        .class('button', 'button-ghost')
                                                                        .children(replaceConfirmation.title),
                                                                );
                                                            },
                                                        },
                                                        () => undefined,
                                                    ),
                                                ),
                                        }),
                                        model.reloadError === null ? undefined : RequestAlert(h, { error: model.reloadError }),
                                        model.deleteError === null ? undefined : RequestAlert(h, { error: model.deleteError, conflict: 'Saved or published work uses file. Remove its placements and publish before deleting' }),
                                        UndefinedOr.map(uploadsHintId, (id) =>
                                            h.p.id(id).children(
                                                `${Labels.format.count(pendingCount, { one: 'file not uploaded', other: 'files not uploaded' })}. Upload or remove before publishing or reloading `,
                                                Button(h, { onPress: EditorMessage.SelectedTab({ tab: 'files' }) })
                                                    .class('quiet-link')
                                                    .children('View uploads'),
                                            ),
                                        ),
                                    ),
                                h.fieldset.attr('disabled', isBusy ? '' : undefined).children(
                                    Tabs(h, {
                                        key: 'editor-tabs',
                                        props: { value: model.tab, tabs: EditorState.Tab.literals.map((value) => ({ value, disabled: isBusy, keepMounted: value !== 'files' })) },
                                        onEmit: { Selected: ({ value }) => (isTab(value) ? EditorMessage.SelectedTab({ tab: value }) : undefined) },
                                        view: (tabs) =>
                                            tabs.root(h.div).children(
                                                tabs.list(h.div.class('editor-tablist').attrs({ 'aria-label': 'Portfolio editing', 'data-row': '' })).children(EditorState.Tab.literals.map((value) => tabs.tab({ element: h.button.class('editor-tab').key(value), value }).children(tabLabels[value]))),
                                                tabs.panel({ element: h.div.attr('data-stack', ''), value: 'entries' })?.children(
                                                    EditorState.Workspace.matchOrElse(model.workspace, { Entries: ({ last }) => entriesList(draft, last) }, (opened) =>
                                                        Array.findFirst(draft.portfolio.entries, ({ id }) => id === opened.entry).pipe(
                                                            Option.match({
                                                                onNone: () => entriesList(draft, null),
                                                                onSome: (entry) => {
                                                                    const title = Portfolio.Entry.label(entry);
                                                                    return EditorState.Workspace.guards.Place(opened)
                                                                        ? [
                                                                              heading(
                                                                                  `Add to ${title}`,
                                                                                  Button(h, { onPress: EditorMessage.OpenedEntry({ entry: entry.id, composition: null }) })
                                                                                      .class('button', 'button-ghost')
                                                                                      .children(Icon(h, ArrowLeft), 'Back to entry'),
                                                                              ),
                                                                              PlaceFile(h, {
                                                                                  key: `place-${entry.id}-${opened.asset ?? 'none'}`,
                                                                                  props: { assets: draft.assets, assetId: opened.asset },
                                                                                  onEmit: { SelectedAsset: ({ assetId }) => EditorMessage.ChangedPlaceAsset({ asset: assetId }), AddedCompositions: ({ compositions }) => EditorMessage.AddedPlacedCompositions({ entry: entry.id, compositions }) },
                                                                              }),
                                                                          ]
                                                                        : h.div
                                                                              .key(entry.id)
                                                                              .ref(EntryRef)
                                                                              .class('entry-editor')
                                                                              .attr('data-stack', '')
                                                                              .children(
                                                                                  heading(
                                                                                      title,
                                                                                      Button(h, { onPress: EditorMessage.ReturnedToEntries({ last: entry.id }) })
                                                                                          .class('button', 'button-ghost')
                                                                                          .children('Back to entries'),
                                                                                  ),
                                                                                  Entries.Fields(h, {
                                                                                      entry,
                                                                                      detailsOpen: model.entryDetailsOpen,
                                                                                      onToggleDetails: (expanded) => EditorMessage.ToggledEntryDetails({ open: expanded }),
                                                                                      onField: (key, value) => EditorMessage.UpdatedEntryField({ entry: entry.id, key, value }),
                                                                                      onKind: (kind) => EditorMessage.UpdatedEntryKind({ entry: entry.id, kind }),
                                                                                      onClearCover: EditorMessage.ClearedEntryCover({ entry: entry.id }),
                                                                                  }),
                                                                                  Compositions(h, {
                                                                                      assets: draft.assets,
                                                                                      entry,
                                                                                      selected: opened.composition,
                                                                                      choosing: model.choosingComposition,
                                                                                      editorRef: ComposingRef,
                                                                                      onToggleChoosing: EditorMessage.ToggledChoosingComposition(),
                                                                                      onSelect: (composition) => EditorMessage.SelectedComposition({ entry: entry.id, composition }),
                                                                                      onUpload: EditorMessage.RequestedUploadForEntry({ entry: entry.id }),
                                                                                      onPlace: EditorMessage.OpenedPlace({ entry: entry.id, asset: null }),
                                                                                      onUnpair: (composition) => EditorMessage.RequestedUnpair({ entry: entry.id, composition }),
                                                                                      onUpdateCompositions: (compositions) => EditorMessage.UpdatedCompositions({ entry: entry.id, compositions }),
                                                                                      onRemove: (prompt, compositions) => EditorMessage.Confirming({ prompt, action: ConfirmedAction.UpdatedCompositions({ entry: entry.id, compositions }) }),
                                                                                      onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                                                      onUseCover: (placement) => EditorMessage.SetEntryCover({ entry: entry.id, placement }),
                                                                                  }),
                                                                              );
                                                                },
                                                            }),
                                                        ),
                                                    ),
                                                ),
                                                tabs
                                                    .panel({ element: h.div.attr('data-stack', ''), value: 'files' })
                                                    ?.children(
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
                                                            onDiscard: (prompt, upload) => EditorMessage.Confirming({ prompt, action: ConfirmedAction.ConfirmedDiscardUpload({ upload }) }),
                                                        }),
                                                        Library(h, {
                                                            assets: draft.assets,
                                                            portfolio: draft.portfolio,
                                                            published: h.props.published,
                                                            chosenId: model.chosenAsset,
                                                            filesRef: FilesRef,
                                                            detailRef: FileDetailRef,
                                                            onChoose: (id) => EditorMessage.ChoseLibraryAsset({ id }),
                                                            onPlace: (entry, asset) => EditorMessage.OpenedPlace({ entry, asset }),
                                                            onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                            onDelete: (prompt, id) => EditorMessage.Confirming({ prompt, action: ConfirmedAction.ConfirmedDeleteAsset({ id }) }),
                                                        }),
                                                    ),
                                                tabs
                                                    .panel({ element: h.div.attr('data-stack', ''), value: 'profile' })
                                                    ?.children(
                                                        Form(h, {
                                                            key: formId,
                                                            onEmit: { Submitted: () => EditorMessage.SubmittedForm() },
                                                            view: (form) =>
                                                                form
                                                                    .root(h.form.ref(FormRef).id(formId).attr('data-stack', ''))
                                                                    .children(
                                                                        ...Profile(h, {
                                                                            portfolio: draft.portfolio,
                                                                            assets: draft.assets,
                                                                            issue: Option.fromNullOr(model.saveError).pipe(Option.map(Struct.get('error')), Option.filter(EditorState.RequestError.guards.SchemaError), Option.map(Struct.get('issue'))),
                                                                            heroHeadingRef: HeroHeadingRef,
                                                                            onField: (name, value) => EditorMessage.UpdatedProfileField({ name, value }),
                                                                            onHero: (placement) => EditorMessage.SetHero({ placement: placement ?? null }),
                                                                            onChooseHero: EditorMessage.RequestedChooseHero(),
                                                                            onSignOut: isUnsaved(model) ? EditorMessage.Confirming({ prompt: signOut, action: ConfirmedAction.ConfirmedSignOut() }) : undefined,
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
            },
        });
    },
});

const EditorPanel = Component.provide(Panel, [Layer.effectContext(Overlay.make), UploadFile.layer]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorPanel };
