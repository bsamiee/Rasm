using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class SnapshotText {
    public static Fin<SnapshotText> Validated(string value) => Fault.Unless(value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, value).Map(_ => new SnapshotText(value));

    internal static bool Quotable(string value) => value.Length > 0 && !value.AsSpan().ContainsAny('"', '\r', '\n') && !value.Contains('\0', StringComparison.Ordinal);
}

[ValueObject<string>(SkipFactoryMethods = true, EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class SnapshotName {
    public static Fin<SnapshotName> Validated(string value) => Fault.Unless(value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, value).Map(_ => new SnapshotName(value));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SnapshotChange {

    // --- [CASES]

    public sealed record Save(SnapshotName Name, Option<Seq<Guid>> Clients = default) : SnapshotChange;

    public sealed record Restore(SnapshotName Name, Option<Seq<Guid>> Clients = default, bool Animate = false, bool WarnUnsaved = false) : SnapshotChange;

    public sealed record Delete(SnapshotName Name) : SnapshotChange;

    public sealed record Rename(SnapshotName Name, SnapshotName NewName) : SnapshotChange;

    public sealed record Import(InputPath Path) : SnapshotChange;

    public sealed record UserText(SnapshotName Name, SnapshotText Key, Option<SnapshotText> Value) : SnapshotChange;

    // --- [EXECUTION]

    public IO<Unit> Run(RhinoDoc doc) =>
        IO.lift(() => this is not Import && Snapshots.NativeAvailable ? Undoable(doc) : Scripted(doc)).Flatten().OnUiThread();

    [SupportedOSPlatform("macos")]
    private IO<Unit> Undoable(RhinoDoc doc) =>
        from recording in IO.lift(() => doc.UndoRecordingIsActive)
        let change = Changed(doc)
        from changed in recording ? change : Commits.Commit(doc, GetType().Name, new RedrawPolicy.Silent(), change).Map(unit)
        select changed;

    private IO<Unit> Scripted(RhinoDoc doc) =>
        from script in IO.lift(() => Script(Conversions.Rows(doc.Snapshots.Names)))
        from ran in Documents.RunScript(doc, script, echo: false, display: None)
        select ran;

    [SupportedOSPlatform("macos")]
    private IO<Unit> Changed(RhinoDoc doc) => IO.lift(() => Switch(doc,
        save: static (document, row) => Write(document, rasm_rhino_snapshot_operation.save, row.Name, savedClients: row.Clients),
        restore: static (document, row) => Write(document, rasm_rhino_snapshot_operation.restore, row.Name, savedClients: row.Clients,
            animate: row.Animate, warn: row.WarnUnsaved),
        delete: static (document, row) => Write(document, rasm_rhino_snapshot_operation.delete, row.Name),
        rename: static (document, row) => Write(document, rasm_rhino_snapshot_operation.rename, row.Name, key: row.NewName),
        import: static Fin<Unit> (_, row) => Fault.Of(RhinoReason.Unsupported, row),
        userText: static (document, row) => Write(document, rasm_rhino_snapshot_operation.user_text, row.Name, key: row.Key,
            value: row.Value.Fold((string?)null, static (_, text) => (string)text))));

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Unit> Write(
        RhinoDoc doc, rasm_rhino_snapshot_operation operation, SnapshotName name, string? key = null, string? value = null,
        Option<Seq<Guid>> savedClients = default, bool animate = false, bool warn = false, Guid client = default, bool enabled = false) {
        using StringWrapper title = new(name);
        using StringWrapper? label = key is null ? null : new StringWrapper(key);
        using StringWrapper? content = value is null ? null : new StringWrapper(value);
        Guid[] clients = [.. savedClients.IfNone([])];
        fixed (Guid* selected = clients) {
            rasm_rhino_snapshot_change change = new() {
                operation = operation, name = (void*)title.ConstPointer,
                key = (void*)(label?.ConstPointer ?? 0), value = (void*)(content?.ConstPointer ?? 0),
                clients = selected, client_count = (nuint)clients.Length, client = client, selected_clients = savedClients.IsSome ? (byte)1 : (byte)0,
                animate = animate ? (byte)1 : (byte)0, warn_unsaved = warn ? (byte)1 : (byte)0, enabled = enabled ? (byte)1 : (byte)0,
            };
            return NativeMethods.rasm_rhino_document_snapshot_change(doc.RuntimeSerialNumber, &change).ToFin(name, unit);
        }
    }

    // --- [SCRIPTS]

    private Fin<string> Script(Seq<string> names) =>
        from supported in Fault.Unless(this is not (Save { Clients.IsSome: true } or Restore { Clients.IsSome: true }
            or Restore { Animate: false } or Restore { WarnUnsaved: true }), RhinoReason.Unsupported, this)
        from quoted in Fault.Unless(Switch(
            save: static row => SnapshotText.Quotable(row.Name),
            restore: static row => SnapshotText.Quotable(row.Name),
            delete: static row => SnapshotText.Quotable(row.Name),
            rename: static row => SnapshotText.Quotable(row.Name) && SnapshotText.Quotable(row.NewName),
            import: static row => SnapshotText.Quotable(row.Path),
            userText: static row => SnapshotText.Quotable(row.Name) && SnapshotText.Quotable(row.Key) && row.Value.ForAll(static value => SnapshotText.Quotable(value))),
            RhinoReason.Unqualified, this)
        from script in Switch(names,
            save: static Fin<string> (held, change) => held.Exists(stored => change.Name == stored)
                ? $"""_-Snapshots _Save _Parameters=_All "{change.Name}" _Yes _Enter"""
                : $"""_-Snapshots _Save _Parameters=_All "{change.Name}" _Enter""",
            restore: static (held, change) => Present(held, change.Name).Map(_ => $"""_-Snapshots _Restore "{change.Name}" _Enter _Enter"""),
            delete: static (held, change) => Present(held, change.Name).Map(_ => $"""_-Snapshots _Delete "{change.Name}" _Enter"""),
            rename: static (held, change) =>
                (Present(held, change.Name), Fault.Unless(held.ForAll(stored => change.NewName != stored), RhinoReason.Taken, change.NewName))
                    .Apply((_, _) => $"""_-Snapshots _Rename "{change.Name}" "{change.NewName}" _Enter""").As(),
            import: static (_, change) => $"""_-Snapshots _Import "{change.Path}" _Enter""",
            userText: static (held, change) => Present(held, change.Name).Map(_ => change.Value.Match(
                Some: value => $"""_-Snapshots _UserText "{change.Name}" _Set "{change.Key}" "{value}" _Enter _Enter""",
                None: () => $"""_-Snapshots _UserText "{change.Name}" _Set "{change.Key}" _Enter _Enter _Enter""")))
        select script;

    private static Fin<Unit> Present(Seq<string> names, SnapshotName name) =>
        Fault.Unless(names.Exists(stored => name == stored), RhinoReason.Missing, name);
}

public sealed record SnapshotState(StateName Name) : NamedState(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Save(RhinoDoc doc) => Snapshots.Ran(doc, SnapshotName.Validated(Name).Map(static SnapshotChange (held) => new SnapshotChange.Save(held)));
}

public sealed record SnapshotRestore(StateName Name) : NamedRestore(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc) =>
        (from name in IO.lift(SnapshotName.Validated(Name))
         from restored in new SnapshotChange.Restore(name, Animate: !Snapshots.NativeAvailable).Run(doc)
         select NamedWrite.Undoable).OnUiThread();
}

public sealed record SnapshotObject(RhinoDoc Doc, RhinoObject Object, Transform Transform);

public sealed record SnapshotTween<TSubject, TState>(Func<TState, TState, double, TState> Between, Option<Func<TSubject, TState, TState, BoundingBox>> Bounds = default);

internal sealed record SnapshotFrames<TSubject>(Func<TSubject, double, IO<Unit>> Animate, Option<BoundingBox> Extent);

public sealed record SnapshotRecord<TSubject, TState>(uint TypeCode, DictionaryCodec<TState> Codec, Func<TSubject, IO<TState>> Read, Func<TSubject, TState, IO<Unit>> Write) where TState : notnull {
    public Option<SnapshotTween<TSubject, TState>> Tween { get; init; }

    public Option<Func<TSubject, TState, TState>> Transformed { get; init; }

    internal IO<Unit> Save(TSubject subject, BinaryArchiveWriter archive) =>
        from state in IO.lift(() => Read(subject)).Flatten()
        from written in AttachedData.Write(archive, TypeCode, Codec, state)
        select written;

    internal IO<Unit> Restore(TSubject subject, BinaryArchiveReader archive) =>
        Placed(subject, Decoded(archive));

    internal IO<bool> InAny(BinaryArchiveReader current, SimpleArrayBinaryArchiveReader stored) =>
        from now in Decoded(current)
        from held in toSeq(Range(0, stored.Count)).TraverseM(index => Stored(stored.Get(index))).As()
        select held.Exists(state => state.Exists(value => EqualityComparer<TState>.Default.Equals(value, now)));

    internal IO<Option<SnapshotFrames<TSubject>>> Prepare(TSubject subject, BinaryArchiveReader start, BinaryArchiveReader stop) =>
        Tween.Traverse(tween =>
            from first in Decoded(start)
            from last in Decoded(stop)
            select new SnapshotFrames<TSubject>(
                (frame, position) => Placed(frame, IO.lift(() => tween.Between(first, last, position))),
                tween.Bounds.Map(bounds => bounds(subject, first, last)))).As();

    private IO<Unit> Placed(TSubject subject, IO<TState> source) =>
        source.Bind(state => Write(subject, Transformed.Fold(state, (held, place) => place(subject, held))));

    private IO<TState> Decoded(BinaryArchiveReader archive) =>
        Stored(archive).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))));

    private IO<Option<TState>> Stored(BinaryArchiveReader archive) =>
        from positioned in Products.Accepted(() => archive.SeekFromStart(0UL))
        from stored in AttachedData.Read(archive, TypeCode, Codec)
        select stored.Present;
}

