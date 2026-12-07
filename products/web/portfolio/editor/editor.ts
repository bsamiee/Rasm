import '#/editor/editor.css';
import { Lucide } from '@rasm/web-ui/icons/lucide';
import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Reorderable } from '@rasm/web-ui/interaction/reorderable';
import { Array, Effect, Match, Optic, Option, Record, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Command, Component, Mount, type Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button, Dialog, Form, FormFocusInvalid, Tabs, Toolbar } from 'effect/ui/kit';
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
import { Recovery } from '#/model/api';
import { AssetId, uploadLimit } from '#/model/asset';
import { Composition, Placement } from '#/model/placement';
import { Entry, Portfolio } from '#/model/portfolio';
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
        draftStatus: Schema.Literals(['loading', 'failed', 'ready']),
        loadError: Schema.NullOr(EditorState.RequestError),
        draft: Schema.NullOr(EditorState.Draft),
        workspace: EditorState.Workspace,
        tab: EditorState.Tab,
        entryDetailsOpen: Schema.Boolean,
        chosenAsset: Schema.NullOr(AssetId),
        saving: Schema.Boolean,
        reloading: Schema.Boolean,
        deleting: Schema.Boolean,
        pendingPublish: Schema.Boolean,
        saveResult: Schema.NullOr(Schema.Struct({ publish: Schema.Boolean })),
        saveError: Schema.NullOr(Schema.Struct({ error: EditorState.RequestError, portfolio: Schema.toType(Portfolio) })),
        reloadError: Schema.NullOr(EditorState.RequestError),
        deleteError: Schema.NullOr(EditorState.RequestError),
        recoveryStatus: Schema.Literals(['loading', 'failed', 'ready']),
        recovery: Schema.Array(Recovery),
        recoveryError: Schema.NullOr(EditorState.RequestError),
        discarding: Schema.Boolean,
        discardError: Schema.NullOr(Schema.Struct({ upload: Recovery, error: EditorState.RequestError })),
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
    CompletedLoadDraft: { outcome: EditorState.LoadDraftOutcome },
    CompletedReloadDraft: { outcome: EditorState.LoadDraftOutcome },
    ArmedSubmit: { publish: Schema.Boolean },
    SubmittedForm: {},
    ConfirmedReplaceDraft: { revision: Schema.Natural },
    ConfirmedReloadDraft: {},
    CompletedSaveDraft: { outcome: EditorState.SaveDraftOutcome },
    ClickedPreview: {},
    SelectedTab: { tab: EditorState.Tab },
    OpenedEntry: { entry: Entry.fields.id, composition: Schema.NullOr(Composition.fields.id) },
    ReturnedToEntries: { last: Schema.NullOr(Entry.fields.id) },
    OpenedPlace: { entry: Entry.fields.id, asset: Schema.NullOr(AssetId) },
    ChangedPlaceAsset: { asset: Schema.NullOr(AssetId) },
    AddedPlacedCompositions: { entry: Entry.fields.id, compositions: Composition.pipe(Schema.toType, Schema.Array) },
    CreatedEntry: { kind: Entry.fields.kind },
    ToggledEntrySelection: { id: Schema.String, checked: Schema.Boolean },
    ReorderedEntries: { from: Schema.Int, to: Schema.Int },
    MovedEntries: { movedIds: Schema.Array(Schema.String), targetId: Schema.String },
    RemovedEntries: { keys: Schema.Array(Schema.String) },
    ToggledEntryDetails: { open: Schema.Boolean },
    UpdatedEntryField: { entry: Entry.fields.id, key: Schema.Literals(['title', 'year', 'location', 'description', 'role', 'credits']), value: Schema.String },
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
    UpdatedProfileField: { name: Schema.Literals(['name', 'introduction', 'email']), value: Schema.String },
    RequestedChooseHero: {},
    RequestedUploadForEntry: { entry: Entry.fields.id },
    ChoseLibraryAsset: { id: Schema.NullOr(AssetId) },
    ConfirmedDeleteAsset: { id: AssetId },
    CompletedDeleteAsset: { outcome: EditorState.DeleteAssetOutcome },
    RefreshedRecovery: {},
    CompletedLoadRecovery: { outcome: EditorState.LoadRecoveryOutcome },
    ConfirmedDiscardUpload: { upload: Recovery },
    CompletedDiscardUpload: { outcome: EditorState.DiscardUploadOutcome },
    SetUploadDestination: { destination: EditorState.UploadDestination },
    SelectedUploadItem: { id: Schema.NullOr(Schema.String) },
    SetFileDestination: { id: Schema.String, destination: EditorState.UploadDestination },
    PickedUploadFiles: { files: Schema.Array(Schema.declare((input): input is File => input instanceof File)) },
    RejectedUploadFiles: { reason: Schema.Literals(['file-too-large', 'invalid-type', 'too-many-files']), names: Schema.Array(Schema.String) },
    StartedAllUploads: {},
    RetriedUpload: { id: Schema.String },
    RemovedUpload: { id: Schema.String },
    ClearedCompletedUploads: {},
    ReceivedUploadEvent: { event: Uploader.Event },
    LocatedField: { path: Schema.Array(Schema.Union([Schema.String, Schema.Int])), snapshot: Schema.toType(Portfolio) },
    CompletedFocus: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachBeforeUnload = (isDirty: () => boolean) =>
    Effect.sync(() => {
        const abort = new AbortController();
        globalThis.addEventListener(
            'beforeunload',
            (event) => {
                if (isDirty()) {
                    event.preventDefault();
                }
            },
            { signal: abort.signal },
        );
        return abort;
    });

