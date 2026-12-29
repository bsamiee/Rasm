import '#/editor/panel.css';
import { Session } from '@rasm/web-hosting/auth/session';
import { Icon } from '@rasm/web-ui/display/icon';
import { InputField } from '@rasm/web-ui/input/field';
import { Localized } from '@rasm/web-ui/localized';
import { Overlay } from '@rasm/web-ui/overlay';
import { OverlayDrawer } from '@rasm/web-ui/overlays/drawer';
import { Question } from '@rasm/web-ui/overlays/question';
import { Array, Match, Optic, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Command, Component, type Renderer, Router, Subscription, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlSubscription } from 'effect/ui/html';
import { Button, type FileDropRejectReason, Form, Tabs, Toolbar } from 'effect/ui/kit';
import { ArrowLeft } from 'lucide';
import { Compositions } from '#/editor/compositions';
import { Entries } from '#/editor/entries';
import { LibraryPanel } from '#/editor/library-panel';
import { LibraryPicker } from '#/editor/library-picker';
import { EditorMessage } from '#/editor/message';
import { ProfileFields } from '#/editor/profile-fields';
import { RequestNotice } from '#/editor/request-notice';
import { EditorState } from '#/editor/state';
import { IncompleteUploads } from '#/editor/uploads/incomplete';
import { UploadQueue } from '#/editor/uploads/queue';
import { UploadFile } from '#/editor/uploads/upload-file';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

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

const flags = Struct.Record(['entryDetailsOpen', 'pendingPublish', 'discarding', 'sequenceOpen', 'hasRestoredEdits', 'leaving'], Schema.Boolean);
const nullable = {
    selectedAssetId: Schema.NullOr(Asset.Id),
    busy: Schema.NullOr(Schema.Literals(['saving', 'reloading', 'deleting'])),
    savedAs: Schema.NullOr(Schema.Literals(['draft', 'published'])),
    saveError: Schema.NullOr(EditorState.SaveDraftOutcome.cases.Failed),
    reloadError: Schema.NullOr(EditorState.RequestError),
    deleteError: Schema.NullOr(EditorState.RequestError),
    discardError: Schema.NullOr(EditorState.DiscardUploadOutcome.cases.Failed),
    selectedUploadId: Schema.NullOr(Asset.Id),
};

const EditorModel = Schema.Struct({
    ...flags,
    ...nullable,
    document: EditorState.DraftLoad,
    entriesPage: EditorState.EntriesPage,
    tab: EditorState.Tab,
    incompleteUploads: EditorState.RecoveryLoad,
    uploadDestination: EditorState.UploadDestination,
    uploads: Schema.Array(EditorState.UploadItem),
    uploadNotices: Schema.Array(Schema.String),
    online: Schema.Boolean,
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

const loadDraft = (restore: boolean) => Command.map(EditorState.LoadDraft.make({ restore }), (outcome) => EditorMessage.CompletedLoadDraft({ outcome }));
const loadDraftCommand = loadDraft(true);
const loadIncompleteUploadsCommand = Command.map(EditorState.LoadIncompleteUploads.make({}), (outcome) => EditorMessage.CompletedLoadIncompleteUploads({ outcome }));
const saveDraftCommand = (args: Parameters<typeof EditorState.SaveDraft.make>[0]) => Command.map(EditorState.SaveDraft.make(args), (outcome) => EditorMessage.CompletedSaveDraft({ outcome }));
const markUpload = (id: (typeof EditorState.UploadItem.Type)['id'], status: typeof EditorState.UploadStatus.Type) => Array.map((item: typeof EditorState.UploadItem.Type) => (item.id === id ? { ...item, status } : item));

const uploadFileCommand = ({ id, file, destination }: typeof EditorState.UploadItem.Type) => Command.map(UploadFile.make({ id, file, destination }), (event) => EditorMessage.ReceivedUploadEvent({ id, event }));

const editDraft = (model: typeof EditorModel.Type, update: (draft: typeof EditorState.Draft.Type) => typeof EditorState.Draft.Type): typeof EditorModel.Type => (EditorState.DraftLoad.guards.Loaded(model.document) ? { ...model, document: EditorState.DraftLoad.Loaded({ draft: update(model.document.draft) }) } : model);

const entryPage = (entryId: typeof Portfolio.Entry.fields.id.Type, compositionId: typeof Portfolio.Composition.fields.id.Type | null = null) => ({
    tab: 'entries' as const,
    entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId, compositionId }),
    uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entryId }),
});

