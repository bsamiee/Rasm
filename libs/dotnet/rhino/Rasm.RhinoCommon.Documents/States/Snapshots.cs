using System.Buffers;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Xml.Linq;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.Render;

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
            IO.lift(() => Stored(doc)).Bind(held => EditTransaction.Recorded(unitIO, _ => IO.lift(() => Store(doc, held))))).As();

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
        => IO.lift(() => Fault.Unless(doc.Snapshots.Contains(Name), RhinoReason.Missing, Name).Bind(_ => {
            FrozenDictionary<Guid, SnapshotClientInfo> registered = doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id);
            return Calls.Each(Conversions.Rows(doc.Snapshots.GetClientIds(Name)), (id, _) => PartialRestore(doc, id).Map(partial => {
                Option<SnapshotClientInfo> info = registered.TryGetValue(id, out SnapshotClientInfo? found) ? Some(found) : None;
                return new SnapshotClient(
                    id, Conversions.Unset(info.Map(static row => row.Name)), Conversions.Unset(info.Map(static row => row.Category)), doc.Snapshots.IsClientEnabled(Name, id), partial);
            }));
        })).OnMainThread;

    [Description("Writes the switches of these clients of the stored snapshot")]
    public IO<Unit> WriteClients(RhinoDoc doc, params Seq<SnapshotClient> clients) {
        return Edited(doc, ReadClients(doc).Bind(held => clients.IterM(client => IO.lift(held.Find(row => row.Id == client.Id).ToFin(Fault.Of(RhinoReason.Missing, client.Id)))
            .Bind(prior => Switched(client, prior)))));

        IO<Unit> Switched(SnapshotClient client, SnapshotClient prior)
            => unless(client.Enabled == prior.Enabled, UndoRecords.Write(
                    doc, Name, IO.pure(prior.Enabled), enabled => Calls.Accepted(() => doc.Snapshots.EnableClient(Name, client.Id, enabled)), client.Enabled)).As()
                >> client.PartialRestore.Filter(partial => prior.PartialRestore != Some(partial)).Traverse(partial => IO.lift(() => Conversions.Required(prior.PartialRestore, subject: client.Id))
                    .Bind(was => UndoRecords.Write(doc, Name, IO.pure(was), value => IO.lift(() => PartialRestore(doc, client.Id, value)).Map(static _ => unit), partial))).As().Map(unit);
    }

    private Fin<Option<bool>> PartialRestore(RhinoDoc doc, Guid client, Option<bool> stated = default)
        => Native.Available
            ? Native.Sent(Name, title => Native.Sent(stated, partial => Native.Value<bool>(client, held =>
                DocumentNative.rhino_snapshot_client_partial_restore_set(doc.RuntimeSerialNumber, title, client, partial, held)))).Map(Some)
            : Fin.Succ(Option<bool>.None);

    [Description("Reads what one client stored with the snapshot, in the client's own form")]
    public IO<ReadOnlyMemory<byte>> ReadData(RhinoDoc doc, Guid client) => IO.lift(() => Stored(doc, Name, client)).OnMainThread;

    public IO<Unit> WriteData(RhinoDoc doc, Guid client, ReadOnlyMemory<byte> data)
        => Edited(doc, ReadData(doc, client).Bind(prior => unless(prior.Span.SequenceEqual(data.Span), UndoRecords.Write(
            doc, Name, IO.pure(prior), stored => IO.lift(() => Store(doc, stored, Name, client)), (ReadOnlyMemory<byte>)data.ToArray())).As()));

    private static Fin<ReadOnlyMemory<byte>> Stored(RhinoDoc doc, Option<string> name = default, Guid client = default)
        => Native.Sent(name, title => Native.Read<byte, ReadOnlyMemory<byte>>(
            (name, client), static bytes => bytes.ToArray(), rows => DocumentNative.rhino_snapshot_data_read(doc.RuntimeSerialNumber, title, client, *rows)));

    private static Fin<Unit> Store(RhinoDoc doc, ReadOnlyMemory<byte> data, Option<string> name = default, Guid client = default)
        => Native.Sent(name, title => Native.Pinned(data, bytes => Native.Value<Unit>(
            (name, client), _ => DocumentNative.rhino_snapshot_data_write(doc.RuntimeSerialNumber, title, client, bytes, (nuint)data.Length), doc)));

    // --- [MATERIALS]

    [Description("""
        Those of these render contents a saved snapshot gives back to an object as its material. A restore looks for them in the model.
        Rhino tells it on a Mac alone, so elsewhere a model with snapshots answers all of them
        """)]
    public static IO<Seq<Guid>> Holding(RhinoDoc doc, Seq<Guid> contents)
        => IO.lift(() => (doc.Snapshots.Count, Native.Available) switch {
            (0, _) => Seq<Guid>(),
            (_, false) => contents,
            (_, true) => Native.Read<byte, Seq<byte[]>>(nameof(doc.Snapshots), Assigned, rows => DocumentNative.rhino_snapshot_table_read(doc.RuntimeSerialNumber, *rows))
                .Map(stored => contents.Filter(id => stored.Exists(data => data.AsSpan().IndexOf(id.ToByteArray()) >= 0)).Strict())
                .IfFail(error => Session.Failed(error, nameof(Holding)).Return(contents)),
        }).OnMainThread;

    private static Seq<byte[]> Assigned(ReadOnlySpan<byte> table) {
        using MemoryStream text = new(table.ToArray());
        return toSeq(XDocument.Load(text).Descendants("object_clients").Descendants("snap_shot_client")
            .SelectMany(static client => client.Attributes("client_data").Select(static held => held.Value).Concat(client.Elements("client_data").Select(static held => held.Value)))
            .Distinct(StringComparer.Ordinal).Select(static data => Convert.FromBase64String(data[(data.LastIndexOf(':') + 1)..]))).Strict();
    }

    // --- [VIEW]

    [Description("Reads the view the snapshot was saved from")]
    public IO<ViewInfo> ReadView(RhinoDoc doc)
        => Scopes.Transfer(static () => new ViewInfo(), view => IO.lift(() => Native.Sent(Name, title => Native.Value<byte>(
                Name, _ => DocumentNative.rhino_snapshot_view_read(doc.RuntimeSerialNumber, title, (ON_3dmView*)ViewNonConstPointer(view)), view)))
            .Map(_ => view))
            .OnMainThread;

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint ViewNonConstPointer(ViewInfo view);
}