public sealed record SnapshotDefinition<TDocument, TObject>(Guid Client, string Name, Func<string> Category) where TDocument : notnull where TObject : notnull {
    public Option<SnapshotRecord<RhinoDoc, TDocument>> Document { get; init; }

    public Option<(Func<RhinoObject, bool> Supports, SnapshotRecord<SnapshotObject, TObject> Record)> Objects { get; init; }

    public Option<Func<RhinoDoc, IO<Unit>>> Restored { get; init; }

    public IO<Unit> Register => Products.Accepted(() => SnapShotsClient.RegisterSnapShotClient(new DefinedSnapshotClient<TDocument, TObject>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DefinedSnapshotClient<TDocument, TObject>(SnapshotDefinition<TDocument, TObject> definition) : SnapShotsClient where TDocument : notnull where TObject : notnull {

    // --- [STATE]

    private readonly Atom<Option<SnapshotFrames<RhinoDoc>>> _documentFrames = Atom(Option<SnapshotFrames<RhinoDoc>>.None);
    private readonly AtomHashMap<Guid, SnapshotFrames<SnapshotObject>> _objectFrames = AtomHashMap<Guid, SnapshotFrames<SnapshotObject>>();

    // --- [IDENTITY]

    public override Guid PlugInId() => Session.PlugIn.Id;

    public override Guid ClientId() => definition.Client;

    public override string Category() => definition.Category();

    public override string Name() => definition.Name;

    // --- [DOCUMENTS]

    public override bool SupportsDocument() => definition.Document.IsSome;

    public override bool SaveDocument(RhinoDoc doc, BinaryArchiveWriter archive) => Succeeded(definition.Document, doc, (state, subject) => state.Save(subject, archive));

    public override bool RestoreDocument(RhinoDoc doc, BinaryArchiveReader archive) => Succeeded(definition.Document, doc, (state, subject) => state.Restore(subject, archive));

    public override void SnapshotRestored(RhinoDoc doc) => Session.Run(definition.Restored.Traverse(restored => IO.lift(() => restored(doc)).Flatten()).As());

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null) =>
        Session.Run(definition.Document.Map(state => state.InAny(archive, archive_array)).IfNone(IO.pure(value: true)), failed: false);

    // --- [OBJECTS]

    public override bool SupportsObjects() => definition.Objects.IsSome;

    public override bool SupportsObject(RhinoObject doc_object) =>
        Session.Run(IO.lift(() => definition.Objects.Exists(objects => objects.Supports(doc_object))), failed: false);

    public override bool SaveObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveWriter archive) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Save(subject, archive));