const releaseAbort = (abort: AbortController) =>
    Effect.sync(() => {
        abort.abort();
    });

const syncDirtyFlag = (setDirty: (value: boolean) => void) => (next: { readonly dirty: boolean }) =>
    Effect.sync(() => {
        setDirty(next.dirty);
    });

const MountUnsavedGuard = Mount.make('UnsavedGuard', { args: Schema.Struct({ dirty: Schema.Boolean }) }, (_node: HTMLElement, initialArgs, changes) =>
    Effect.gen(function* () {
        let { dirty } = initialArgs;
        yield* Effect.acquireRelease(
            attachBeforeUnload(() => dirty),
            releaseAbort,
        );
        yield* changes.pipe(
            Stream.runForEach(
                syncDirtyFlag((value) => {
                    dirty = value;
                }),
            ),
            Effect.forkScoped,
        );
        return Component.noop;
    }),
);

const isBusy = (model: EditorModel): boolean => model.saving || model.deleting || model.reloading;

const statusLabel = (model: EditorModel): string => {
    if (model.reloading) {
        return 'Loading latest draft…';
    }
    if (model.saving) {
        return 'Saving…';
    }
    if (model.draft !== null && model.draft.portfolio !== model.draft.saved) {
        return 'Unsaved draft';
    }
    if (model.saveResult !== null) {
        return model.saveResult.publish ? 'Draft saved and published' : 'Draft saved. Published work unchanged';
    }
    return 'Private draft';
};

const focusControl = <T extends HTMLElement>(ref: Renderer.Ref<T>) => HtmlCommand.focus(ref, () => EditorMessage.CompletedFocus());

