using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum SnapshotRestoration {
    None = 0,
    Animate = 1,
    WarnUnsaved = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class SnapshotText {
    public static Fin<SnapshotText> Validated(string value) => Fault.Unless(value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, value).Map(_ => new SnapshotText(value));
}

[ValueObject<string>(SkipFactoryMethods = true, EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class SnapshotName {
    public static Fin<SnapshotName> Validated(string value) => SnapshotText.Validated(value).Map(static text => new SnapshotName(text));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SnapshotChange {

    // --- [CASES]

    public sealed record Save(SnapshotName Name, Option<Seq<Guid>> Clients = default) : SnapshotChange;

    public sealed record Restore(SnapshotName Name, Option<Seq<Guid>> Clients = default, SnapshotRestoration Options = SnapshotRestoration.None) : SnapshotChange;

    public sealed record Delete(SnapshotName Name) : SnapshotChange;

    public sealed record Rename(SnapshotName Name, SnapshotName NewName) : SnapshotChange;

    public sealed record Import(InputPath Path) : SnapshotChange;

    public sealed record UserText(SnapshotName Name, SnapshotText Key, Option<SnapshotText> Value) : SnapshotChange;

    // --- [EXECUTION]

    public IO<Unit> Run(RhinoDoc doc)
        => IO.lift(() => this is not Import && Snapshots.NativeAvailable
            ? Snapshots.Recorded(doc, GetType().Name, Changed(doc))
            : IO.lift(() => Script(Conversions.Rows(doc.Snapshots.Names))).Bind(script => Documents.RunScript(doc, script, echo: false, display: None))).Flatten().OnUiThread();

    [SupportedOSPlatform("macos")]
    private IO<Unit> Changed(RhinoDoc doc) => IO.lift(() => Switch(doc,
        save: static (document, row) => Write(document, row.Name, new() { operation = rasm_rhino_snapshot_operation.save }, clients: row.Clients),
        restore: static (document, row) => Write(document, row.Name, new() {
            operation = rasm_rhino_snapshot_operation.restore, animate = Convert.ToByte(row.Options.HasFlag(SnapshotRestoration.Animate)), warn_unsaved = Convert.ToByte(row.Options.HasFlag(SnapshotRestoration.WarnUnsaved)),
        }, clients: row.Clients),
        delete: static (document, row) => Write(document, row.Name, new() { operation = rasm_rhino_snapshot_operation.delete }),
        rename: static (document, row) => Write(document, row.Name, new() { operation = rasm_rhino_snapshot_operation.rename }, key: row.NewName),
        import: static Fin<Unit> (_, row) => Fault.Of(RhinoReason.Unsupported, row),
        userText: static (document, row) => Write(document, row.Name, new() { operation = rasm_rhino_snapshot_operation.user_text }, key: row.Key, value: row.Value.ValueUnsafe())));

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Unit> Write(
        RhinoDoc doc, SnapshotName name, rasm_rhino_snapshot_change change, string? key = null, string? value = null, Option<Seq<Guid>> clients = default) {
        using StringWrapper title = new(name);
        using StringWrapper? label = key is null ? null : new StringWrapper(key);
        using StringWrapper? content = value is null ? null : new StringWrapper(value);
        ReadOnlySpan<Guid> selected = clients.IfNone([]).AsSpan();
        fixed (Guid* rows = selected) {
            rasm_rhino_snapshot_change written = change with {
                name = (void*)title.ConstPointer,
                key = (void*)(label?.ConstPointer ?? 0),
                value = (void*)(content?.ConstPointer ?? 0),
                clients = rows,
                client_count = (nuint)selected.Length,
                selected_clients = Convert.ToByte(clients.IsSome),
            };
            return NativeMethods.rasm_rhino_document_snapshot_change(doc.RuntimeSerialNumber, &written).ToFin(name, unit);
        }
    }

    // --- [SCRIPTS]

    private Fin<string> Script(Seq<string> names)
        => Switch(names,
            save: static (held, change) => Fault.Unless(change.Clients.IsNone, RhinoReason.Unsupported, change).Bind(_ => held.Exists(stored => change.Name == stored)
                ? Scripts.Quoted($"_-Snapshots _Save _Parameters=_All {change.Name} _Yes _Enter")
                : Scripts.Quoted($"_-Snapshots _Save _Parameters=_All {change.Name} _Enter")),
            restore: static (held, change) =>
                from supported in Fault.Unless(change is { Clients.IsNone: true, Options: SnapshotRestoration.Animate }, RhinoReason.Unsupported, change)
                from present in Present(held, change.Name)
                from script in Scripts.Quoted($"_-Snapshots _Restore {change.Name} _Enter _Enter")
                select script,
            delete: static (held, change) => Present(held, change.Name).Bind(_ => Scripts.Quoted($"_-Snapshots _Delete {change.Name} _Enter")),
            rename: static (held, change) => (Present(held, change.Name), Fault.Unless(held.ForAll(stored => change.NewName != stored), RhinoReason.Taken, change.NewName))
                .Apply((_, _) => Scripts.Quoted($"_-Snapshots _Rename {change.Name} {change.NewName} _Enter")).As().Flatten(),
            import: static (_, change) => Scripts.Quoted($"_-Snapshots _Import {change.Path} _Enter"),
            userText: static (held, change) => Present(held, change.Name).Bind(_ => change.Value.Match(
                Some: value => Scripts.Quoted($"_-Snapshots _UserText {change.Name} _Set {change.Key} {value} _Enter _Enter"),
                None: () => Scripts.Quoted($"_-Snapshots _UserText {change.Name} _Set {change.Key} _Enter _Enter _Enter"))));

    private static Fin<Unit> Present(Seq<string> names, SnapshotName name)
        => Fault.Unless(names.Exists(stored => name == stored), RhinoReason.Missing, name);
}

public sealed record SnapshotState(StateName Name) : NamedState(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Save(RhinoDoc doc) => Snapshots.Ran(doc, SnapshotName.Validated(Name).Map(static SnapshotChange (held) => new SnapshotChange.Save(held)));
}

public sealed record SnapshotRestore(StateName Name) : NamedRestore(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => (from name in IO.lift(SnapshotName.Validated(Name))
            from restored in new SnapshotChange.Restore(name, Options: Snapshots.NativeAvailable ? SnapshotRestoration.None : SnapshotRestoration.Animate).Run(doc)
            select NamedWrite.Undoable).OnUiThread();
}

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, bool PartialRestore);

public sealed record SnapshotThumbnail(int Width, int Height, ReadOnlyMemory<uint> Argb);

[SmartEnum]
public sealed partial class SnapshotClientField {
    public static readonly SnapshotClientField Enabled = new(rasm_rhino_snapshot_operation.client_enabled, static client => client.Enabled);
    public static readonly SnapshotClientField PartialRestore = new(rasm_rhino_snapshot_operation.client_partial, static client => client.PartialRestore);

    internal rasm_rhino_snapshot_operation Operation { get; }

    public Func<SnapshotClient, bool> Read { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Snapshots : NamedTable {

    // --- [ROWS]

    private Snapshots() : base(StringComparer.OrdinalIgnoreCase) { }

    public static Snapshots Table { get; } = new();

    [SupportedOSPlatformGuard("macos27.0")]
    internal static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    protected internal override bool Batches => NativeAvailable;

    protected internal override bool ImportBatches => false;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Ran(doc, (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name))
            .Apply(static SnapshotChange (current, renamed) => new SnapshotChange.Rename(current, renamed)).As());

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Ran(doc, SnapshotName.Validated(entry.Name).Map(static SnapshotChange (held) => new SnapshotChange.Delete(held)));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Held(doc);

    protected internal override Option<Func<RhinoDoc, InputPath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, InputPath, Option<Seq<StateName>>, IO<NamedWrite>>>(static (doc, path, names) => Whole(names, Ran(doc, new SnapshotChange.Import(path))));

    internal static IO<NamedWrite> Ran(RhinoDoc doc, Fin<SnapshotChange> change)
        => IO.lift(change).Bind(held => held.Run(doc)).Map(static _ => NamedWrite.Undoable);

    // --- [HOLDS]

    private static IO<NamedWrite> Held(RhinoDoc doc)
        => IO.lift(() => NativeAvailable
            ? NativeHold(doc)
            : from name in IO.lift(static () => SnapshotName.Validated(Guid.NewGuid().ToString()))
              from saved in new SnapshotChange.Save(name).Run(doc)
              select new NamedWrite(new SnapshotChange.Restore(name, Options: SnapshotRestoration.Animate).Run(doc), new SnapshotChange.Delete(name).Run(doc))).Flatten();

    [SupportedOSPlatform("macos")]
    private static unsafe IO<NamedWrite> NativeHold(RhinoDoc doc)
        => (from session in IO.lift(static () => Session.Native)
            let serial = doc.RuntimeSerialNumber
            from hold in Products.Owned(Native.Acquire(serial, (native, value) => NativeMethods.rasm_rhino_document_snapshot_hold(native, serial, value)))
            from closing in Products.Owned(
                from source in doc.IsHeadless
                    ? use(static () => new EventWatcher(includeHeadlessDocuments: true)).Map(static watcher =>
                        Subscriptions.On<DocumentEventArgs>(handler => watcher.CloseDocument += handler, handler => watcher.CloseDocument -= handler))
                    : IO.pure(Subscriptions.On<DocumentEventArgs>(static handler => RhinoDoc.CloseDocument += handler, static handler => RhinoDoc.CloseDocument -= handler))
                from attached in source.Choose(args => Conversions.Present(args.DocumentSerialNumber == serial, unit)).Within(_ => hold.Release.OnUiThread())
                select attached).Catch(error => hold.Release >> IO.fail<Owned<Unit>>(error))
            select new NamedWrite(
                session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_document_snapshot_hold_restore(native, hold.Value), (status, _) => status.ToFin(serial, unit)),
                closing.Release.Finally(hold.Release).OnUiThread())).OnUiThread();

    // --- [VIEWS]

    private static IO<T> Titled<T>(SnapshotName name, Func<nint, Fin<T>> read)
        => IO.lift(() => {
            using StringWrapper title = new(name);
            return read(title.ConstPointer);
        });

    [SupportedOSPlatform("macos")]
    public static unsafe IO<ViewportInfo> Camera(RhinoDoc doc, SnapshotName name)
        => Products.Transfer(static () => new ViewportInfo(), camera => Titled(name, title => Native.Invoke<Unit>(name, (_, _) =>
            NativeMethods.rasm_rhino_document_snapshot_camera_read(doc.RuntimeSerialNumber, (void*)title, (void*)AttributeEdits.NonConstPointer(camera))).Map(_ => camera))).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, SnapshotName name, int width, int height)
        => Titled(name, title => NativeRows.Read<rasm_rhino_snapshot_thumbnail, SnapshotThumbnail>(
            name,
            static image => new SnapshotThumbnail(image.width, image.height, new ReadOnlySpan<uint>(image.pixels, checked(image.width * image.height)).ToArray()),
            context => NativeMethods.rasm_rhino_document_snapshot_thumbnail_read(doc.RuntimeSerialNumber, (void*)title, width, height, (void*)context, &ReceiveThumbnail))
            .Map(static images => images[0])).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveThumbnail(void* context, rasm_rhino_snapshot_thumbnail* image) => NativeRows.Deliver(context, image, 1);

    // --- [CLIENTS_AND_TEXT]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<SnapshotClient>> Clients(RhinoDoc doc, SnapshotName name)
        => Titled(name, title => NativeRows.Read<rasm_rhino_snapshot_client, SnapshotClient>(
            name,
            static row => new SnapshotClient(row.id, NativeRows.Text(row.name), NativeRows.Text(row.category), row.enabled is not 0, row.partial is not 0),
            context => NativeMethods.rasm_rhino_document_snapshot_clients_read(doc.RuntimeSerialNumber, (void*)title, (void*)context, &NativeRows.Delivered))).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> WriteClient(RhinoDoc doc, SnapshotName name, Guid client, SnapshotClientField field, bool value)
        => (from clients in Clients(doc, name)
            from current in IO.lift(() => Conversions.Required(clients.Find(row => row.Id == client), subject: client))
            let prior = field.Read(current)
            from changed in unless(prior == value, Recorded(doc, nameof(WriteClient), Commits.Undoable(doc, nameof(WriteClient), IO.pure(prior), next =>
                IO.lift(() => SnapshotChange.Write(doc, name, new() { operation = field.Operation, client = client, enabled = Convert.ToByte(next) })), value)).Uninterruptible()).As()
            select changed).OnUiThread();

    internal static IO<Unit> Recorded(RhinoDoc doc, string caption, IO<Unit> change)
        => IO.lift(() => doc.UndoRecordingIsActive ? change : Commits.Commit(doc, caption, new RedrawPolicy.Silent(), change).Map(static committed => committed.Value)).Flatten();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<HashMap<string, string>> UserText(RhinoDoc doc, SnapshotName name)
        => Titled(name, title => NativeRows.Read<rasm_rhino_snapshot_text, (string Key, string Value)>(
            name,
            static row => (NativeRows.Text(row.key), NativeRows.Text(row.value)),
            context => NativeMethods.rasm_rhino_document_snapshot_text_read(doc.RuntimeSerialNumber, (void*)title, (void*)context, &NativeRows.Delivered)).Map(static rows => toHashMap(rows))).OnUiThread();
}