    public override bool RestoreObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Restore(subject, archive));

    public override bool ObjectTransformNotification(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) => SupportsObject(doc_object);

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, RhinoObject doc_object, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null) =>
        Session.Run(definition.Objects.Map(objects => objects.Record.InAny(archive, archive_array)).IfNone(IO.pure(value: true)), failed: false);

    // --- [ANIMATION]

    public override bool SupportsAnimation() =>
        definition.Document.Exists(static state => state.Tween.IsSome) || definition.Objects.Exists(static objects => objects.Record.Tween.IsSome);

    public override void AnimationStart(RhinoDoc doc, int iFrames) { }

    public override bool PrepareForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(definition.Document, doc, (state, subject) => state.Prepare(subject, archive_start, archive_stop).Bind(frames => writeIO(_documentFrames, frames)));

    public override void ExtendBoundingBoxForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox) =>
        bbox = _documentFrames.Value.Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateDocument(RhinoDoc doc, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(_documentFrames.Value, doc, (frames, subject) => frames.Animate(subject, dPos));

    public override bool PrepareForObjectAnimation(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Prepare(subject, archive_start, archive_stop)
            .Bind(frames => IO.lift(() => _objectFrames.SwapKey(subject.Object.Id, _ => frames))));

    public override void ExtendBoundingBoxForObjectAnimation(
        RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox) =>
        bbox = _objectFrames.Find(doc_object.Id).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(_objectFrames.Find(doc_object.Id), new SnapshotObject(doc, doc_object, transform), (frames, subject) => frames.Animate(subject, dPos));

    public override bool AnimationStop(RhinoDoc doc) =>
        Session.Run(
            from document in writeIO(_documentFrames, None)
            from objects in IO.lift(_objectFrames.Clear)
            select true,
            failed: false);

    private static bool Succeeded<THeld, TSubject, T>(Option<THeld> held, TSubject subject, Func<THeld, TSubject, IO<T>> effect, [CallerMemberName] string member = "") =>
        Session.Run(held.Traverse(present => effect(present, subject)).As().Map(static ran => ran.IsSome), failed: false, member);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READINGS] ------------------------------------------------------------------------

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, bool PartialRestore);

