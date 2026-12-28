using System.Buffers;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, Option<bool> PartialRestore);

public sealed unsafe record SnapshotState(string Name) : NamedState(Table, Name) {
    private static readonly SearchValues<char> s_leadingBrackets = SearchValues.Create("()[]{}");
    private static readonly SearchValues<char> s_forbidden = SearchValues.Create(";:*?<>|/\\\"");

    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() => Names(doc).Map<NamedState>(static name => new SnapshotState(name)).Strict())) {
        RecordsRename = true,
        Accepts = static name => !char.IsWhiteSpace(name[0]) && !char.IsWhiteSpace(name[^1]) && !s_leadingBrackets.Contains(name[0])
            && !name.AsSpan().ContainsAny(s_forbidden) && !name.Any(char.IsControl),
        Hold = static (doc, _) => IO.lift(static () => Native.Available).Bind(native => native ? Temporary(doc.RuntimeSerialNumber) : Copied(doc)),
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(Imported),
    };

    [Description("Saves or restores these clients, or every one when none are named")]
    public Option<Seq<Guid>> Clients { get; init; }

    public bool Animate { get; init; }

    [Description("Asks the person before a restore replaces a model state no snapshot holds")]
    public bool WarnUnsaved { get; init; }

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc) {
        IO<Unit> save = Calls.Accepted(() => Clients.Match(Some: selected => doc.Snapshots.Save(Name, selected), None: () => doc.Snapshots.Save(Name)));
        return IO.lift(() => doc.Snapshots.Contains(Name)).Bind(held => held
            ? Kept(doc) >> save
            : EditTransaction.Created(save, _ => when(IO.lift(() => doc.Snapshots.Contains(Name)), Deleted(doc, Name)).As()));
    }

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(doc.Snapshots.Contains(Name), RhinoReason.Missing, Name)) >> Calls.Accepted(() => Clients.Match(
            Some: selected => doc.Snapshots.Restore(Name, selected, skipAnimation: !Animate, skipUnsavedModelWarning: !WarnUnsaved),
            None: () => doc.Snapshots.Restore(Name, skipAnimation: !Animate, skipUnsavedModelWarning: !WarnUnsaved)));

    protected override IO<Unit> Restored(RhinoDoc doc)
        => Kept(doc) >> IO.lift(() => doc.UndoRecordingIsActive).Bind(recording => {
            IO<Unit> restore = EditTransaction.Held(Hold(doc), RestoreCore(doc), coversObjects: true);
            return recording ? Rendered(doc, restore) : restore;
        });

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to)
        => Calls.Accepted(() => doc.Snapshots.Rename(from, to)
            || (Table.Names.Equals(from, to) ? Names(doc).Exists(held => StringComparer.Ordinal.Equals(held, to)) : doc.Snapshots.Contains(to) && !doc.Snapshots.Contains(from)));

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => SetAside(doc, doc.Snapshots.Contains, name => Deleted(doc, name));

    private static Seq<string> Names(RhinoDoc doc) => Conversions.Rows(doc.Snapshots.Names);

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.Snapshots.Delete(name));

    // --- [UNDO]

    private static IO<Unit> Kept(RhinoDoc doc)
        => when(IO.lift(static () => Native.Available),
            IO.lift(() => Native.Read<byte, ReadOnlyMemory<byte>>(
                    doc.RuntimeSerialNumber, static bytes => bytes.ToArray(), rows => DocumentNative.rhino_snapshots_read(doc.RuntimeSerialNumber, *rows)))
                .Bind(held => EditTransaction.Recorded(unitIO, _ => IO.lift(() => Native.Pinned(held, bytes => Native.Value<Unit>(
                    doc.RuntimeSerialNumber, _ => DocumentNative.rhino_snapshots_write(doc.RuntimeSerialNumber, bytes, (nuint)held.Length), doc)))))).As();

    private IO<Unit> Rendered(RhinoDoc doc, IO<Unit> restore) {
        return Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope =>
            from prior in Settings().Scoped(Some(scope))
            from restored in restore
            from next in Settings().Scoped(Some(scope))
            from registered in string.Equals(prior.ToJSON(options: null), next.ToJSON(options: null), StringComparison.Ordinal)
                ? IO.lift(scope.Dispose)
                : UndoRecords.Register(doc, Name, Assigned(prior), Assigned(next), Delivery.Posted, Some<IDisposable>(scope))
            select registered);

        IO<RenderSettings> Settings() => Scopes.Acquired(use(() => doc.RenderSettings).Bind(static live => Calls.Of(live.Duplicate)).Bracket());

        IO<Unit> Assigned(RenderSettings settings) => IO.lift(() => { doc.RenderSettings = settings; }).OnMainThread;
    }

    private static IO<DocumentHold> Temporary(uint document)
        => Scopes.Owned(Native.Acquire(document, (session, handle) => DocumentNative.rhino_snapshot_temporary_save(session, document, handle)))
            .Map(held => new DocumentHold(
                Native.Call<byte>(document, (session, _) => DocumentNative.rhino_snapshot_temporary_restore(session, held.Value)).Map(unit), held.Release));

    private static IO<DocumentHold> Copied(RhinoDoc doc)
        => from name in IO.lift(Aside)
           from saved in Calls.Accepted(() => doc.Snapshots.Save(name))
           select new DocumentHold(Calls.Accepted(() => doc.Snapshots.Restore(name)), when(IO.lift(() => doc.IsLive), Deleted(doc, name)).As());

    private static IO<Unit> Imported(RhinoDoc doc, FilePath path, Option<Seq<string>> names)
        => from whole in IO.lift(Fault.Unless(names.IsNone, RhinoReason.Unsupported, names))
           from allowed in IO.lift(() => Fault.Unless(
               !doc.IsHeadless && (!Command.InCommand() || Command.InScriptRunnerCommand()), RhinoReason.Unsupported, (doc.IsHeadless, InCommand: Command.InCommand())))
           from script in IO.lift(() => Calls.Quoted($"_-Snapshots _Import {path.To()} _Enter"))
           from held in IO.lift(() => toHashSet(Names(doc)))
           from ran in EditTransaction.Created(Calls.Script(doc, script), _ =>
               IO.lift(() => Names(doc).Filter(name => !held.Contains(name)).Strict()).Bind(added => added.IterM(name => Deleted(doc, name))))
           select unit;

    // --- [CLIENTS]

    public IO<Seq<SnapshotClient>> ReadClients(RhinoDoc doc)
        => IO.lift(() => Native.Available
            ? Requested<rhino_snapshot_client, Seq<SnapshotClient>>((title, rows) => DocumentNative.rhino_snapshot_clients_read(doc.RuntimeSerialNumber, title, rows),
                static rows => LanguageExt.Seq.createRange(rows).Map(static row =>
                    new SnapshotClient(row.id, Native.Text(row.name), Native.Text(row.category), row.enabled, Some(row.partial))).Strict())
            : Fault.Unless(doc.Snapshots.Contains(Name), RhinoReason.Missing, Name).Map(_ => {
                FrozenDictionary<Guid, SnapshotClientInfo> registered = doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id);
                return Conversions.Rows(doc.Snapshots.GetClientIds(Name)).Map(id => {
                    Option<SnapshotClientInfo> info = registered.TryGetValue(id, out SnapshotClientInfo? found) ? Some(found) : None;
                    return new SnapshotClient(
                        id, Conversions.Unset(info.Map(static row => row.Name)), Conversions.Unset(info.Map(static row => row.Category)), doc.Snapshots.IsClientEnabled(Name, id), None);
                }).Strict();
            })).OnMainThread;

    [Description("Writes the switches of these clients of the stored snapshot")]
    public IO<Unit> WriteClients(RhinoDoc doc, params Seq<SnapshotClient> clients) {
        return Edited(doc, ReadClients(doc).Bind(held => clients.IterM(client => IO.lift(held.Find(row => row.Id == client.Id).ToFin(Fault.Of(RhinoReason.Missing, client.Id)))
            .Bind(prior => Switched(client, prior)))));

        IO<Unit> Switched(SnapshotClient client, SnapshotClient prior)
            => unless(client.Enabled == prior.Enabled, UndoRecords.Write(
                    doc, Name, IO.pure(prior.Enabled), enabled => Calls.Accepted(() => doc.Snapshots.EnableClient(Name, client.Id, enabled)), client.Enabled)).As()
                >> client.PartialRestore.Filter(partial => prior.PartialRestore != Some(partial)).Traverse(partial => IO.lift(() => Conversions.Required(prior.PartialRestore, subject: client.Id))
                    .Bind(was => UndoRecords.Write(doc, Name, IO.pure(was), value => Written(doc, rhino_snapshot_edit_kind.client_partial_restore, new rhino_snapshot_edit_data {
                        client_partial_restore = new rhino_snapshot_client_partial_restore { client = client.Id, partial = value },
                    }), partial))).As().Map(unit);
    }

    [Description("Reads what one client stored with the snapshot, in the client's own form")]
    public IO<ReadOnlyMemory<byte>> ReadData(RhinoDoc doc, Guid client)
        => IO.lift(() => Requested<byte, ReadOnlyMemory<byte>>(
            (title, rows) => DocumentNative.rhino_snapshot_client_data_read(doc.RuntimeSerialNumber, title, client, rows), static bytes => bytes.ToArray())).OnMainThread;

    public IO<Unit> WriteData(RhinoDoc doc, Guid client, ReadOnlyMemory<byte> data)
        => Edited(doc, ReadData(doc, client).Bind(prior => unless(prior.Span.SequenceEqual(data.Span), UndoRecords.Write(doc, Name, IO.pure(prior), stored =>
            IO.lift(() => Native.Pinned(stored, bytes => Applied(doc, rhino_snapshot_edit_kind.client_data, new rhino_snapshot_edit_data {
                client_data = new rhino_snapshot_client_data { client = client, data = bytes, length = (nuint)stored.Length },
            }))), (ReadOnlyMemory<byte>)data.ToArray())).As()));

    // --- [VIEW]

    [Description("Reads the view the snapshot was saved from")]
    public IO<ViewInfo> ReadView(RhinoDoc doc)
        => Scopes.Transfer(static () => new ViewInfo(), view => IO.lift(() => Native.Sent(Name, title => Native.Value<byte>(
                Name, _ => DocumentNative.rhino_snapshot_view_read(doc.RuntimeSerialNumber, title, (ON_3dmView*)ViewNonConstPointer(view)), view)))
            .Map(_ => view))
            .OnMainThread;

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint ViewNonConstPointer(ViewInfo view);

    // --- [ACCESS]

    private Fin<T> Requested<TRow, T>(Func<rhino_text, rhino_rows, rhino_status> entry, Func<ReadOnlySpan<TRow>, T> read) where TRow : unmanaged
        => Native.Sent(Name, title => Native.Read(Name, read, rows => entry(title, *rows)));

    private IO<Unit> Written(RhinoDoc doc, rhino_snapshot_edit_kind kind, rhino_snapshot_edit_data data) => IO.lift(() => Applied(doc, kind, data));

    private Fin<Unit> Applied(RhinoDoc doc, rhino_snapshot_edit_kind kind, rhino_snapshot_edit_data data)
        => Native.Sent(Name, title => Native.Value<Unit>(Name, _ => {
            rhino_snapshot_edit edit = new() { kind = kind, data = data };
            return DocumentNative.rhino_snapshot_edit_apply(doc.RuntimeSerialNumber, title, &edit);
        }, doc));
}