const loadDraftCommand = () => Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedLoadDraft({ outcome }));
const reloadDraftCommand = () => Command.map(EditorState.LoadDraft.make({}), (outcome) => EditorMessage.CompletedReloadDraft({ outcome }));
const loadRecoveryCommand = () => Command.map(EditorState.LoadRecovery.make({}), (outcome) => EditorMessage.CompletedLoadRecovery({ outcome }));
const saveDraftCommand = (args: { readonly portfolio: Portfolio; readonly assets: (typeof EditorState.Draft.Type)['assets']; readonly revision: number; readonly publish: boolean }) => Command.map(EditorState.SaveDraft.make(args), (outcome) => EditorMessage.CompletedSaveDraft({ outcome }));
const deleteAssetCommand = (id: typeof AssetId.Type) => Command.map(EditorState.DeleteAsset.make({ id }), (outcome) => EditorMessage.CompletedDeleteAsset({ outcome }));
const discardUploadCommand = (upload: Recovery) => Command.map(EditorState.DiscardUpload.make({ upload }), (outcome) => EditorMessage.CompletedDiscardUpload({ outcome }));
const uploadFileCommand = (args: { readonly id: string; readonly destination: typeof EditorState.UploadDestination.Type }) => Command.map(Uploader.UploadFile.make(args), (event) => EditorMessage.ReceivedUploadEvent({ event }));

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
            draftStatus: 'loading' as const,
            loadError: null,
            draft: null,
            workspace: { _tag: 'Entries' as const, last: null },
            tab: 'entries' as const,
            entryDetailsOpen: false,
            chosenAsset: null,
            saving: false,
            reloading: false,
            deleting: false,
            pendingPublish: false,
            saveResult: null,
            saveError: null,
            reloadError: null,
            deleteError: null,
            recoveryStatus: 'loading' as const,
            recovery: [],
            recoveryError: null,
            discarding: false,
            discardError: null,
            uploadDestination: { _tag: 'Library' as const },
            uploads: [],
            uploadNotices: [],
            selectedUploadId: null,
            selectedEntryIds: [],
            selectedCompositionIds: [],
            choosingComposition: false,
        }).run(loadDraftCommand(), loadRecoveryCommand()),
    onPropsChange: (props, prev) => (props.open && !prev.open ? EditorMessage.OpenedDialog() : undefined),
    update: {
        OpenedDialog: ($) => ($.model.draftStatus === 'failed' ? $.evolve({ draftStatus: 'loading' as const, loadError: null }).run(loadRecoveryCommand(), loadDraftCommand()) : $.run(loadRecoveryCommand())),
        RequestedClose: ($) => (isBusy($.model) ? $.model : $.send(SiteState.key, SiteState.SharedMessage.ClosedEditor())),
        RetriedLoad: ($) => $.evolve({ draftStatus: 'loading' as const, loadError: null }).run(loadDraftCommand()),
        CompletedLoadDraft: ($, { outcome }) =>
            EditorState.LoadDraftOutcome.match(outcome, {
                Loaded: ({ draft }) => $.evolve({ draftStatus: 'ready' as const, loadError: null, draft }),
                Failed: ({ error }) => $.evolve({ draftStatus: 'failed' as const, loadError: error }),
            }),
        CompletedReloadDraft: ($, { outcome }) =>
            EditorState.LoadDraftOutcome.match(outcome, {
                Loaded: ({ draft }) => $.evolve({ reloading: false, reloadError: null, saveError: null, saveResult: null, draft }).run(focusControl(SaveRef)),
                Failed: ({ error }) => $.evolve({ reloading: false, reloadError: error }),
            }),
        ArmedSubmit: ($, { publish }) => $.evolve({ pendingPublish: publish }),
        SubmittedForm: ($) => {
            if ($.model.draft === null || isBusy($.model)) {
                return $.model;
            }
            const publish = $.model.pendingPublish && !$.model.uploads.some(EditorState.isPendingUpload);
            return $.evolve({ saving: true, pendingPublish: false, saveError: null }).run(saveDraftCommand({ portfolio: $.model.draft.portfolio, assets: $.model.draft.assets, revision: $.model.draft.revision, publish }));
        },
        ConfirmedReplaceDraft: ($, { revision }) => {
            if ($.model.draft === null || isBusy($.model)) {
                return $.model;
            }
            return $.evolve({ saving: true, saveError: null }).run(saveDraftCommand({ portfolio: $.model.draft.portfolio, assets: $.model.draft.assets, revision, publish: false }));
        },
        ConfirmedReloadDraft: ($) => (isBusy($.model) || $.model.uploads.some(EditorState.isPendingUpload) ? $.model : $.evolve({ reloading: true, reloadError: null }).run(reloadDraftCommand())),
        CompletedSaveDraft: ($, { outcome }) =>
            EditorState.SaveDraftOutcome.match(outcome, {
                Saved: ({ portfolio, assets, revision, publish }) => {
                    const nextDraft = $.model.draft === null ? null : { ...$.model.draft, saved: portfolio, revision };
                    const updated = $.evolve({ saving: false, saveError: null, saveResult: { publish }, draft: nextDraft });
                    return publish ? updated.send(SiteState.key, SiteState.SharedMessage.PublishedRevised({ published: { portfolio, assets } })) : updated;
                },
                Failed: ({ error, portfolio }) => {
                    const next = $.evolve({ saving: false, saveError: { error, portfolio } });
                    return error._tag === 'SchemaError' && Object.keys(error.fields).some((key) => key === 'name' || key === 'introduction' || key === 'email') ? next.run(FormFocusInvalid.make({ ref: FormRef })) : next;
                },
            }),
        ClickedPreview: ($) => ($.model.draft === null || isBusy($.model) ? $.model : $.send(SiteState.key, SiteState.SharedMessage.SetPreview({ preview: EditorState.toPortfolioData($.model.draft) })).send(SiteState.key, SiteState.SharedMessage.ClosedEditor())),
        SelectedTab: ($, { tab }) => $.evolve({ tab }),
        OpenedEntry: ($, { entry, composition }) => {
            const found = $.model.draft?.portfolio.entries.find((item) => item.id === entry);
            return $.evolve({
                tab: 'entries' as const,
                workspace: { _tag: 'Entry' as const, entry, composition },
                entryDetailsOpen: found?.title === undefined,
                uploadDestination: { _tag: 'Entry' as const, id: entry },
                selectedCompositionIds: [],
                choosingComposition: false,
            }).run(focusControl(HeadingRef));
        },
        ReturnedToEntries: ($, { last }) => $.evolve({ workspace: { _tag: 'Entries' as const, last }, selectedCompositionIds: [], choosingComposition: false }),
        OpenedPlace: ($, { entry, asset }) =>
            $.evolve({
                tab: 'entries' as const,
                workspace: { _tag: 'Place' as const, entry, asset },
                uploadDestination: { _tag: 'Entry' as const, id: entry },
            }).run(focusControl(HeadingRef)),
        ChangedPlaceAsset: ($, { asset }) => ($.model.workspace._tag === 'Place' ? $.evolve({ workspace: { ...$.model.workspace, asset } }) : $.model),
        AddedPlacedCompositions: ($, { entry, compositions }) => {
            if ($.model.draft === null) {
                return $.model;
            }
            const firstId = compositions[0]?.id ?? null;
            return $.evolve({
                draft: EditorState.updateEntry(entry, Struct.evolve({ compositions: Array.appendAll(compositions) }))($.model.draft),
                workspace: { _tag: 'Entry' as const, entry, composition: firstId },
                tab: 'entries' as const,
            }).run(focusControl(HeadingRef));
        },
        CreatedEntry: ($, { kind }) => {
            if ($.model.draft === null) {
                return $.model;
            }
            const created = Entry.make({ id: Entry.fields.id.make(SecureRandom.uuidV7Unsafe()), kind });
            return $.evolve({
                draft: EditorState.updatePortfolio(Optic.id<Portfolio>().key('entries').modify(Array.append(created)))($.model.draft),
                tab: 'entries' as const,
                workspace: { _tag: 'Entry' as const, entry: created.id, composition: null },
                entryDetailsOpen: true,
                uploadDestination: { _tag: 'Entry' as const, id: created.id },
            }).run(focusControl(TitleRef));
        },
        ToggledEntrySelection: ($, { id, checked }) => $.evolve({ selectedEntryIds: Reorderable.toggleSelection($.model.selectedEntryIds, id, checked) }),
        ReorderedEntries: ($, { from, to }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updatePortfolio(
                          Optic.id<Portfolio>()
                              .key('entries')
                              .modify((entries) => Reorderable.moveByIndex(entries, from, to)),
                      )($.model.draft),
                  }),
        MovedEntries: ($, { movedIds, targetId }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updatePortfolio(
                          Optic.id<Portfolio>()
                              .key('entries')
                              .modify((entries) =>
                                  Reorderable.moveSelection(
                                      entries.map((entry) => ({ ...entry, label: Labels.entryTitle(entry) })),
                                      new Set(movedIds),
                                      targetId,
                                  ).map(({ label: _, ...entry }) => entry),
                              ),
                      )($.model.draft),
                  }),
        RemovedEntries: ($, { keys }) => {
            if ($.model.draft === null) {
                return $.model;
            }
            const removed = new Set(keys);
            const nextDest = $.model.uploadDestination._tag === 'Entry' && removed.has($.model.uploadDestination.id) ? { _tag: 'Library' as const } : $.model.uploadDestination;
            return $.evolve({
                draft: EditorState.updatePortfolio(
                    Optic.id<Portfolio>()
                        .key('entries')
                        .modify(Array.filter((candidate) => !removed.has(candidate.id))),
                )($.model.draft),
                uploadDestination: nextDest,
                selectedEntryIds: $.model.selectedEntryIds.filter((id) => !removed.has(id)),
            }).run(focusControl(CreateRef));
        },
        ToggledEntryDetails: ($, { open }) => $.evolve({ entryDetailsOpen: open }),
        UpdatedEntryField: ($, { entry, key, value }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updateEntry(entry, Optic.replace(Optic.id<Entry>().optionalKey(key), EditorState.entered(value)))($.model.draft),
                  }),
        UpdatedEntryKind: ($, { entry, kind }) => ($.model.draft === null ? $.model : $.evolve({ draft: EditorState.updateEntry(entry, Struct.assign({ kind }))($.model.draft) })),
        ClearedEntryCover: ($, { entry }) => ($.model.draft === null ? $.model : $.evolve({ draft: EditorState.updateEntry(entry, Struct.omit(['cover']))($.model.draft) })),
        ToggledChoosingComposition: ($) => $.evolve({ choosingComposition: !$.model.choosingComposition }),
        SelectedComposition: ($, { entry, composition }) => $.evolve({ workspace: { _tag: 'Entry' as const, entry, composition }, choosingComposition: false }),
        ToggledCompositionSelection: ($, { id, checked }) => $.evolve({ selectedCompositionIds: Reorderable.toggleSelection($.model.selectedCompositionIds, id, checked) }),
        ReorderedCompositions: ($, { entry, from, to }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updateEntry(entry, Struct.evolve({ compositions: (items) => Reorderable.moveByIndex(items, from, to) }))($.model.draft),
                  }),
        MovedCompositions: ($, { entry, movedIds, targetId }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updateEntry(
                          entry,
                          Struct.evolve({
                              compositions: (items) =>
                                  Reorderable.moveSelection(
                                      items.map((item) => ({ ...item, label: Labels.compositionLabel(item) })),
                                      new Set(movedIds),
                                      targetId,
                                  ).map(({ label: _, ...item }) => item),
                          }),
                      )($.model.draft),
                  }),
        UpdatedCompositions: ($, { entry, compositions }) => ($.model.draft === null ? $.model : $.evolve({ draft: EditorState.updateEntry(entry, Struct.assign({ compositions }))($.model.draft) })),
        SetHero: ($, { placement }) => ($.model.draft === null ? $.model : $.evolve({ draft: EditorState.updateHero(placement ?? undefined)($.model.draft) })),
        SetEntryCover: ($, { entry, placement }) => ($.model.draft === null ? $.model : $.evolve({ draft: EditorState.updateEntry(entry, Struct.assign({ cover: placement }))($.model.draft) })),
        UpdatedProfileField: ($, { name, value }) =>
            $.model.draft === null
                ? $.model
                : $.evolve({
                      draft: EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey(name), EditorState.entered(value)))($.model.draft),
                  }),
        RequestedChooseHero: ($) => $.evolve({ uploadDestination: { _tag: 'Hero' as const }, tab: 'files' as const }),
        RequestedUploadForEntry: ($, { entry }) => $.evolve({ uploadDestination: { _tag: 'Entry' as const, id: entry }, tab: 'files' as const }),
        ChoseLibraryAsset: ($, { id }) => $.evolve({ chosenAsset: id }).run(focusControl(id === null ? FilesRef : FileDetailRef)),
        ConfirmedDeleteAsset: ($, { id }) => (isBusy($.model) ? $.model : $.evolve({ deleting: true, deleteError: null }).run(deleteAssetCommand(id))),
        CompletedDeleteAsset: ($, { outcome }) =>
            EditorState.DeleteAssetOutcome.match(outcome, {
                Deleted: ({ id }) =>
                    $.evolve({
                        deleting: false,
                        deleteError: null,
                        chosenAsset: $.model.chosenAsset === id ? null : $.model.chosenAsset,
                        draft: $.model.draft === null ? null : { ...$.model.draft, assets: Record.remove($.model.draft.assets, id) },
                    }),
                Failed: ({ error }) => $.evolve({ deleting: false, deleteError: error }).run(loadRecoveryCommand()),
            }),
        RefreshedRecovery: ($) => $.evolve({ recoveryStatus: 'loading' as const, recoveryError: null }).run(loadRecoveryCommand()),
        CompletedLoadRecovery: ($, { outcome }) =>
            EditorState.LoadRecoveryOutcome.match(outcome, {
                Loaded: ({ uploads }) => $.evolve({ recoveryStatus: 'ready' as const, recovery: uploads, recoveryError: null }),
                Failed: ({ error }) => $.evolve({ recoveryStatus: 'failed' as const, recoveryError: error }),
            }),
        ConfirmedDiscardUpload: ($, { upload }) => $.evolve({ discarding: true, discardError: null }).run(discardUploadCommand(upload)),
        CompletedDiscardUpload: ($, { outcome }) =>
            EditorState.DiscardUploadOutcome.match(outcome, {
                Discarded: ({ upload }) =>
                    $.evolve({
                        discarding: false,
                        discardError: null,
                        draft: upload.status === 'removing' && $.model.draft !== null ? { ...$.model.draft, assets: Record.remove($.model.draft.assets, upload.id) } : $.model.draft,
                    }).run(loadRecoveryCommand()),
                Failed: ({ upload, error }) => $.evolve({ discarding: false, discardError: { upload, error } }),
            }),
        SetUploadDestination: ($, { destination }) => $.evolve({ uploadDestination: destination }),
        SelectedUploadItem: ($, { id }) => $.evolve({ selectedUploadId: id }),
        SetFileDestination: ($, { id, destination }) =>
            $.evolve({
                uploads: $.model.uploads.map((item) => (item.id === id && item.status === 'queued' && item.assetId === null ? { ...item, destination } : item)),
            }),
        PickedUploadFiles: ($, { files }) => {
            const added: (typeof EditorState.UploadItem.Type)[] = [];
            const notices: string[] = [];
            for (const file of files) {
                const pendingHero = EditorState.isPendingHero([...$.model.uploads, ...added]);
                if ($.model.uploadDestination._tag === 'Hero' && pendingHero) {
                    notices.push('Finish or remove queued hero file first');
                } else {
                    const id = SecureRandom.uuidV7Unsafe();
                    Uploader.stash(id, file);
                    added.push({
                        id,
                        name: file.name,
                        type: file.type,
                        size: file.size,
                        destination: $.model.uploadDestination,
                        status: 'queued',
                        uploaded: 0,
                        total: file.size,
                        error: null,
                        assetId: null,
                        compositionIds: [],
                    });
                }
            }
            return $.evolve({
                uploads: [...$.model.uploads, ...added],
                uploadNotices: notices,
            });
        },
        RejectedUploadFiles: ($, { reason, names }) => {
            const detail = Match.value(reason).pipe(
                Match.when('file-too-large', () => `Exceeds ${Labels.format.bytes(uploadLimit)} limit`),
                Match.when('invalid-type', () => 'Unsupported file type'),
                Match.when('too-many-files', () => 'Too many files selected'),
                Match.exhaustive,
            );
            return $.evolve({ uploadNotices: [`${Labels.format.list(names)}: ${detail}`] });
        },
        StartedAllUploads: ($) => {
            const toStart = $.model.uploads.filter(({ status }) => status === 'queued');
            if (toStart.length === 0) {
                return $.model;
            }
            return $.evolve({
                uploadNotices: [],
                uploads: $.model.uploads.map((item) => (item.status === 'queued' ? { ...item, status: 'reading' as const, error: null } : item)),
            }).run(...toStart.map(({ id, destination }) => uploadFileCommand({ id, destination })));
        },
        RetriedUpload: ($, { id }) => {
            const item = $.model.uploads.find((candidate) => candidate.id === id);
            if (item === undefined) {
                return $.model;
            }
            return $.evolve({
                uploads: $.model.uploads.map((candidate) => (candidate.id === id ? { ...candidate, status: 'reading' as const, error: null, uploaded: 0 } : candidate)),
            }).run(uploadFileCommand({ id, destination: item.destination }));
        },
        RemovedUpload: ($, { id }) => {
            const removed = $.model.uploads.find((candidate) => candidate.id === id);
            Uploader.drop(id);
            const next = $.evolve({
                uploads: $.model.uploads.filter((candidate) => candidate.id !== id),
                selectedUploadId: $.model.selectedUploadId === id ? null : $.model.selectedUploadId,
            });
            return removed !== undefined && removed.assetId !== null && removed.status !== 'done' ? next.run(loadRecoveryCommand()) : next;
        },
        ClearedCompletedUploads: ($) => {
            const doneIds = $.model.uploads.filter(({ status }) => status === 'done').map(({ id }) => id);
            Uploader.clear(doneIds);
            const doneSet = new Set(doneIds);
            return $.evolve({
                uploads: $.model.uploads.filter(({ id }) => !doneSet.has(id)),
                selectedUploadId: $.model.selectedUploadId !== null && doneSet.has($.model.selectedUploadId) ? null : $.model.selectedUploadId,
            });
        },
        ReceivedUploadEvent: ($, { event }) =>
            Uploader.Event.match(event, {
                Reading: ({ id }) => $.evolve({ uploads: $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'reading' as const } : item)) }),
                Prepared: ({ id, assetId, compositionIds }) =>
                    $.evolve({
                        uploads: $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'uploading' as const, assetId, compositionIds } : item)),
                    }),
                Progress: ({ id, uploaded, total }) =>
                    $.evolve({
                        uploads: $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'uploading' as const, uploaded, total } : item)),
                    }),
                Saving: ({ id }) => $.evolve({ uploads: $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'saving' as const } : item)) }),
                Completed: ({ id, asset, compositions }) => {
                    const index = $.model.uploads.findIndex((item) => item.id === id);
                    const finished = index === -1 ? undefined : $.model.uploads[index];
                    const following = new Set($.model.uploads.slice(index + 1).flatMap((item) => item.compositionIds));
                    const nextUploads = $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'done' as const, uploaded: item.total, assetId: asset.id, error: null } : item));
                    const currentDraft = $.model.draft;
                    const nextDraft =
                        currentDraft === null || finished === undefined
                            ? currentDraft
                            : EditorState.UploadDestination.match(finished.destination, {
                                  Library: () => ({ ...currentDraft, assets: Record.set(currentDraft.assets, asset.id, asset) }),
                                  Hero: () => EditorState.updateHero(Array.headNonEmpty(Placement.fromAsset(asset)))({ ...currentDraft, assets: Record.set(currentDraft.assets, asset.id, asset) }),
                                  Entry: ({ id: entryId }) =>
                                      EditorState.updateEntry(
                                          entryId,
                                          Struct.evolve({ compositions: EditorState.placeBefore(following, compositions) }),
                                      )({
                                          ...currentDraft,
                                          assets: Record.set(currentDraft.assets, asset.id, asset),
                                      }),
                              });
                    return $.evolve({ uploads: nextUploads, draft: nextDraft }).run(loadRecoveryCommand());
                },
                Failed: ({ id, message }) =>
                    $.evolve({
                        uploads: $.model.uploads.map((item) => (item.id === id ? { ...item, status: 'failed' as const, error: message } : item)),
                    }).run(loadRecoveryCommand()),
            }),
        LocatedField: ($, { path, snapshot }) => {
            const [first, second, third, fourth] = path;
            if (first === 'entries' && typeof second === 'number') {
                const found = snapshot.entries[second];
                if (found === undefined) {
                    return $.evolve({ tab: 'entries' as const, workspace: { _tag: 'Entries' as const, last: null } }).run(focusControl(CreateRef));
                }
                if (third === 'compositions' && typeof fourth === 'number') {
                    const composition = found.compositions[fourth]?.id ?? null;
                    return $.evolve({
                        tab: 'entries' as const,
                        workspace: { _tag: 'Entry' as const, entry: found.id, composition },
                        uploadDestination: { _tag: 'Entry' as const, id: found.id },
                    }).run(focusControl(ComposingRef));
                }
                if (third === 'title') {
                    return $.evolve({
                        tab: 'entries' as const,
                        workspace: { _tag: 'Entry' as const, entry: found.id, composition: null },
                        entryDetailsOpen: true,
                        uploadDestination: { _tag: 'Entry' as const, id: found.id },
                    }).run(focusControl(TitleRef));
                }
                return $.evolve({
                    tab: 'entries' as const,
                    workspace: { _tag: 'Entry' as const, entry: found.id, composition: null },
                    uploadDestination: { _tag: 'Entry' as const, id: found.id },
                }).run(focusControl(HeadingRef));
            }
            if (first === 'entries') {
                return $.evolve({ tab: 'entries' as const, workspace: { _tag: 'Entries' as const, last: null } }).run(focusControl(CreateRef));
            }
            if (first === 'hero') {
                return $.evolve({ tab: 'profile' as const }).run(focusControl(HeroHeadingRef));
            }
            return $.evolve({ tab: 'profile' as const }).run(FormFocusInvalid.make({ ref: FormRef }));
        },
        CompletedFocus: ($) => $.model,
    },
    view: (h, model) => {
        const { open, popupId } = h.props;
        const working = isBusy(model);
        const pendingCount = model.uploads.filter(EditorState.isPendingUpload).length;
        const dirty = (model.draft !== null && model.draft.portfolio !== model.draft.saved) || pendingCount > 0;
        const fieldErrors = model.saveError?.error._tag === 'SchemaError' ? model.saveError.error.fields : {};
        const renderSaveError = (saveError: NonNullable<EditorModel['saveError']>) =>
            h.div(
                RequestAlert(h, {
                    error: saveError.error,
                    onField: (path) => EditorMessage.LocatedField({ path, snapshot: saveError.portfolio }),
                }),
                saveError.error._tag === 'PreconditionFailed'
                    ? h.div.class('actions').children(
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
                              key: `confirm-replace-${saveError.error.revision}`,
                              props: {
                                  ...Labels.confirmation,
                                  description: `Saves these edits over draft revision ${saveError.error.revision}. Published work changes on next publish`,
                                  triggerLabel: 'Replace newer draft',
                                  title: 'Replace newer draft',
                                  confirmLabel: 'Replace newer draft',
                                  disabled: working,
                              },
                              onEmit: {
                                  Confirmed: () =>
                                      EditorMessage.ConfirmedReplaceDraft({
                                          revision: saveError.error._tag === 'PreconditionFailed' ? saveError.error.revision : (model.draft?.revision ?? 0),
                                      }),
                              },
                          }),
                      )
                    : undefined,
            );
        const renderEntriesPanel = (state: typeof EditorState.Draft.Type, placing: { readonly entry: Entry; readonly asset: typeof AssetId.Type | null } | undefined, entering: { readonly entry: Entry; readonly composition: Composition['id'] | null } | undefined, lastEntry: Entry['id'] | null) => {
            if (placing !== undefined) {
                return [
                    h.div.class('panel-heading').children(
                        h.h3
                            .ref(HeadingRef)
                            .attr('tabindex', '-1')
                            .children(`Add to ${Labels.entryTitle(placing.entry)}`),
                        Button(h, { onPress: EditorMessage.OpenedEntry({ entry: placing.entry.id, composition: null }) })
                            .class('button', 'button-ghost')
                            .children(Lucide(h, ArrowLeft, { size: 16 }), 'Back to entry'),
                    ),
                    PlaceFile(h, {
                        key: `place-${placing.entry.id}-${placing.asset ?? 'none'}`,
                        props: { assets: state.assets, assetId: placing.asset },
                        onEmit: {
                            SelectedAsset: ({ assetId }) => EditorMessage.ChangedPlaceAsset({ asset: assetId }),
                            AddedCompositions: ({ compositions }) => EditorMessage.AddedPlacedCompositions({ entry: placing.entry.id, compositions }),
                        },
                    }),
                ];
            }
            if (entering !== undefined) {
                return h.div
                    .key(entering.entry.id)
                    .class('entry-editor')
                    .children(
                        h.div.class('panel-heading').children(
                            h.h3.ref(HeadingRef).attr('tabindex', '-1').children(Labels.entryTitle(entering.entry)),
                            Button(h, { onPress: EditorMessage.ReturnedToEntries({ last: entering.entry.id }) })
                                .class('button', 'button-ghost')
                                .children('Back to entries'),
                        ),
                        Entries.Fields(h, {
                            entry: entering.entry,
                            detailsOpen: model.entryDetailsOpen,
                            titleRef: TitleRef,
                            onToggleDetails: (isOpen) => EditorMessage.ToggledEntryDetails({ open: isOpen }),
                            onField: (key, value) => EditorMessage.UpdatedEntryField({ entry: entering.entry.id, key, value }),
                            onKind: (kind) => EditorMessage.UpdatedEntryKind({ entry: entering.entry.id, kind }),
                            onClearCover: EditorMessage.ClearedEntryCover({ entry: entering.entry.id }),
                        }),
                        Compositions(h, {
                            assets: state.assets,
                            entry: entering.entry,
                            selected: entering.composition,
                            selectedIds: model.selectedCompositionIds,
                            choosing: model.choosingComposition,
                            editorRef: ComposingRef,
                            onToggleChoosing: EditorMessage.ToggledChoosingComposition(),
                            onSelect: (composition) => EditorMessage.SelectedComposition({ entry: entering.entry.id, composition }),
                            onUpload: EditorMessage.RequestedUploadForEntry({ entry: entering.entry.id }),
                            onPlace: EditorMessage.OpenedPlace({ entry: entering.entry.id, asset: null }),
                            onToggle: (id, checked) => EditorMessage.ToggledCompositionSelection({ id, checked }),
                            onReorder: (from, to) => EditorMessage.ReorderedCompositions({ entry: entering.entry.id, from, to }),
                            onMove: (movedIds, targetId) => EditorMessage.MovedCompositions({ entry: entering.entry.id, movedIds, targetId }),
                            onUpdateCompositions: (compositions) => EditorMessage.UpdatedCompositions({ entry: entering.entry.id, compositions }),
                            onUseHero: (placement) => EditorMessage.SetHero({ placement }),
                            onUseCover: (placement) => EditorMessage.SetEntryCover({ entry: entering.entry.id, placement }),
                        }),
                    );
            }
            return [
                h.div.class('actions').children(
                    Button(h, { element: h.button.ref(CreateRef), onPress: EditorMessage.CreatedEntry({ kind: 'project' }) })
                        .class('button', 'button-outline')
                        .children('New project'),
                    Button(h, { onPress: EditorMessage.CreatedEntry({ kind: 'study' }) })
                        .class('button', 'button-ghost')
                        .children('New study'),
                ),
                Entries.List(h, {
                    entries: state.portfolio.entries,
                    selectedIds: model.selectedEntryIds,
                    last: lastEntry,
                    isLocked: (keys) => EditorState.hasLockedEntries(model.uploads, keys),
                    onSelect: (id) => EditorMessage.OpenedEntry({ entry: id, composition: null }),
                    onToggle: (id, checked) => EditorMessage.ToggledEntrySelection({ id, checked }),
                    onReorder: (from, to) => EditorMessage.ReorderedEntries({ from, to }),
                    onMove: (movedIds, targetId) => EditorMessage.MovedEntries({ movedIds, targetId }),
                    onRemove: (keys) => EditorMessage.RemovedEntries({ keys }),
                }),
                state.portfolio.entries.length === 0 ? h.p.class('panel-empty', 'hint').children('Create a project or study to add files') : undefined,
            ];
        };
        const renderDraft = (state: typeof EditorState.Draft.Type) => {
            const currentEntry = (id: Entry['id']) => Array.findFirst(state.portfolio.entries, (item) => item.id === id);
            const { workspace } = model;
            const placing = workspace._tag === 'Place' ? Option.map(currentEntry(workspace.entry), (entry) => ({ entry, asset: workspace.asset })).pipe(Option.getOrUndefined) : undefined;
            const entering = workspace._tag === 'Entry' ? Option.map(currentEntry(workspace.entry), (entry) => ({ entry, composition: workspace.composition })).pipe(Option.getOrUndefined) : undefined;
            const lastEntry = workspace._tag === 'Entries' ? workspace.last : null;
            return [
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
                    h.output(statusLabel(model)),
                    model.saveError === null ? undefined : renderSaveError(model.saveError),
                    model.reloadError === null ? undefined : RequestAlert(h, { error: model.reloadError }),
                    model.deleteError === null
                        ? undefined
                        : RequestAlert(h, {
                              error: model.deleteError,
                              conflict: 'Saved or published work uses file. Remove its placements and publish before deleting',
                          }),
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
                        onEmit: {
                            Selected: ({ value }) => (value === 'entries' || value === 'files' || value === 'profile' ? EditorMessage.SelectedTab({ tab: value }) : undefined),
                        },
                        view: (tabs) =>
                            tabs.root(h.div.class('editor-tabs')).children(
                                tabs
                                    .list(h.div.class('editor-tablist').attr('aria-label', 'Portfolio editing'))
                                    .children(
                                        tabs.tab({ element: h.button.class('editor-tab'), value: 'entries' }).children('Projects and studies'),
                                        tabs.tab({ element: h.button.class('editor-tab'), value: 'files' }).children(pendingCount > 0 ? `Files (${pendingCount})` : 'Files'),
                                        tabs.tab({ element: h.button.class('editor-tab'), value: 'profile' }).children('Profile and hero'),
                                    ),
                                tabs.panel({ element: h.div.class('editor-tabpanel'), value: 'entries' })?.children(renderEntriesPanel(state, placing, entering, lastEntry)),
                                tabs.panel({ element: h.div.class('editor-tabpanel'), value: 'files' })?.children(
                                    Uploads(h, {
                                        assets: state.assets,
                                        entries: state.portfolio.entries,
                                        destination: model.uploadDestination,
                                        files: model.uploads,
                                        notices: model.uploadNotices,
                                        selectedId: model.selectedUploadId,
                                        onDestination: (destination) => EditorMessage.SetUploadDestination({ destination }),
                                        onSelectFile: (id) => EditorMessage.SelectedUploadItem({ id }),
                                        onFileDestination: (id, destination) => EditorMessage.SetFileDestination({ id, destination }),
                                        onPicked: (files) => EditorMessage.PickedUploadFiles({ files }),
                                        onRejected: (reason, files) => EditorMessage.RejectedUploadFiles({ reason, names: files.map(({ name }) => name) }),
                                        onStartAll: EditorMessage.StartedAllUploads(),
                                        onRetry: (id) => EditorMessage.RetriedUpload({ id }),
                                        onRemove: (id) => EditorMessage.RemovedUpload({ id }),
                                        onClearDone: EditorMessage.ClearedCompletedUploads(),
                                        onPlace: (entry, asset) => EditorMessage.OpenedPlace({ entry, asset }),
                                    }),
                                    UploadRecovery(h, {
                                        status: model.recoveryStatus,
                                        uploads: model.recovery,
                                        error: model.recoveryError,
                                        discarding: model.discarding,
                                        discardError: model.discardError,
                                        queued: model.uploads,
                                        onRefresh: EditorMessage.RefreshedRecovery(),
                                        onDiscard: (upload) => EditorMessage.ConfirmedDiscardUpload({ upload }),
                                    }),
                                    Library(h, {
                                        assets: state.assets,
                                        portfolio: state.portfolio,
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
                                                    portfolio: state.portfolio,
                                                    assets: state.assets,
                                                    fieldErrors,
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
            ];
        };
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
                                .onMount(MountUnsavedGuard({ dirty }))
                                .children(
                                    h.header(
                                        dialog.title(h.h2).children('Portfolio editor', h.span.class('accent').children('.')),
                                        Match.value(model.draftStatus).pipe(
                                            Match.when('loading', () => dialog.description(h.p).children('Loading draft…')),
                                            Match.when('failed', () => dialog.description(h.p).children('Draft failed to load')),
                                            Match.when('ready', () => undefined),
                                            Match.exhaustive,
                                        ),
                                        dialog.close(h.button.class('icon-button').attrs({ 'aria-label': 'Close portfolio editor', disabled: working ? '' : undefined })).children(Lucide(h, X, { size: 20 })),
                                    ),
                                    model.draftStatus === 'failed' && model.loadError !== null ? h.div.class('editor-failure').children(RequestAlert(h, { error: model.loadError }), Button(h, { onPress: EditorMessage.RetriedLoad() }).class('button').children('Try again')) : undefined,
                                    ...(model.draft === null ? [] : renderDraft(model.draft)),
                                ),
                        ),
                    ),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