public sealed record SnapshotThumbnail(int Width, int Height, ReadOnlyMemory<uint> Argb);

public static class Snapshots {
    [SupportedOSPlatformGuard("macos27.0")]
    internal static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    public static NamedTable Table { get; } = new(nameof(Snapshots), StringComparer.OrdinalIgnoreCase) {
        Batches = static () => NativeAvailable,
        ImportBatches = false,
        Entries = Listed,
        Rename = static (doc, entry, name) => Ran(doc, (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name))
            .Apply(static SnapshotChange (current, renamed) => new SnapshotChange.Rename(current, renamed)).As()),
        Delete = static (doc, entry) => Ran(doc, SnapshotName.Validated(entry.Name).Map(static SnapshotChange (held) => new SnapshotChange.Delete(held))),
        Hold = static (doc, _) => Held(doc),
        Import = Some(NamedTable.Whole(static (doc, path) => Ran(doc, new SnapshotChange.Import(path)))),
    };

    private static IO<Seq<NamedEntry>> Listed(RhinoDoc doc) =>
        IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict());

    internal static IO<NamedWrite> Ran(RhinoDoc doc, Fin<SnapshotChange> change) =>
        IO.lift(change).Bind(held => held.Run(doc)).Map(static _ => NamedWrite.Undoable);

    // --- [HOLDS]

    private static IO<NamedWrite> Held(RhinoDoc doc) =>
        IO.lift(() => NativeAvailable
            ? NativeHold(doc)
            : from name in IO.lift(static () => SnapshotName.Validated(Guid.NewGuid().ToString()))
              from saved in new SnapshotChange.Save(name).Run(doc)
              select new NamedWrite(new SnapshotChange.Restore(name, Animate: true).Run(doc), new SnapshotChange.Delete(name).Run(doc))).Flatten();

    [SupportedOSPlatform("macos")]
    private static unsafe IO<NamedWrite> NativeHold(RhinoDoc doc) =>
        (from session in IO.lift(static () => Session.Native)
         let serial = doc.RuntimeSerialNumber
         from hold in Products.Owned(Native.Acquire(serial, (native, value) => NativeMethods.rasm_rhino_document_snapshot_hold(native, serial, value)))
         from closing in Products.Owned(
             from source in doc.IsHeadless
                 ? use(static () => new EventWatcher(includeHeadlessDocuments: true)).Map(static watcher =>
                     Subscriptions.Inline<DocumentEventArgs>(handler => watcher.CloseDocument += handler, handler => watcher.CloseDocument -= handler))
                 : IO.pure(Subscriptions.Inline<DocumentEventArgs>(static handler => RhinoDoc.CloseDocument += handler, static handler => RhinoDoc.CloseDocument -= handler))
             from attached in source.Choose(args => Conversions.Present(args.DocumentSerialNumber == serial, unit)).Attach(_ => hold.Release.OnUiThread())
             select attached)
         select new NamedWrite(
             session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_document_snapshot_hold_restore(native, hold.Value), (status, _) => status.ToFin(serial, unit)),
             closing.Release.Finally(hold.Release).OnUiThread())).OnUiThread();

    // --- [VIEWS]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<ViewportInfo> Camera(RhinoDoc doc, SnapshotName name) =>
        Products.Transfer(static () => new ViewportInfo(), camera =>
            IO.lift(() => {
                using StringWrapper title = new(name);
                return Native.Invoke<Unit>(name, (_, _) => NativeMethods.rasm_rhino_document_snapshot_camera_read(
                    doc.RuntimeSerialNumber, (void*)title.ConstPointer, (void*)AttributeEdits.NonConstPointer(camera))).Map(_ => camera);
            })).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, SnapshotName name, int width, int height) =>
        IO.lift(() => {
            using StringWrapper title = new(name);
            return DocumentRows.Read<SnapshotThumbnail>(name, context => NativeMethods.rasm_rhino_document_snapshot_thumbnail_read(
                doc.RuntimeSerialNumber, (void*)title.ConstPointer, width, height, (void*)context, &ReceiveThumbnail));
        }).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveThumbnail(void* context, rasm_rhino_snapshot_thumbnail* image) =>
        DocumentRows.Receive(context, () => new SnapshotThumbnail(image->width, image->height,
            new ReadOnlySpan<uint>(image->pixels, checked(image->width * image->height)).ToArray()));

    // --- [CLIENTS AND TEXT]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<SnapshotClient>> Clients(RhinoDoc doc, SnapshotName name) =>
        IO.lift(() => {
            using StringWrapper title = new(name);
            return DocumentRows.Read<Seq<SnapshotClient>>(name, context => NativeMethods.rasm_rhino_document_snapshot_clients_read(
                doc.RuntimeSerialNumber, (void*)title.ConstPointer, (void*)context, &ReceiveClients));
        }).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveClients(void* context, rasm_rhino_snapshot_client* rows, nuint count) =>
        DocumentRows.Receive(context, () => toSeq(new ReadOnlySpan<rasm_rhino_snapshot_client>(rows, checked((int)count)).ToArray())
            .Map(static row => new SnapshotClient(row.id, DocumentRows.Text(row.name), DocumentRows.Text(row.category), row.enabled is not 0, row.partial is not 0)).Strict());

    [SupportedOSPlatform("macos")]
    public static IO<Unit> EnableClient(RhinoDoc doc, SnapshotName name, Guid client, bool enabled, bool partialRestore = false) =>
        (from clients in Clients(doc, name)
         from current in IO.lift(clients.Find(row => row.Id == client).ToFin(Fault.Of(RhinoReason.Missing, client)))
         let prior = partialRestore ? current.PartialRestore : current.Enabled
         from changed in unless(prior == enabled, ChangeClient(doc, name, client, prior, enabled, partialRestore)).As()
         select changed).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> ChangeClient(RhinoDoc doc, SnapshotName name, Guid client, bool prior, bool enabled, bool partialRestore) {
        IO<Unit> Write(bool value) => IO.lift(() => SnapshotChange.Write(doc,
            partialRestore ? rasm_rhino_snapshot_operation.client_partial : rasm_rhino_snapshot_operation.client_enabled, name, client: client, enabled: value));

        IO<Unit> change = Commits.Undoable(doc, nameof(EnableClient), IO.pure(prior), Write, enabled);
        return IO.lift(() => doc.UndoRecordingIsActive).Bind(recording => recording
            ? change
            : Commits.Commit(doc, nameof(EnableClient), new RedrawPolicy.Silent(), change).Map(static _ => unit)).Uninterruptible();
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<HashMap<string, string>> UserText(RhinoDoc doc, SnapshotName name) =>
        IO.lift(() => {
            using StringWrapper title = new(name);
            return DocumentRows.Read<HashMap<string, string>>(name, context => NativeMethods.rasm_rhino_document_snapshot_text_read(
                doc.RuntimeSerialNumber, (void*)title.ConstPointer, (void*)context, &ReceiveText));
        }).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveText(void* context, rasm_rhino_snapshot_text* rows, nuint count) =>
        DocumentRows.Receive(context, () => toHashMap(toSeq(new ReadOnlySpan<rasm_rhino_snapshot_text>(rows, checked((int)count)).ToArray())
            .Map(static row => (DocumentRows.Text(row.key), DocumentRows.Text(row.value)))));
}