const activePicker = ({ entriesPage, tab }: typeof EditorModel.Type) => (tab === 'entries' && EditorState.EntriesPage.guards.Picker(entriesPage) ? entriesPage : undefined);

const draftStatus = Match.type<Pick<typeof EditorModel.Type, 'busy' | 'online' | 'hasRestoredEdits' | 'savedAs'> & { readonly dirty: boolean }>().pipe(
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
    Html.component({ name: 'EditorPanel', props: EditorProps, model: EditorModel, message: EditorMessage, events: EditorEvents, reads: Localized.reads }).make({
        init: ($) =>
            $.set({
                ...Record.map(flags, () => false),
                ...Record.map(nullable, () => null),
                document: EditorState.DraftLoad.Loading(),
                entriesPage: EditorState.EntriesPage.cases.List.make({ lastOpenedId: null }),
                tab: 'entries' as const,
                incompleteUploads: EditorState.RecoveryLoad.Loading(),
                uploadDestination: EditorState.UploadDestination.cases.Library.make({}),
                uploads: [],
                uploadNotices: [],
                online: true,
            }).run(loadDraftCommand, loadIncompleteUploadsCommand),
        subscriptions: ({ model }) => [HtmlSubscription.onConnectivity((online) => EditorMessage.ChangedConnection({ online })), isUnsaved(model) && !model.leaving && warnOnUnload],
        onPropsChange: (props, prev) => (props.open && !prev.open ? EditorMessage.OpenedDialog() : undefined),
        update: {
            OpenedDialog: ($) => (EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadIncompleteUploadsCommand, loadDraftCommand) : $.run(loadIncompleteUploadsCommand)),
            RequestedClose: ($) => $.emit(EditorEvents.RequestedClose()),
            RetriedLoad: ($) => $.evolve({ document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand),
            CompletedLoadDraft: ($, { outcome }) =>
                EditorState.DraftLoad.match(outcome, {
                    Loading: () => $.model,
                    Failed: ({ error }) => ($.model.busy === 'reloading' ? $.evolve({ busy: null, reloadError: error }) : $.evolve({ document: outcome })),
                    Loaded: ({ draft, conflict }) => {
                        const next = $.evolve({ document: outcome, busy: null, reloadError: null, savedAs: null, hasRestoredEdits: draft.portfolio !== draft.saved, saveError: conflict === undefined ? null : EditorState.SaveDraftOutcome.Failed({ error: conflict, portfolio: draft.portfolio }) });
                        return $.model.busy === 'reloading' ? next.run(focusControl(SaveRef)) : next;
                    },
                }),
            ChangedConnection: ($, { online }) => (online && EditorState.DraftLoad.guards.Failed($.model.document) ? $.evolve({ online, document: EditorState.DraftLoad.Loading() }).run(loadDraftCommand) : $.evolve({ online })),
            ConfirmedSignOut: ($) => $.evolve({ leaving: true }).run(Router.Load.make({ href: Session.paths.signOut }).pipe(Command.asNoop)),
            ClickedSave: ($, { publish }) => $.evolve({ pendingPublish: publish }),
            SubmittedForm: ($) =>
                EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null
                    ? $.evolve({ busy: 'saving' as const, pendingPublish: false, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets', 'revision']), publish: $.model.pendingPublish && !$.model.uploads.some(EditorState.isPendingUpload) }))
                    : $.model,
            RequestedConfirmation: ($, { prompt, action }) => $.run(Question.command({ ...prompt, answers: [{ label: 'Keep' }, { label: prompt.title, tone: 'danger', value: action }] })),
            ConfirmedReplaceDraft: ($, { revision }) =>
                EditorState.DraftLoad.guards.Loaded($.model.document) && $.model.busy === null ? $.evolve({ busy: 'saving' as const, saveError: null }).run(saveDraftCommand({ ...Struct.pick($.model.document.draft, ['portfolio', 'assets']), revision, publish: false })) : $.model,
            ConfirmedReloadDraft: ($) => ($.model.busy !== null || $.model.uploads.some(EditorState.isPendingUpload) ? $.model : $.evolve({ busy: 'reloading' as const, reloadError: null }).run(loadDraft(false))),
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
            OpenedEntry: ($, { entryId }) => $.evolve({ ...entryPage(entryId), entryDetailsOpen: !EditorState.DraftLoad.guards.Loaded($.model.document) || $.model.document.draft.portfolio.entries.find((item) => item.id === entryId)?.title === undefined, sequenceOpen: false }).run(focusControl(HeadingRef)),
            ReturnedToEntries: ($, { lastOpenedId }) => $.evolve({ entriesPage: EditorState.EntriesPage.cases.List.make({ lastOpenedId }), sequenceOpen: false }).run(focusControl(lastOpenedId === null ? CreateRef : EntryRowRef.at(lastOpenedId))),
            OpenedPicker: ($, { entryId, assetId }) => $.evolve({ tab: 'entries' as const, entriesPage: EditorState.EntriesPage.cases.Picker.make({ entryId, assetId, order: [] }), uploadDestination: EditorState.UploadDestination.cases.Entry.make({ id: entryId }) }).run(focusControl(HeadingRef)),
            ChangedPicker: ($, { picker }) => (activePicker($.model)?.entryId === picker.entryId ? $.evolve({ entriesPage: picker }) : $.model),
            RequestedCompositions: ($, { picker, placements }) => $.run(Command.map(EditorState.Compose.make({ placements }), (compositions) => EditorMessage.AddedCompositions({ picker, compositions }))),
            AddedCompositions: ($, { picker, compositions }) => {
                const current = activePicker($.model);
                return current?.entryId === picker.entryId && current.assetId === picker.assetId
                    ? $.set(editDraft($.model, EditorState.updateCompositions(picker.entryId, Array.appendAll(compositions))))
                          .evolve({ entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId: picker.entryId, compositionId: compositions[0]?.id ?? null }) })
                          .run(focusControl(HeadingRef))
                    : $.model;
            },
            RequestedEntry: ($, { kind }) => $.run(Command.map(EditorState.MakeId.make({}), (id) => EditorMessage.CreatedEntry({ kind, id: Portfolio.Entry.fields.id.make(id) }))),
            CreatedEntry: ($, { id, kind }) => {
                const entry = Portfolio.Entry.make({ id, kind });
                return $.set(editDraft($.model, EditorState.updateEntries(Array.append(entry))))
                    .evolve({ ...entryPage(entry.id), entryDetailsOpen: true })
                    .run(focusTitle);
            },
            ReorderedEntries: ($, { entries }) =>
                editDraft(
                    $.model,
                    EditorState.updateEntries(() => entries),
                ),
            RemovedEntries: ($, { keys }) =>
                $.set(
                    editDraft(
                        $.model,
                        EditorState.updateEntries((entries) => entries.filter((entry) => !keys.has(entry.id))),
                    ),
                )
                    .evolve({ uploadDestination: (destination) => (destination._tag === 'Entry' && keys.has(destination.id) ? EditorState.UploadDestination.cases.Library.make({}) : destination) })
                    .run(focusControl(CreateRef)),
            ToggledEntryDetails: ($, { open }) => $.evolve({ entryDetailsOpen: open }),
            UpdatedEntryField: ($, { entryId, key, value }) => editDraft($.model, EditorState.updateEntry(entryId, Optic.replace(Optic.id<(typeof Portfolio.Entry)['Type']>().optionalKey(key), EditorState.nonEmptyText(value)))),
            UpdatedEntryKind: ($, { entryId, kind }) => editDraft($.model, EditorState.updateEntry(entryId, Struct.assign({ kind }))),
            ToggledSequence: ($) => $.evolve({ sequenceOpen: (sequenceOpen) => !sequenceOpen }),
            SelectedComposition: ($, { entryId, compositionId }) => $.evolve({ entriesPage: EditorState.EntriesPage.cases.Entry.make({ entryId, compositionId }), sequenceOpen: false }),
            RequestedUnpair: ($, { entryId, compositionId }) => $.run(Command.map(EditorState.MakeId.make({}), (id) => EditorMessage.UnpairedComposition({ entryId, compositionId, second: Portfolio.Composition.fields.id.make(id) }))),
            UnpairedComposition: ($, { entryId, compositionId, second }) =>
                editDraft(
                    $.model,
                    EditorState.updateCompositions(entryId, (items) => items.flatMap((candidate) => (candidate.id === compositionId ? candidate.items.map((item, slot) => ({ ...candidate, id: slot === 0 ? candidate.id : second, items: [item] as const })) : [candidate]))),
                ),
            PairedCompositions: ($, { entryId, compositionId, second }) =>
                editDraft(
                    $.model,
                    EditorState.updateCompositions(entryId, (items) => {
                        const single = (id: typeof Portfolio.Composition.fields.id.Type) => items.find((item) => item.id === id && item.items.length === 1);
                        const first = single(compositionId);
                        const partner = single(second);
                        return first === undefined || partner === undefined || first === partner ? items : items.flatMap((item) => (item === partner ? [] : [item === first ? { ...first, items: [first.items[0], partner.items[0]] as const } : item]));
                    }),
                ),
            UpdatedComposition: ($, { entryId, composition }) =>
                editDraft(
                    $.model,
                    EditorState.updateCompositions(entryId, (items) => items.map((item) => (item.id === composition.id ? composition : item))),
                ),
            ReorderedCompositions: ($, { entryId, compositions }) =>
                editDraft(
                    $.model,
                    EditorState.updateCompositions(entryId, () => compositions),
                ),
            RemovedCompositions: ($, { entryId, keys }) =>
                editDraft(
                    $.model,
                    EditorState.updateCompositions(entryId, (items) => items.filter((item) => !keys.has(item.id))),
                ),
            SetHero: ($, { placement }) => editDraft($.model, EditorState.updateHero(placement ?? undefined)),
            SetEntryCover: ($, { entryId, placement }) => editDraft($.model, EditorState.updateEntry(entryId, Optic.replace(Optic.id<typeof Portfolio.Entry.Type>().optionalKey('cover'), placement ?? undefined))),
            UpdatedProfileField: ($, { name, value }) => editDraft($.model, EditorState.updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey(name), EditorState.nonEmptyText(value)))),
            SelectedAsset: ($, { id }) => $.evolve({ selectedAssetId: id }).run(focusControl(id === null ? FilesRef : FileDetailRef)),
            ConfirmedDeleteAsset: ($, { id }) => ($.model.busy === null ? $.evolve({ busy: 'deleting' as const, deleteError: null }).run(Command.map(EditorState.DeleteAsset.make({ id }), (outcome) => EditorMessage.CompletedDeleteAsset({ outcome }))) : $.model),
            CompletedDeleteAsset: ($, { outcome }) =>
                EditorState.DeleteAssetOutcome.match(outcome, {
                    Deleted: ({ id }) => $.set(editDraft($.model, Struct.evolve({ assets: Record.remove(id) }))).evolve({ busy: null, deleteError: null, selectedAssetId: (selectedId) => (selectedId === id ? null : selectedId) }),
                    Failed: ({ error }) => $.evolve({ busy: null, deleteError: error }).run(loadIncompleteUploadsCommand),
                }),
            RefreshedIncompleteUploads: ($) => $.evolve({ incompleteUploads: EditorState.RecoveryLoad.Loading() }).run(loadIncompleteUploadsCommand),
            CompletedLoadIncompleteUploads: ($, { outcome }) => $.evolve({ incompleteUploads: outcome }),
            ConfirmedDiscardUpload: ($, { upload }) => $.evolve({ discarding: true, discardError: null }).run(Command.map(EditorState.DiscardUpload.make({ upload }), (outcome) => EditorMessage.CompletedDiscardUpload({ outcome }))),
            CompletedDiscardUpload: ($, { outcome }) =>
                EditorState.DiscardUploadOutcome.match(outcome, {
                    Discarded: ({ upload }) =>
                        $.set(upload.status === 'removing' ? editDraft($.model, Struct.evolve({ assets: Record.remove(upload.id) })) : $.model)
                            .evolve({ discarding: false, discardError: null })
                            .run(loadIncompleteUploadsCommand),
                    Failed: (failed) => $.evolve({ discarding: false, discardError: failed }),
                }),
            SetUploadDestination: ($, { destination }) => $.evolve({ uploadDestination: destination, tab: 'files' as const }),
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
            StartedUploads: ($, { retry }) => {
                const starts = ({ id, status }: typeof EditorState.UploadItem.Type) => (retry === null ? EditorState.UploadStatus.guards.Queued(status) : id === retry && EditorState.UploadStatus.guards.Failed(status));
                const selected = $.model.uploads.filter(starts);
                return Array.isReadonlyArrayEmpty(selected) ? $.model : $.evolve({ uploadNotices: retry === null ? [] : $.model.uploadNotices, uploads: Array.map((item) => (starts(item) ? { ...item, status: EditorState.UploadStatus.cases.Waiting.make({}) } : item)) }).run(...selected.map(uploadFileCommand));
            },
            RemovedUploads: ($, { id }) => {
                const [removed, uploads] = Array.partition($.model.uploads, (item) => ((id === null ? EditorState.UploadStatus.guards.Done(item.status) : item.id === id && EditorState.canRemove(item.status)) ? Result.succeed(item) : Result.fail(item)));
                const next = $.evolve({ uploads, selectedUploadId: (selected) => (removed.some((item) => item.id === selected) ? null : selected) });
                return removed.some(({ status }) => EditorState.UploadStatus.guards.Failed(status)) ? next.run(loadIncompleteUploadsCommand) : next;
            },
            ReceivedUploadEvent: ($, { id, event }) => {
                const { uploads } = $.model;
                const index = uploads.findIndex((item) => item.id === id);
                const destination = uploads[index]?.destination;
                return destination === undefined
                    ? $.model
                    : UploadFile.Event.matchOrElse(
                          event,
                          {
                              Completed: ({ asset, compositions }) => {
                                  const status = EditorState.UploadStatus.cases.Done.make({ compositions: compositions.map(Struct.get('id')) });
                                  const next = editDraft($.model, (draft) => {
                                      const updated = { ...draft, assets: Record.set(draft.assets, asset.id, asset) };
                                      return EditorState.UploadDestination.match(destination, {
                                          Library: () => updated,
                                          Hero: () => EditorState.updateHero(Array.headNonEmpty(Placement.fromAsset(asset)))(updated),
                                          Entry: ({ id: entryId }) => {
                                              const following = new Set(uploads.slice(index + 1).flatMap((item) => (EditorState.UploadStatus.guards.Done(item.status) ? item.status.compositions : [])));
                                              return EditorState.updateCompositions(entryId, (existing) => {
                                                  const [before, after] = Array.span(existing, (composition) => !following.has(composition.id));
                                                  return [...before, ...compositions, ...after];
                                              })(updated);
                                          },
                                      });
                                  });
                                  return $.set(next)
                                      .evolve({ uploads: markUpload(id, status) })
                                      .run(loadIncompleteUploadsCommand);
                              },
                              Failed: (status) => $.evolve({ uploads: markUpload(id, status) }).run(loadIncompleteUploadsCommand),
                          },
                          (status) => $.evolve({ uploads: markUpload(id, status) }),
                      );
            },
            PickedIssue: ($, { path, snapshot }) => {
                const [first, second, third, fourth] = path;
                const composition = third === 'compositions' && Predicate.isNumber(fourth);
                const fallback = third === 'title' ? focusTitle : focusControl(HeadingRef);
                return UndefinedOr.match(first === 'entries' && Predicate.isNumber(second) ? snapshot.entries[second] : undefined, {
                    onDefined: (entry) => $.evolve({ ...entryPage(entry.id, composition ? (entry.compositions[fourth]?.id ?? null) : null), entryDetailsOpen: (open) => open || third === 'title' }).run(composition ? focusControl(ComposingRef) : fallback),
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
            const pending = model.uploads.filter(EditorState.isPendingUpload);
            const confirmButton = (prompt: ReturnType<typeof Labels.confirm>, action: typeof EditorMessage.cases.RequestedConfirmation.fields.action.Type, disabled = isBusy) =>
                Button(h, { props: { disabled }, onPress: EditorMessage.RequestedConfirmation({ prompt, action }) })
                    .class('button', 'button-ghost')
                    .children(prompt.title);
            const formId = h.id(FormRef.name);
            const uploadsHintId = pending.length > 0 ? h.id('pending-uploads') : undefined;
            const actions = [
                { value: 'save', label: 'Save draft', disabled: isBusy, element: h.button.ref(SaveRef).class('button', 'button-ghost'), attrs: { form: formId, type: 'submit' }, message: EditorMessage.ClickedSave({ publish: false }) },
                { value: 'preview', label: 'Preview draft', disabled: isBusy, element: h.button.class('button', 'button-ghost'), attrs: { type: 'button' }, message: EditorMessage.ClickedPreview() },
                { value: 'publish', label: 'Publish', disabled: isBusy || pending.length > 0, element: h.button.class('button'), attrs: { 'aria-describedby': uploadsHintId, form: formId, type: 'submit' }, message: EditorMessage.ClickedSave({ publish: true }) },
            ] as const;
            const tabLabels = { entries: 'Projects and studies', files: pending.length > 0 ? `Files (${pending.length})` : 'Files', profile: 'Profile and hero' } satisfies Record<typeof EditorState.Tab.Type, string>;
            const heading = (title: string, back: View.Content<typeof EditorMessage.Type>) => h.div.class('panel-heading').attr('data-row', 'between').children(h.h3.ref(HeadingRef).class('heading').attr('tabindex', '-1').children(title), back);
            const entriesList = (draft: typeof EditorState.Draft.Type, lastOpenedId: Portfolio['entries'][number]['id'] | null) => [
                h.div.attr('data-row', '').children(
                    Portfolio.Entry.fields.kind.literals.map((kind) =>
                        Button(h, { ...(kind === 'project' && { element: h.button.ref(CreateRef) }), onPress: EditorMessage.RequestedEntry({ kind }) })
                            .class('button', kind === 'project' ? 'button-outline' : 'button-ghost')
                            .children(`New ${kind}`),
                    ),
                ),
                Entries.List(h, { entries: draft.portfolio.entries, lastOpenedId, rowRef: EntryRowRef, locked: new Set(pending.flatMap(({ destination }) => (EditorState.UploadDestination.guards.Entry(destination) ? [destination.id] : []))) }),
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
                                                props: { items: actions.map(({ value, disabled }) => ({ value, disabled })) },
                                                view: (toolbar) =>
                                                    toolbar.root(h.div.attrs({ 'aria-label': 'Draft', 'data-row': '' })).children(
                                                        actions.map(({ value, element, attrs, message, label, disabled }) =>
                                                            toolbar
                                                                .button({ element, value })
                                                                .attrs({ ...attrs, disabled: disabled ? '' : undefined })
                                                                .on('click', message)
                                                                .children(label),
                                                        ),
                                                    ),
                                            }),
                                            h.output(draftStatus({ ...model, dirty: draft.portfolio !== draft.saved })),
                                            model.hasRestoredEdits ? confirmButton(discard, EditorMessage.ConfirmedReloadDraft()) : undefined,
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
                                                                    return h.div.attr('data-row', '').children(confirmButton(reload, EditorMessage.ConfirmedReloadDraft(), isBusy || pending.length > 0), confirmButton(replaceConfirmation, EditorMessage.ConfirmedReplaceDraft({ revision })));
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
                                                    `${Labels.format.count(pending.length, { one: 'file not uploaded', other: 'files not uploaded' })}. Upload or remove before publishing or reloading `,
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
                                                                                      Button(h, { onPress: EditorMessage.OpenedEntry({ entryId: entry.id }) })
                                                                                          .class('button', 'button-ghost')
                                                                                          .children(Icon(h, ArrowLeft), 'Back to entry'),
                                                                                  ),
                                                                                  LibraryPicker(h, draft.assets, opened),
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
                                                                                      Entries.Fields(h, { entry, detailsOpen: model.entryDetailsOpen }),
                                                                                      Compositions(h, { assets: draft.assets, entry, selectedId: opened.compositionId, sequenceOpen: model.sequenceOpen, editorRef: ComposingRef }),
                                                                                  );
                                                                    },
                                                                }),
                                                            ),
                                                        ),
                                                    ),
                                                    tabs
                                                        .panel({ element: h.div.attr('data-stack', ''), value: 'files' })
                                                        ?.children(
                                                            UploadQueue(h, { assets: draft.assets, entries: draft.portfolio.entries, destination: model.uploadDestination, files: model.uploads, notices: model.uploadNotices, selectedId: model.selectedUploadId }),
                                                            IncompleteUploads(h, { incompleteUploads: model.incompleteUploads, discarding: model.discarding, discardError: model.discardError, queuedAssetIds: new Set(pending.map(Struct.get('id'))) }),
                                                            LibraryPanel(h, { assets: draft.assets, portfolio: draft.portfolio, published: h.props.published, selectedId: model.selectedAssetId, filesRef: FilesRef, detailRef: FileDetailRef }),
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
                                                                                issues: model.saveError !== null && EditorState.RequestError.guards.SchemaError(model.saveError.error) ? model.saveError.error.issues : [],
                                                                                heroHeadingRef: HeroHeadingRef,
                                                                                unsaved: isUnsaved(model),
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
