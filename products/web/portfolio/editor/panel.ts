import '#/editor/panel.css';
import { Session } from '@rasm/web-hosting/auth/session';
import { Icon } from '@rasm/web-ui/display/icon';
import { InputField } from '@rasm/web-ui/input/field';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Overlay } from '@rasm/web-ui/overlay';
import { OverlayDrawer } from '@rasm/web-ui/overlays/drawer';
import { Question } from '@rasm/web-ui/overlays/question';
import { Array, Match, Optic, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Command, Component, type Renderer, Router, Subscription, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlSubscription } from 'effect/ui/html';
import { Button, FileDropRejectReason, Form, Tabs, Toolbar } from 'effect/ui/kit';
import { ArrowLeft } from 'lucide';
import { Compositions } from '#/editor/compositions';
import { Entries } from '#/editor/entries';
import { LibraryPanel } from '#/editor/library-panel';
import { LibraryPicker } from '#/editor/library-picker';
import { ProfileFields } from '#/editor/profile-fields';
import { RequestNotice } from '#/editor/request-notice';
import { EditorState } from '#/editor/state';
import { IncompleteUploads } from '#/editor/uploads/incomplete';
import { UploadQueue } from '#/editor/uploads/queue';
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
const focusTitle = InputField.Focus.make({ container: EntryRef, path: ['title'] });
const FormRef = Html.ref('EditorForm', 'form');
const HeroHeadingRef = Html.ref('EditorHeroHeading', 'h3');
const FilesRef = Html.ref('EditorFiles', 'div');
const FileDetailRef = Html.ref('EditorFileDetail', 'h4');

// --- [TYPES] ---------------------------------------------------------------------------

const EditorProps = Schema.Struct({ open: Schema.Boolean, popupId: Schema.String, published: Schema.toType(Portfolio) });

const EditorEvents = UiSchema.TaggedEnum({ Published: { published: Portfolio.Document }, Previewed: { preview: Portfolio.Document }, RequestedClose: {} });

const EditorModel = Schema.Struct({
    document: EditorState.DraftLoad,
    entriesPage: EditorState.EntriesPage,
    tab: EditorState.Tab,
    entryDetailsOpen: Schema.Boolean,
    selectedAssetId: Schema.NullOr(Asset.Id),
    busy: Schema.NullOr(Schema.Literals(['saving', 'reloading', 'deleting'])),
    pendingPublish: Schema.Boolean,
    savedAs: Schema.NullOr(Schema.Literals(['draft', 'published'])),
    saveError: Schema.NullOr(EditorState.SaveDraftOutcome.cases.Failed),
    reloadError: Schema.NullOr(EditorState.RequestError),
    deleteError: Schema.NullOr(EditorState.RequestError),
    incompleteUploads: EditorState.RecoveryLoad,
    discarding: Schema.Boolean,
    discardError: Schema.NullOr(EditorState.DiscardUploadOutcome.cases.Failed),
    uploadDestination: EditorState.UploadDestination,
    uploads: Schema.Array(EditorState.UploadItem),
    uploadNotices: Schema.Array(Schema.String),
    selectedUploadId: Schema.NullOr(Asset.Id),
    sequenceOpen: Schema.Boolean,
    hasRestoredEdits: Schema.Boolean,
    online: Schema.Boolean,
    leaving: Schema.Boolean,
});

const confirmedCases = {
    ConfirmedReplaceDraft: { revision: Schema.Natural },
    ConfirmedReloadDraft: {},
    ConfirmedSignOut: {},
    RemovedEntries: { keys: Schema.Array(Schema.String) },
    UpdatedCompositions: { entryId: Portfolio.Entry.fields.id, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array) },
    ConfirmedDeleteAsset: { id: Asset.Id },
    ConfirmedDiscardUpload: { upload: Api.IncompleteUpload },
};

const ConfirmedAction = UiSchema.TaggedEnum(confirmedCases);

