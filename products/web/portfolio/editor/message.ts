import { Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { FileDropRejectReason } from 'effect/ui/kit';
import { EditorState } from '#/editor/state';
import { UploadFile } from '#/editor/uploads/upload-file';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const entryTarget = { entryId: Portfolio.Entry.fields.id };
const compositionTarget = { ...entryTarget, compositionId: Portfolio.Composition.fields.id };
const pair = { ...compositionTarget, second: Portfolio.Composition.fields.id };
const picker = EditorState.EntriesPage.cases.Picker;
const keys = Schema.ReadonlySet(Schema.String);

const confirmedCases = { ConfirmedReplaceDraft: { revision: Schema.Natural }, ConfirmedReloadDraft: {}, ConfirmedSignOut: {}, RemovedEntries: { keys }, RemovedCompositions: { ...entryTarget, keys }, ConfirmedDeleteAsset: { id: Asset.Id }, ConfirmedDiscardUpload: { upload: Api.IncompleteUpload } };

const EditorMessage = UiSchema.TaggedEnum({
    ...confirmedCases,
    RequestedConfirmation: { prompt: Schema.Struct({ title: Schema.String, description: Schema.String }), action: Schema.TaggedUnion(confirmedCases) },
    OpenedDialog: {},
    RequestedClose: {},
    RetriedLoad: {},
    CompletedLoadDraft: { outcome: EditorState.DraftLoad },
    ChangedConnection: { online: Schema.Boolean },
    ClickedSave: { publish: Schema.Boolean },
    SubmittedForm: {},
    CompletedSaveDraft: { outcome: EditorState.SaveDraftOutcome },
    ClickedPreview: {},
    SelectedTab: { tab: EditorState.Tab },
    OpenedEntry: entryTarget,
    ReturnedToEntries: Struct.omit(EditorState.EntriesPage.cases.List.fields, ['_tag']),
    OpenedPicker: Struct.omit(picker.fields, ['_tag', 'order']),
    ChangedPicker: { picker },
    RequestedCompositions: { picker, placements: Schema.Array(Schema.toType(Placement)) },
    AddedCompositions: { picker, compositions: EditorState.Compositions },
    RequestedEntry: { kind: Portfolio.Entry.fields.kind },
    CreatedEntry: Struct.pick(Portfolio.Entry.fields, ['id', 'kind']),
    ReorderedEntries: { entries: Portfolio.Entry.pipe(Schema.toType, Schema.Array) },
    ToggledEntryDetails: { open: Schema.Boolean },
    UpdatedEntryField: { ...entryTarget, key: EditorState.EntryField, value: Schema.String },
    ReorderedCompositions: { ...entryTarget, compositions: EditorState.Compositions },
    UpdatedComposition: { ...entryTarget, composition: Schema.toType(Portfolio.Composition) },
    PairedCompositions: pair,
    RequestedUnpair: compositionTarget,
    UnpairedComposition: pair,
    UpdatedEntryKind: { ...entryTarget, kind: Portfolio.Entry.fields.kind },
    ToggledSequence: {},
    SelectedComposition: compositionTarget,
    SetHero: { placement: Placement.pipe(Schema.toType, Schema.NullOr) },
    SetEntryCover: { ...entryTarget, placement: Placement.pipe(Schema.toType, Schema.NullOr) },
    UpdatedProfileField: { name: EditorState.ProfileField, value: Schema.String },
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
    StartedUploads: { retry: Schema.NullOr(Asset.Id) },
    RemovedUploads: { id: Schema.NullOr(Asset.Id) },
    ReceivedUploadEvent: { id: Asset.Id, event: UploadFile.Event },
    PickedIssue: { path: Schema.Array(Schema.PropertyKey), snapshot: Schema.toType(Portfolio) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorMessage };
