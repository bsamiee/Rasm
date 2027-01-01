using System.Buffers;
using System.Drawing;
using System.Xml.Linq;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, Option<bool> PartialRestore = default) {
    internal static Fin<Seq<(SnapshotClient Prior, SnapshotClient Next)>> Changes(Seq<SnapshotClient> clients, Seq<SnapshotClient> desired) {
        HashMap<Guid, SnapshotClient> stored = toHashMap(clients.Map(static client => (client.Id, client)));
        return Conversions.Unique(desired, static client => client.Id).Bind(rows => Calls.Each(rows, (client, index) =>
            from prior in stored.Find(client.Id).ToFin(Fault.Of(RhinoReason.Missing, client.Id, index))
            from supported in Fault.Unless(client.PartialRestore.IsNone || prior.PartialRestore.IsSome, RhinoReason.Unsupported, client.Id, index)
            select (prior, client)));
    }
}

public sealed record ArchivedSnapshot(Guid Id, string Name, int Order, Seq<SnapshotClient> Clients, HashMap<EqStringOrdinalIgnoreCase, string, string> Text) {
    public Option<(string Format, ReadOnlyMemory<byte> Bytes)> Thumbnail { get; private init; }

    public static IO<Seq<ArchivedSnapshot>> Read(File3dm file)
        => IO.lift(() => toSeq(file.AllNamedSnapshots.OrderBy(static row => row.Order).ThenBy(static row => row.Name, StringComparer.OrdinalIgnoreCase))
            .Map(static row => new ArchivedSnapshot(row.Id, row.Name, row.Order, Stored(row), UserText.Of(row.GetUserStrings())) {
                Thumbnail = Optional(row.GetThumbnail(out string format)).Map(bytes => (format, (ReadOnlyMemory<byte>)bytes)),
            }).Strict());

    private static Seq<SnapshotClient> Stored(File3dmNamedSnapshot row)
        => Conversions.Rows(row.GetClients()).Map(static client => new SnapshotClient(client.Id, client.Name, client.Category, client.IsEnabled)).Strict();

    public IO<Unit> Write(File3dm file)
        => (from row in Located(file)
            from valid in IO.lift(SnapshotState.Table.Accepted(Name))
            from free in IO.lift(() => Fault.Unless(file.AllNamedSnapshots.FindName(Name) is not { } other || other.Id == Id, RhinoReason.Taken, Name))
            from changes in IO.lift(SnapshotClient.Changes(Stored(row), Clients))
            from keys in IO.lift(Fault.Unless(!Text.ContainsKey(""), RhinoReason.Unqualified, Id))
            let prior = (row.Name, row.Order, Text: UserText.Of(row.GetUserStrings()))
            let toggles = changes.Filter(static edit => edit.Prior.Enabled != edit.Next.Enabled).Strict()
            from written in (UserText.Write(row, UserText.Replacing(prior.Text, Text))
                    >> toggles.IterM(edit => Calls.Accepted(() => row.EnableClient(edit.Next.Id, edit.Next.Enabled)))
                    >> IO.lift(() => { (row.Name, row.Order) = (Name, Order); }))
                .Ensuring(result => result.IsSucc ? unitIO : toggles.Map(edit => Calls.Accepted(() => row.EnableClient(edit.Prior.Id, edit.Prior.Enabled)))
                    .Add(UserText.Write(row, UserText.Replacing(Text, prior.Text)))
                    .Add(IO.lift(() => { (row.Name, row.Order) = (prior.Name, prior.Order); })).RunEvery())
            select written).Uninterrupted;

    public IO<Unit> Delete(File3dm file) => Located(file).Bind(row => Calls.Accepted(() => file.AllNamedSnapshots.Delete(row)));

    private IO<File3dmNamedSnapshot> Located(File3dm file) => IO.lift(() => Conversions.Required(file.AllNamedSnapshots.FindId(Id), subject: Id));
}

public sealed unsafe record SnapshotState(string Name) : NamedState(Table, Name) {
    private static readonly SearchValues<char> s_leadingBrackets = SearchValues.Create("()[]{}");
    private static readonly SearchValues<char> s_forbidden = SearchValues.Create(";:*?<>|/\\\"");

    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() => Names(doc).Map<NamedState>(static name => new SnapshotState(name)).Strict())) {
        RecordsRename = true,
        Accepts = static name => !char.IsWhiteSpace(name[0]) && !char.IsWhiteSpace(name[^1]) && !s_leadingBrackets.Contains(name[0])
            && !name.AsSpan().ContainsAny(s_forbidden) && !name.Any(char.IsControl),
        Hold = static (doc, _) => IO.lift(static () => Native.Available).Bind(native => native ? Temporary(doc.RuntimeSerialNumber) : Copied(doc)),
        Importing = Some(Imported),
    };

    public Option<Seq<Guid>> Clients { get; init; }
    public bool Animate { get; init; }
    public bool WarnUnsaved { get; init; }
    public bool DropUserStrings { get; init; }

    private static Seq<string> Names(RhinoDoc doc) => Conversions.Rows(doc.Snapshots.Names);
    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.Snapshots.Delete(name));

    private static Fin<ReadOnlyMemory<byte>> Stored(RhinoDoc doc, Option<string> name = default, Guid client = default)
        => Native.Sent(name, title => Native.Read<byte, ReadOnlyMemory<byte>>(
            (name, client), static bytes => bytes.ToArray(), rows => NativeMethods.rhino_snapshot_data_read(doc.RuntimeSerialNumber, title, client, *rows)));

    private static Fin<Unit> Store(RhinoDoc doc, ReadOnlyMemory<byte> data, Option<string> name = default, Guid client = default)
        => Native.Sent(name, title => Native.Pinned(data, bytes => Native.Value<Unit>(
            (name, client), _ => NativeMethods.rhino_snapshot_data_write(doc.RuntimeSerialNumber, title, client, bytes, (nuint)data.Length), doc)));

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc) {
        IO<Unit> save = Calls.Accepted(() => Clients.Match(Some: selected => doc.Snapshots.Save(Name, selected), None: () => doc.Snapshots.Save(Name)));
        return IO.lift(() => doc.Snapshots.Contains(Name)).Bind(held => held
            ? Kept(doc) >> (DropUserStrings ? save : UserText.Read((doc.Snapshots, Name))
                .Bind(text => save >> unless(text.IsEmpty, UserText.Write((doc.Snapshots, Name), text.Map(static value => Some(value)))).As()))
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

    private static IO<Unit> Imported(RhinoDoc doc, FilePath path, Option<Seq<string>> names) {
        return names.Match(
            Some: wanted => wanted.IsEmpty ? unitIO : Archives.Use(path, file =>
                from listed in IO.lift(() => Conversions.Rows(file.AllNamedSnapshots))
                from chosen in IO.lift(Table.Selected(listed.Map(static row => row.Name), wanted))
                from dropped in listed.Filter(row => !chosen.Contains(row.Name)).Strict().IterM(row => Calls.Accepted(() => file.AllNamedSnapshots.Delete(row)))
                from imported in Archives.Writer(file).Use(Import)
                select imported),
            None: () => Import(path));

        IO<Unit> Import(FilePath source)
            => (from script in IO.lift(() => Calls.Quoted($"_-Snapshots _Import {source.To()} _Enter"))
                from held in IO.lift(() => Names(doc).ToFrozenSet(Table.Names))
                from ran in Native.Available && held.Count > 0
                    ? Kept(doc) >> Calls.Script(doc, script)
                    : EditTransaction.Created(Calls.Script(doc, script), _ =>
                        IO.lift(() => Names(doc).Filter(name => !held.Contains(name)).Strict()).Bind(added => added.IterM(name => Deleted(doc, name))))
                select ran).OnMainThread;
    }

    public IO<T> Thumbnail<T>(RhinoDoc doc, Size size, Func<Option<Bitmap>, IO<T>> read)
        => (from present in IO.lift(() => Fault.Unless(doc.Snapshots.Contains(Name), RhinoReason.Missing, Name))
            from valid in IO.lift(Fault.Unless(size.Width > 0 && size.Height > 0, RhinoReason.OutOfRange, size))
            from bitmap in Scopes.Acquired(Calls.Maybe(() => doc.Snapshots.GetThumbnail(Name, size.Width, size.Height)))
            from result in read(bitmap)
            select result).Bracket().OnMainThread;

    public IO<ViewInfo> ReadView(RhinoDoc doc)
        => Scopes.Transfer(static () => new ViewInfo(), view => IO.lift(() => Native.Sent(Name, title => Native.Value<byte>(
                Name, _ => NativeMethods.rhino_snapshot_view_read(doc.RuntimeSerialNumber, title, (ON_3dmView*)view.NonConstPointer()), view)))
            .Map(_ => view))
            .OnMainThread;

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

        IO<RenderSettings> Settings() => Scopes.Acquired(RenderSettingsSource.Snapshot(doc));

        IO<Unit> Assigned(RenderSettings settings) => IO.lift(() => { doc.RenderSettings = settings; }).OnMainThread;
    }

    private static IO<DocumentHold> Temporary(uint document)
        => Scopes.Owned(Native.Acquire(document, (session, handle) => NativeMethods.rhino_snapshot_temporary_save(session, document, handle)))
            .Map(held => new DocumentHold(
                Native.Call<byte>(document, (session, _) => NativeMethods.rhino_snapshot_temporary_restore(session, held.Value)).Map(unit), held.Release));

    private static IO<DocumentHold> Copied(RhinoDoc doc)
        => from name in IO.lift(Aside)
           from saved in Calls.Accepted(() => doc.Snapshots.Save(name))
           select DocumentHold.Temporary(IO.lift(() => doc.IsLive && doc.Snapshots.Contains(name)),
               Calls.Accepted(() => doc.Snapshots.Restore(name)), Deleted(doc, name));

    // --- [CLIENTS]

    public IO<Seq<SnapshotClient>> ReadClients(RhinoDoc doc)
        => IO.lift(() => Fault.Unless(doc.Snapshots.Contains(Name), RhinoReason.Missing, Name).Bind(_ => {
            FrozenDictionary<Guid, SnapshotClientInfo> registered = doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id);
            return Calls.Each(Conversions.Rows(doc.Snapshots.GetClientIds(Name)), (id, _) => PartialRestore(doc, id).Map(partial => {
                Option<SnapshotClientInfo> info = registered.TryGetValue(id, out SnapshotClientInfo? found) ? Some(found) : None;
                return new SnapshotClient(id, Conversions.Unset(info.Map(static row => row.Name)), Conversions.Unset(info.Map(static row => row.Category)),
                    doc.Snapshots.IsClientEnabled(Name, id), partial);
            }));
        })).OnMainThread;

    public IO<Unit> WriteClients(RhinoDoc doc, params Seq<SnapshotClient> clients) {
        return Edited(doc, ReadClients(doc).Bind(held => IO.lift(SnapshotClient.Changes(held, clients))).Bind(changes => changes.IterM(edit => Switched(edit.Next, edit.Prior))));

        IO<Unit> Switched(SnapshotClient client, SnapshotClient prior)
            => unless(client.Enabled == prior.Enabled, UndoRecords.Write(
                    doc, Name, IO.pure(prior.Enabled), enabled => Calls.Accepted(() => doc.Snapshots.EnableClient(Name, client.Id, enabled)), client.Enabled)).As()
                >> (from was in prior.PartialRestore from next in client.PartialRestore where was != next select (was, next))
                    .Traverse(change => UndoRecords.Write(doc, Name, IO.pure(change.was), value => IO.lift(() => PartialRestore(doc, client.Id, value)).Map(unit), change.next)).As().Map(unit);
    }

    private Fin<Option<bool>> PartialRestore(RhinoDoc doc, Guid client, Option<bool> stated = default)
        => Native.Available
            ? Native.Sent(Name, title => Native.Sent(stated, partial => Native.Value<bool>(client, held =>
                NativeMethods.rhino_snapshot_client_partial_restore_set(doc.RuntimeSerialNumber, title, client, partial, held)))).Map(Some)
            : Option<bool>.None;

    public IO<ReadOnlyMemory<byte>> ReadData(RhinoDoc doc, Guid client) => IO.lift(() => Stored(doc, Name, client)).OnMainThread;

    public IO<Unit> WriteData(RhinoDoc doc, Guid client, ReadOnlyMemory<byte> data)
        => Edited(doc, ReadData(doc, client).Bind(prior => unless(prior.Span.SequenceEqual(data.Span), UndoRecords.Write(
            doc, Name, IO.pure(prior), stored => IO.lift(() => Store(doc, stored, Name, client)), (ReadOnlyMemory<byte>)data.ToArray())).As()));

    // --- [MATERIALS]

    public static IO<Seq<Guid>> Holding(RhinoDoc doc, Seq<Guid> contents)
        => IO.lift(() => (doc.Snapshots.Count, Native.Available) switch {
            (0, _) => Seq<Guid>(),
            (_, false) => contents,
            (_, true) => Native.Read<byte, Seq<byte[]>>(nameof(doc.Snapshots), Assigned, rows => NativeMethods.rhino_snapshot_table_read(doc.RuntimeSerialNumber, *rows))
                .Map(stored => contents.Map(static id => (Id: id, Bytes: id.ToByteArray()))
                    .Filter(item => stored.Exists(data => data.AsSpan().IndexOf(item.Bytes) >= 0)).Map(static item => item.Id).Strict())
                .IfFail(error => Session.Failed(error, nameof(Holding)).Return(contents)),
        }).OnMainThread;

    private static Seq<byte[]> Assigned(ReadOnlySpan<byte> table) {
        using MemoryStream text = new(table.ToArray());
        return toSeq(XDocument.Load(text).Descendants("object_clients").Descendants("snap_shot_client")
            .SelectMany(static client => client.Attributes("client_data").Select(static held => held.Value).Concat(client.Elements("client_data").Select(static held => held.Value)))
            .Distinct(StringComparer.Ordinal).Select(static data => Convert.FromBase64String(data[(data.LastIndexOf(':') + 1)..]))).Strict();
    }
}