const EditorMessage = UiSchema.TaggedEnum({
    ...confirmedCases,
    RequestedConfirmation: { prompt: Schema.Struct({ title: Schema.String, description: Schema.String }), action: ConfirmedAction },
    OpenedDialog: {},
    RequestedClose: {},
    RetriedLoad: {},
    CompletedLoadDraft: { outcome: EditorState.DraftLoad },
    CompletedReloadDraft: { outcome: EditorState.DraftLoad },
    RestoredEdits: EditorState.RestoredEdits.fields,
    ChangedConnection: { online: Schema.Boolean },
    ClickedSave: { publish: Schema.Boolean },
    SubmittedForm: {},
    CompletedSaveDraft: { outcome: EditorState.SaveDraftOutcome },
    ClickedPreview: {},
    SelectedTab: { tab: EditorState.Tab },
    OpenedEntry: { entryId: Portfolio.Entry.fields.id, compositionId: Schema.NullOr(Portfolio.Composition.fields.id) },
    ReturnedToEntries: { lastOpenedId: Schema.NullOr(Portfolio.Entry.fields.id) },
    OpenedPicker: { entryId: Portfolio.Entry.fields.id, assetId: Schema.NullOr(Asset.Id) },
    PickedAsset: { assetId: Schema.NullOr(Asset.Id) },
    AddedCompositions: { entryId: Portfolio.Entry.fields.id, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array) },
    RequestedEntry: { kind: Portfolio.Entry.fields.kind },
    CreatedEntry: Struct.pick(Portfolio.Entry.fields, ['id', 'kind']),
    ReorderedEntries: { entries: Portfolio.Entry.pipe(Schema.toType, Schema.Array) },
    ToggledEntryDetails: { open: Schema.Boolean },
    UpdatedEntryField: { entryId: Portfolio.Entry.fields.id, key: EditorState.EntryField, value: Schema.String },
    RequestedUnpair: { entryId: Portfolio.Entry.fields.id, compositionId: Portfolio.Composition.fields.id },
    UnpairedComposition: { entryId: Portfolio.Entry.fields.id, compositionId: Portfolio.Composition.fields.id, second: Portfolio.Composition.fields.id },
    UpdatedEntryKind: { entryId: Portfolio.Entry.fields.id, kind: Portfolio.Entry.fields.kind },
    ClearedEntryCover: { entryId: Portfolio.Entry.fields.id },
    ToggledSequence: {},
    SelectedComposition: { entryId: Portfolio.Entry.fields.id, compositionId: Portfolio.Composition.fields.id },
    SetHero: { placement: Placement.pipe(Schema.toType, Schema.NullOr) },
    SetEntryCover: { entryId: Portfolio.Entry.fields.id, placement: Schema.toType(Placement) },
    UpdatedProfileField: { name: EditorState.ProfileField, value: Schema.String },
    RequestedChooseHero: {},
    RequestedUploadForEntry: { entryId: Portfolio.Entry.fields.id },
    SelectedAsset: { id: Schema.NullOr(Asset.Id) },
    CompletedDeleteAsset: { outcome: EditorState.DeleteAssetOutcome },
    RefreshedIncompleteUploads: {},
    CompletedLoadIncompleteUploads: { outcome: EditorState.RecoveryLoad },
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
    PickedIssue: { path: Schema.Array(Schema.PropertyKey), snapshot: Schema.toType(Portfolio) },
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
const loadIncompleteUploadsCommand = () => Command.map(EditorState.LoadIncompleteUploads.make({}), (outcome) => EditorMessage.CompletedLoadIncompleteUploads({ outcome }));
const saveDraftCommand = (args: Parameters<typeof EditorState.SaveDraft.make>[0]) => Command.map(EditorState.SaveDraft.make(args), (outcome) => EditorMessage.CompletedSaveDraft({ outcome }));
const markUpload = (id: (typeof EditorState.UploadItem.Type)['id'], status: typeof EditorState.UploadStatus.Type) => Array.map((item: typeof EditorState.UploadItem.Type) => (item.id === id ? { ...item, status } : item));

const uploadFileCommand = ({ id, file, destination }: typeof EditorState.UploadItem.Type) => Command.map(UploadFile.make({ id, file, destination }), (event) => EditorMessage.ReceivedUploadEvent({ id, event }));

const editDraft = (model: typeof EditorModel.Type, update: (draft: typeof EditorState.Draft.Type) => typeof EditorState.Draft.Type): typeof EditorModel.Type => (EditorState.DraftLoad.guards.Loaded(model.document) ? { ...model, document: EditorState.DraftLoad.Loaded({ draft: update(model.document.draft) }) } : model);

const draftStatus = Match.type<{ readonly busy: (typeof EditorModel.Type)['busy']; readonly dirty: boolean; readonly online: boolean; readonly hasRestoredEdits: boolean; readonly savedAs: (typeof EditorModel.Type)['savedAs'] }>().pipe(
    Match.when({ busy: 'reloading' }, () => 'Loading latest draft…'),
    Match.when({ busy: 'saving' }, () => 'Saving…'),
    Match.when({ dirty: true, hasRestoredEdits: true }, () => 'Unsaved edits restored from this device'),
    Match.when({ dirty: true, online: false }, () => 'Unsaved draft. Browser is offline, edits stay on this device'),
    Match.when({ dirty: true }, () => 'Unsaved draft'),
    Match.when({ savedAs: 'published' }, () => 'Draft saved and published'),
    Match.when({ savedAs: 'draft' }, () => 'Draft saved. Published work unchanged'),
    Match.orElse(() => 'Private draft'),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorPanel = Component.provide(
    Html.component({ name: 'EditorPanel', props: EditorProps, model: EditorModel, message: EditorMessage, events: EditorEvents, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
        init: ($) =>
            $.set({
                document: EditorState.DraftLoad.Loading(),
                entriesPage: EditorState.EntriesPage.cases.List.make({ lastOpenedId: null }),
                tab: 'entries' as const,
                entryDetailsOpen: false,
                selectedAssetId: null,
                busy: null,
                pendingPublish: false,
                savedAs: null,
                saveError: null,
                reloadError: null,
                deleteError: null,
                incompleteUploads: EditorState.RecoveryLoad.Loading(),
                discarding: false,
                discardError: null,
                uploadDestination: EditorState.UploadDestination.cases.Library.make({}),
                uploads: [],
                uploadNotices: [],
                selectedUploadId: null,
                sequenceOpen: false,
                hasRestoredEdits: false,
                online: true,
                leaving: false,
            }).run(loadDraftCommand(), loadIncompleteUploadsCommand()),
        subscriptions: ({ model }) => [HtmlSubscription.onConnectivity((online) => EditorMessage.ChangedConnection({ online })), isUnsaved(model) && !model.leaving && warnOnUnload],
        onPropsChange: (props, prev) => (props.open && !prev.open ? EditorMessage.OpenedDialog() : undefined),
        update: {
            OpenedDialog: ($) => (EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadIncompleteUploadsCommand(), loadDraftCommand()) : $.run(loadIncompleteUploadsCommand())),
            RequestedClose: ($) => $.emit(EditorEvents.RequestedClose()),
            RetriedLoad: ($) => $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand()),
            CompletedLoadDraft: ($, { outcome }) => {
                const next = $.evolve({ document: outcome });
                return EditorState.DraftLoad.guards.Loaded(outcome) ? next.run(Command.map(EditorState.RestoreEdits.make({ draft: outcome.draft }), (edits) => (edits === null ? Component.noop : EditorMessage.RestoredEdits(edits)))) : next;
            },
            RestoredEdits: ($, { draft, conflict }) => $.evolve({ document: EditorState.DraftLoad.Loaded({ draft }), hasRestoredEdits: draft.portfolio !== draft.saved, saveError: conflict === null ? null : EditorState.SaveDraftOutcome.cases.Failed.make({ error: conflict, portfolio: draft.portfolio }) }),
            ChangedConnection: ($, { online }) => (online && EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ online, document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand()) : $.evolve({ online })),
            ConfirmedSignOut: ($) => $.evolve({ leaving: true }).run(Router.Load.make({ href: Session.paths.signOut }).pipe(Command.asNoop)),
            CompletedReloadDraft: ($, { outcome }) =>
                EditorState.DraftLoad.matchOrElse(
                    outcome,
                    { Loaded: () => $.evolve({ busy: null, reloadError: null, hasRestoredEdits: false, saveError: null, savedAs: null, document: outcome }).run(focusControl(SaveRef), EditorState.DropEdits.make({})), Failed: ({ error }) => $.evolve({ busy: null, reloadError: error }) },
                    () => $.model,
                ),
            ClickedSave: ($, { publish }) => $.evolve({ pendingPublish: publish }),
            SubmittedForm: ($) =>
                EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null
                    ? $.evolve({ busy: 'saving' as const, pendingPublish: false, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets', 'revision']), publish: $.model.pendingPublish && !$.model.uploads.some(EditorState.isPendingUpload) }))
                    : $.model,
            RequestedConfirmation: ($, { prompt, action }) => $.run(Question.command({ ...prompt, answers: [{ label: 'Keep' }, { label: prompt.title, tone: 'danger', message: action }] })),
            ConfirmedReplaceDraft: ($, { revision }) =>
                EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.evolve({ busy: 'saving' as const, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets']), revision, publish: false })) : $.model,
            ConfirmedReloadDraft: ($) => ($.model.busy !== null || $.model.uploads.some(EditorState.isPendingUpload) ? $.model : $.evolve({ busy: 'reloading' as const, reloadError: null }).run(Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedReloadDraft({ outcome })))),
            CompletedSaveDraft: ($, { outcome }) =>
                EditorState.SaveDraftOutcome.match(outcome, {
                    Saved: ({ portfolio, assets, revision, publish }) => {
                        const next = $.set(editDraft($.model, Struct.assign({ saved: portfolio, revision }))).evolve({ busy: null, hasRestoredEdits: false, saveError: null, savedAs: publish ? ('published' as const) : ('draft' as const) });
                        return publish ? next.emit(EditorEvents.Published({ published: { portfolio, assets } })) : next;
                    },
                    Failed: (failed) => $.evolve({ busy: null, saveError: failed }),
                }),
            ClickedPreview: ($) => (EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.emit(EditorEvents.Previewed({ preview: Struct.pick($.model.document.draft, ['portfolio', 'assets']) })) : $.model),
            SelectedTab: ($, { tab }) => $.evolve({ tab }),
            OpenedEntry: ($, { entryId, compositionId }) =>
                $.evolve({
                    tab: 'entries' as const,
                    entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId, compositionId }),
                    entryDetailsOpen: !EditorState.DraftLoad.guards.Loaded($.model.document) || $.model.document.draft.portfolio.entries.find((item) => item.id === entryId)?.title === undefined,
                    uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entryId }),
                    sequenceOpen: false,
                }).run(focusControl(HeadingRef)),
            ReturnedToEntries: ($, { lastOpenedId }) => $.evolve({ entriesPage: EditorState.EntriesPage.cases.List.make({ lastOpenedId }), sequenceOpen: false }).run(focusControl(lastOpenedId === null ? CreateRef : EntryRowRef.at(lastOpenedId))),
            OpenedPicker: ($, { entryId, assetId }) => $.evolve({ tab: 'entries' as const, entriesPage: EditorState.EntriesPage.cases.Picker.make({ entryId, assetId }), uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entryId }) }).run(focusControl(HeadingRef)),
            PickedAsset: ($, { assetId }) => ($.model.entriesPage._tag === 'Picker' ? $.evolve({ entriesPage: { ...$.model.entriesPage, assetId } }) : $.model),
            AddedCompositions: ($, { entryId, compositions }) =>
                $.set(editDraft($.model, EditorState.updateEntry(entryId, Struct.evolve({ compositions: Array.appendAll(compositions) }))))
                    .evolve({ entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId, compositionId: compositions[0]?.id ?? null }), tab: 'entries' as const })
                    .run(focusControl(HeadingRef)),
            RequestedEntry: ($, { kind }) => $.run(Command.map(EditorState.MakeIds.make({ count: 1 }), ([id]) => EditorMessage.CreatedEntry({ kind, id: Portfolio.Entry.fields.id.make(id) }))),
            CreatedEntry: ($, { id, kind }) => {
                const entry = Portfolio.Entry.make({ id, kind });
                return $.set(editDraft($.model, EditorState.updatePortfolio(Optic.id<Portfolio>().key('entries').modify(Array.append(entry)))))
                    .evolve({ tab: 'entries' as const, entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId: entry.id, compositionId: null }), entryDetailsOpen: true, uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry.id }) })
                    .run(focusTitle);
            },
            ReorderedEntries: ($, { entries }) => editDraft($.model, EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().key('entries'), entries))),
            RemovedEntries: ($, { keys }) => {
                const removedIds = new Set(keys);
                return $.set(
                    editDraft(
                        $.model,
                        EditorState.updatePortfolio(
                            Optic.id<Portfolio>()
                                .key('entries')
                                .modify(Array.filter((candidate) => !removedIds.has(candidate.id))),
                        ),
                    ),
                )
                    .evolve({ uploadDestination: (destination) => (destination._tag === 'Entry' && removedIds.has(destination.id) ? EditorState.UploadDestination.cases.Library.make({}) : destination) })
                    .run(focusControl(CreateRef));
            },
            ToggledEntryDetails: ($, { open }) => $.evolve({ entryDetailsOpen: open }),
            UpdatedEntryField: ($, { entryId, key, value }) => editDraft($.model, EditorState.updateEntry(entryId, Optic.replace(Optic.id<(typeof Portfolio.Entry)['Type']>().optionalKey(key), EditorState.nonEmptyText(value)))),
            UpdatedEntryKind: ($, { entryId, kind }) => editDraft($.model, EditorState.updateEntry(entryId, Struct.assign({ kind }))),
            ClearedEntryCover: ($, { entryId }) => editDraft($.model, EditorState.updateEntry(entryId, Struct.omit(['cover']))),
            ToggledSequence: ($) => $.evolve({ sequenceOpen: (sequenceOpen) => !sequenceOpen }),
            SelectedComposition: ($, { entryId, compositionId }) => $.evolve({ entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId, compositionId }), sequenceOpen: false }),
            RequestedUnpair: ($, { entryId, compositionId }) => $.run(Command.map(EditorState.MakeIds.make({ count: 1 }), ([id]) => EditorMessage.UnpairedComposition({ entryId, compositionId, second: Portfolio.Composition.fields.id.make(id) }))),
            UnpairedComposition: ($, { entryId, compositionId, second }) =>
                editDraft(
                    $.model,
                    EditorState.updateEntry(
                        entryId,
                        Struct.evolve({ compositions: Array.flatMap((candidate: (typeof Portfolio.Composition)['Type']) => (candidate.id === compositionId ? candidate.items.map((item, slot) => ({ ...candidate, id: slot === 0 ? candidate.id : second, items: [item] as const })) : [candidate])) }),
                    ),
                ),
            UpdatedCompositions: ($, { entryId, compositions }) => editDraft($.model, EditorState.updateEntry(entryId, Struct.assign({ compositions }))),
            SetHero: ($, { placement }) => editDraft($.model, EditorState.updateHero(placement ?? undefined)),
            SetEntryCover: ($, { entryId, placement }) => editDraft($.model, EditorState.updateEntry(entryId, Struct.assign({ cover: placement }))),
            UpdatedProfileField: ($, { name, value }) => editDraft($.model, EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey(name), EditorState.nonEmptyText(value)))),
            RequestedChooseHero: ($) => $.evolve({ uploadDestination: EditorState.UploadDestination.cases.Hero.make({}), tab: 'files' as const }),
            RequestedUploadForEntry: ($, { entryId }) => $.evolve({ uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entryId }), tab: 'files' as const }),
            SelectedAsset: ($, { id }) => $.evolve({ selectedAssetId: id }).run(focusControl(id === null ? FilesRef : FileDetailRef)),
            ConfirmedDeleteAsset: ($, { id }) => ($.model.busy === null ? $.evolve({ busy: 'deleting' as const, deleteError: null }).run(Command.map(EditorState.DeleteAsset.make({ id }), (outcome) => EditorMessage.CompletedDeleteAsset({ outcome }))) : $.model),
            CompletedDeleteAsset: ($, { outcome }) =>
                EditorState.DeleteAssetOutcome.match(outcome, {
                    Deleted: ({ id }) => $.set(editDraft($.model, Struct.evolve({ assets: Record.remove(id) }))).evolve({ busy: null, deleteError: null, selectedAssetId: (selectedId) => (selectedId === id ? null : selectedId) }),
                    Failed: ({ error }) => $.evolve({ busy: null, deleteError: error }).run(loadIncompleteUploadsCommand()),
                }),
            RefreshedIncompleteUploads: ($) => $.evolve({ incompleteUploads: EditorState.RecoveryLoad.Loading() }).run(loadIncompleteUploadsCommand()),
            CompletedLoadIncompleteUploads: ($, { outcome }) => $.evolve({ incompleteUploads: outcome }),
            ConfirmedDiscardUpload: ($, { upload }) => $.evolve({ discarding: true, discardError: null }).run(Command.map(EditorState.DiscardUpload.make({ upload }), (outcome) => EditorMessage.CompletedDiscardUpload({ outcome }))),
            CompletedDiscardUpload: ($, { outcome }) =>
                EditorState.DiscardUploadOutcome.match(outcome, {
                    Discarded: ({ upload }) =>
                        $.set(upload.status === 'removing' ? editDraft($.model, Struct.evolve({ assets: Record.remove(upload.id) })) : $.model)
                            .evolve({ discarding: false, discardError: null })
                            .run(loadIncompleteUploadsCommand()),
                    Failed: (failed) => $.evolve({ discarding: false, discardError: failed }),
                }),
            SetUploadDestination: ($, { destination }) => $.evolve({ uploadDestination: destination }),
            SelectedUploadItem: ($, { id }) => $.evolve({ selectedUploadId: id }),
            SetFileDestination: ($, { id, destination }) => $.evolve({ uploads: Array.map((item) => (item.id === id && EditorState.UploadStatus.guards.Queued(item.status) ? { ...item, destination } : item)) }),
            PickedUploadFiles: ($, { files }) => {
                const acceptedFiles = $.model.uploadDestination._tag === 'Hero' ? Array.take(files, EditorState.isPendingHero($.model.uploads) ? 0 : 1) : files;
                return $.evolve({
                    uploads: Array.appendAll(acceptedFiles.map((file) => ({ id: Asset.Id.make(SecureRandom.uuidV7Unsafe()), file, destination: $.model.uploadDestination, status: EditorState.UploadStatus.cases.Queued.make({}) }))),
                    uploadNotices: acceptedFiles.length < files.length ? ['Finish or remove queued hero file first'] : [],
                });
            },
            RejectedUploadFiles: ($, { reason, names }) =>
                $.evolve({ uploadNotices: [`${Labels.format.list(names)}: ${({ 'file-too-large': `Exceeds ${Labels.format.bytes(Asset.maxSize)} limit`, 'invalid-type': 'Unsupported file type', 'too-many-files': 'Too many files selected' } satisfies Record<FileDropRejectReason, string>)[reason]}`] }),
            StartedAllUploads: ($) => {
                const queuedUploads = $.model.uploads.filter(({ status }) => EditorState.UploadStatus.guards.Queued(status));
                return Array.isReadonlyArrayEmpty(queuedUploads) ? $.model : $.evolve({ uploadNotices: [], uploads: Array.map((item) => (EditorState.UploadStatus.guards.Queued(item.status) ? { ...item, status: EditorState.UploadStatus.cases.Waiting.make({}) } : item)) }).run(...queuedUploads.map(uploadFileCommand));
            },
            RetriedUpload: ($, { id }) =>
                Option.match(
                    Array.findFirst($.model.uploads, (candidate) => candidate.id === id),
                    { onNone: () => $.model, onSome: (item) => $.evolve({ uploads: markUpload(id, EditorState.UploadStatus.cases.Waiting.make({})) }).run(uploadFileCommand(item)) },
                ),
            RemovedUpload: ($, { id }) => {
                const next = $.evolve({ uploads: Array.filter((candidate) => candidate.id !== id), selectedUploadId: (selected) => (selected === id ? null : selected) });
                return $.model.uploads.some((candidate) => candidate.id === id && EditorState.UploadStatus.guards.Failed(candidate.status)) ? next.run(loadIncompleteUploadsCommand()) : next;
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
                            const next =
                                destination === undefined
                                    ? $.model
                                    : editDraft($.model, (draft) => {
                                          const draftWithAsset = { ...draft, assets: Record.set(draft.assets, asset.id, asset) };
                                          return EditorState.UploadDestination.match(destination, {
                                              Library: () => draftWithAsset,
                                              Hero: () => EditorState.updateHero(Array.headNonEmpty(Placement.fromAsset(asset)))(draftWithAsset),
                                              Entry: ({ id: entryId }) => {
                                                  const following = new Set(uploads.slice(index + 1).flatMap(({ status }) => (EditorState.UploadStatus.guards.Done(status) ? status.compositions : [])));
                                                  return EditorState.updateEntry(
                                                      entryId,
                                                      Struct.evolve({
                                                          compositions: (existing) => {
                                                              const [preceding, trailing] = Array.span(existing, (composition) => !following.has(composition.id));
                                                              return [...preceding, ...compositions, ...trailing];
                                                          },
                                                      }),
                                                  )(draftWithAsset);
                                              },
                                          });
                                      });
                            return $.set(next)
                                .evolve({ uploads: markUpload(id, EditorState.UploadStatus.cases.Done.make({ assetId: asset.id, compositions: compositions.map(Struct.get('id')) })) })
                                .run(loadIncompleteUploadsCommand());
                        },
                        Failed: ({ message }) => $.evolve({ uploads: markUpload(id, EditorState.UploadStatus.cases.Failed.make({ message })) }).run(loadIncompleteUploadsCommand()),
                    },
                    (status) => $.evolve({ uploads: markUpload(id, status) }),
                ),
            PickedIssue: ($, { path, snapshot }) => {
                const [first, second, third, fourth] = path;
                const composition = third === 'compositions' && Predicate.isNumber(fourth);
                const fallback = third === 'title' ? focusTitle : focusControl(HeadingRef);
                return UndefinedOr.match(first === 'entries' && Predicate.isNumber(second) ? snapshot.entries[second] : undefined, {
                    onDefined: (entry) =>
                        $.evolve({
                            tab: 'entries' as const,
                            entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId: entry.id, compositionId: composition ? (entry.compositions[fourth]?.id ?? null) : null }),
                            entryDetailsOpen: (open) => open || third === 'title',
                            uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entry.id }),
                        }).run(composition ? focusControl(ComposingRef) : fallback),
                    onUndefined: () =>
                        first === 'entries'
                            ? $.evolve({ tab: 'entries' as const, entriesPage: EditorState.EntriesPage.cases.List.make({ lastOpenedId: null }) }).run(focusControl(CreateRef))
                            : $.evolve({ tab: 'profile' as const }).run(first === 'hero' ? focusControl(HeroHeadingRef) : InputField.Focus.make({ container: FormRef, path })),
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
            const entriesList = (draft: typeof EditorState.Draft.Type, lastOpenedId: Portfolio['entries'][number]['id'] | null) => [
                h.div.attr('data-row', '').children(
                    Portfolio.Entry.fields.kind.literals.map((kind) =>
                        Button(h, { ...(kind === 'project' && { element: h.button.ref(CreateRef) }), onPress: EditorMessage.RequestedEntry({ kind }) })
                            .class('button', kind === 'project' ? 'button-outline' : 'button-ghost')
                            .children(`New ${kind}`),
                    ),
                ),
                Entries.List(h, {
                    entries: draft.portfolio.entries,
                    lastOpenedId,
                    rowRef: EntryRowRef,
                    isLocked: (keys) => model.uploads.some((item) => EditorState.isPendingUpload(item) && EditorState.UploadDestination.guards.Entry(item.destination) && keys.has(item.destination.id)),
                    onSelect: (entryId) => EditorMessage.OpenedEntry({ entryId, compositionId: null }),
                    onReorder: (entries) => EditorMessage.ReorderedEntries({ entries }),
                    onRemove: (prompt, keys) => EditorMessage.RequestedConfirmation({ prompt, action: ConfirmedAction.RemovedEntries({ keys }) }),
                }),
            ];
            return OverlayDrawer(h, {
                key: 'editor-dialog',
                open,
                id: popupId,
                title: 'Portfolio editor',
                side: 'end',
                variant: 'glass',
                initialFocus: 'close',
                blockedReason: model.busy === null ? undefined : ({ saving: 'Close once the draft saves', reloading: 'Close once the latest draft loads', deleting: 'Close once the file is deleted' } satisfies Record<NonNullable<(typeof EditorModel.Type)['busy']>, string>)[model.busy],
                description: EditorState.DraftLoad.match(model.document, { Loading: () => 'Loading draft…', Failed: () => 'Draft failed to load', Loaded: () => undefined }),
                onOpen: () => EditorMessage.RequestedClose(),
                children: () =>
                    h.div
                        .class('editor')
                        .attr('data-scroll', '')
                        .onMount(EditorState.KeepEdits({ draft: EditorState.DraftLoad.guards.Loaded(model.document) ? model.document.draft : null }))
                        .children(
                            Overlay(h, { key: 'overlay' }),
                            EditorState.DraftLoad.match(model.document, {
                                Loading: () => undefined,
                                Failed: ({ error }) =>
                                    h.div
                                        .class('editor-failure')
                                        .attr('data-stack', '')
                                        .children(RequestNotice(h, { error }), Button(h, { onPress: EditorMessage.RetriedLoad() }).class('button').children('Retry')),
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
                                                            .on('click', EditorMessage.ClickedSave({ publish: false }))
                                                            .children('Save draft'),
                                                        toolbar
                                                            .button({ element: h.button.class('button', 'button-ghost'), value: 'preview' })
                                                            .attrs({ type: 'button', disabled: isBusy ? '' : undefined })
                                                            .on('click', EditorMessage.ClickedPreview())
                                                            .children('Preview draft'),
                                                        toolbar
                                                            .button({ element: h.button.class('button'), value: 'publish' })
                                                            .attrs({ 'aria-describedby': uploadsHintId, form: formId, type: 'submit', disabled: isBusy || pendingCount > 0 ? '' : undefined })
                                                            .on('click', EditorMessage.ClickedSave({ publish: true }))
                                                            .children('Publish'),
                                                    ),
                                            }),
                                            h.output(draftStatus({ ...Struct.pick(model, ['busy', 'online', 'hasRestoredEdits', 'savedAs']), dirty: draft.portfolio !== draft.saved })),
                                            model.hasRestoredEdits
                                                ? Button(h, { props: { disabled: isBusy }, onPress: EditorMessage.RequestedConfirmation({ prompt: discard, action: ConfirmedAction.ConfirmedReloadDraft() }) })
                                                      .class('button', 'button-ghost')
                                                      .children(discard.title)
                                                : undefined,
                                            Option.match(Option.fromNullOr(model.saveError), {
                                                onNone: () => undefined,
                                                onSome: ({ error, portfolio }) =>
                                                    h.div(
                                                        RequestNotice(h, { error, onField: (path) => EditorMessage.PickedIssue({ path, snapshot: portfolio }) }),
                                                        EditorState.RequestError.matchOrElse(
                                                            error,
                                                            {
                                                                PreconditionFailed: ({ revision }) => {
                                                                    const replaceConfirmation = Labels.confirm('Replace newer draft', `Saves these edits over draft revision ${revision}. Published work changes on next publish`);
                                                                    return h.div.attr('data-row', '').children(
                                                                        Button(h, { props: { disabled: isBusy || pendingCount > 0 }, onPress: EditorMessage.RequestedConfirmation({ prompt: reload, action: ConfirmedAction.ConfirmedReloadDraft() }) })
                                                                            .class('button', 'button-ghost')
                                                                            .children(reload.title),
                                                                        Button(h, { props: { disabled: isBusy }, onPress: EditorMessage.RequestedConfirmation({ prompt: replaceConfirmation, action: ConfirmedAction.ConfirmedReplaceDraft({ revision }) }) })
                                                                            .class('button', 'button-ghost')
                                                                            .children(replaceConfirmation.title),
                                                                    );
                                                                },
                                                            },
                                                            () => undefined,
                                                        ),
                                                    ),
                                            }),
                                            model.reloadError === null ? undefined : RequestNotice(h, { error: model.reloadError }),
                                            model.deleteError === null ? undefined : RequestNotice(h, { error: model.deleteError, conflict: 'Saved or published work uses file. Remove its placements and publish before deleting' }),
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
                                                        EditorState.EntriesPage.matchOrElse(model.entriesPage, { List: ({ lastOpenedId }) => entriesList(draft, lastOpenedId) }, (opened) =>
                                                            Array.findFirst(draft.portfolio.entries, ({ id }) => id === opened.entryId).pipe(
                                                                Option.match({
                                                                    onNone: () => entriesList(draft, null),
                                                                    onSome: (entry) => {
                                                                        const title = Portfolio.Entry.label(entry);
                                                                        return EditorState.EntriesPage.guards.Picker(opened)
                                                                            ? [
                                                                                  heading(
                                                                                      `Add to ${title}`,
                                                                                      Button(h, { onPress: EditorMessage.OpenedEntry({ entryId: entry.id, compositionId: null }) })
                                                                                          .class('button', 'button-ghost')
                                                                                          .children(Icon(h, ArrowLeft), 'Back to entry'),
                                                                                  ),
                                                                                  LibraryPicker(h, {
                                                                                      key: `picker-${entry.id}-${opened.assetId ?? 'none'}`,
                                                                                      props: { assets: draft.assets, assetId: opened.assetId },
                                                                                      onEmit: { SelectedAsset: ({ assetId }) => EditorMessage.PickedAsset({ assetId }), AddedCompositions: ({ compositions }) => EditorMessage.AddedCompositions({ entryId: entry.id, compositions }) },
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
                                                                                          Button(h, { onPress: EditorMessage.ReturnedToEntries({ lastOpenedId: entry.id }) })
                                                                                              .class('button', 'button-ghost')
                                                                                              .children('Back to entries'),
                                                                                      ),
                                                                                      Entries.Fields(h, {
                                                                                          entry,
                                                                                          detailsOpen: model.entryDetailsOpen,
                                                                                          onToggleDetails: (expanded) => EditorMessage.ToggledEntryDetails({ open: expanded }),
                                                                                          onField: (key, value) => EditorMessage.UpdatedEntryField({ entryId: entry.id, key, value }),
                                                                                          onKind: (kind) => EditorMessage.UpdatedEntryKind({ entryId: entry.id, kind }),
                                                                                          onClearCover: EditorMessage.ClearedEntryCover({ entryId: entry.id }),
                                                                                      }),
                                                                                      Compositions(h, {
                                                                                          assets: draft.assets,
                                                                                          entry,
                                                                                          selectedId: opened.compositionId,
                                                                                          sequenceOpen: model.sequenceOpen,
                                                                                          editorRef: ComposingRef,
                                                                                          onToggleSequence: EditorMessage.ToggledSequence(),
                                                                                          onSelect: (compositionId) => EditorMessage.SelectedComposition({ entryId: entry.id, compositionId }),
                                                                                          onUpload: EditorMessage.RequestedUploadForEntry({ entryId: entry.id }),
                                                                                          onAddFromLibrary: EditorMessage.OpenedPicker({ entryId: entry.id, assetId: null }),
                                                                                          onUnpair: (compositionId) => EditorMessage.RequestedUnpair({ entryId: entry.id, compositionId }),
                                                                                          onUpdateCompositions: (compositions) => EditorMessage.UpdatedCompositions({ entryId: entry.id, compositions }),
                                                                                          onRemove: (prompt, compositions) => EditorMessage.RequestedConfirmation({ prompt, action: ConfirmedAction.UpdatedCompositions({ entryId: entry.id, compositions }) }),
                                                                                          onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                                                          onUseCover: (placement) => EditorMessage.SetEntryCover({ entryId: entry.id, placement }),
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
                                                            UploadQueue(h, {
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
                                                                onAddToEntry: (entryId, assetId) => EditorMessage.OpenedPicker({ entryId, assetId }),
                                                            }),
                                                            IncompleteUploads(h, {
                                                                incompleteUploads: model.incompleteUploads,
                                                                discarding: model.discarding,
                                                                discardError: model.discardError,
                                                                uploadItems: model.uploads,
                                                                onRefresh: EditorMessage.RefreshedIncompleteUploads(),
                                                                onDiscard: (prompt, upload) => EditorMessage.RequestedConfirmation({ prompt, action: ConfirmedAction.ConfirmedDiscardUpload({ upload }) }),
                                                            }),
                                                            LibraryPanel(h, {
                                                                assets: draft.assets,
                                                                portfolio: draft.portfolio,
                                                                published: h.props.published,
                                                                selectedId: model.selectedAssetId,
                                                                filesRef: FilesRef,
                                                                detailRef: FileDetailRef,
                                                                onSelect: (id) => EditorMessage.SelectedAsset({ id }),
                                                                onAddToEntry: (entryId, assetId) => EditorMessage.OpenedPicker({ entryId, assetId }),
                                                                onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                                                                onDelete: (prompt, id) => EditorMessage.RequestedConfirmation({ prompt, action: ConfirmedAction.ConfirmedDeleteAsset({ id }) }),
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
                                                                            ...ProfileFields(h, {
                                                                                portfolio: draft.portfolio,
                                                                                assets: draft.assets,
                                                                                issue: Option.fromNullOr(model.saveError).pipe(Option.map(Struct.get('error')), Option.filter(EditorState.RequestError.guards.SchemaError), Option.map(Struct.get('issue'))),
                                                                                heroHeadingRef: HeroHeadingRef,
                                                                                onField: (name, value) => EditorMessage.UpdatedProfileField({ name, value }),
                                                                                onHero: (placement) => EditorMessage.SetHero({ placement: placement ?? null }),
                                                                                onChooseHero: EditorMessage.RequestedChooseHero(),
                                                                                onSignOut: isUnsaved(model) ? EditorMessage.RequestedConfirmation({ prompt: signOut, action: ConfirmedAction.ConfirmedSignOut() }) : undefined,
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
            });
        },
    }),
    [Question.layer, UploadFile.layer],
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorPanel };
