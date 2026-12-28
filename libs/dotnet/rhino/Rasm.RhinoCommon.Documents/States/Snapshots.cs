using System.Buffers;
using System.Buffers.Binary;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, Option<bool> PartialRestore);

public closed record SnapshotThumbnail {
    public sealed record Pixels(int Width, int Height, ReadOnlyMemory<uint> Argb) : SnapshotThumbnail;

    public sealed record Encoded(string Format, ReadOnlyMemory<byte> Bytes) : SnapshotThumbnail;
}

public sealed record SnapshotFacts(
    StateName Name, int Order, Seq<SnapshotClient> Clients, HashMap<EqStringOrdinalIgnoreCase, string, string> Text, Func<int, int, IO<SnapshotThumbnail>> Thumbnail);

public sealed record SnapshotEdit {
    public HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Texts { get; init; }

    public bool ReplacesTexts { get; init; }

    public Seq<SnapshotClientEdit> Clients { get; init; }

    public Option<int> Order { get; init; }
}

public sealed record SnapshotClientEdit(Guid Id) {
    public Option<bool> Enabled { get; init; }

    public Option<bool> PartialRestore { get; init; }

    public Option<ReadOnlyMemory<byte>> Data { get; init; }
}

public sealed record SnapshotState(StateName Name) : NamedState(Snapshots.Table, Name) {
    public Option<Seq<Guid>> Clients { get; init; }

    public bool Animate { get; init; }

    public bool WarnUnsaved { get; init; }

    protected internal override bool CoversObjects => true;

    protected internal override IO<Unit> Save(RhinoDoc doc)
        => IO.lift(() => doc.Snapshots.Contains(Name)).Bind(held => held ? Saved(doc) : EditTransaction.Created(Saved(doc), _ => Snapshots.Deleted(doc, Name))).OnMainThread;

    protected internal override IO<Unit> Restore(RhinoDoc doc)
        => (Snapshots.Present(doc, Name) >> Calls.Accepted(() => Clients.Match(
            Some: selected => doc.Snapshots.Restore(Name, selected, skipAnimation: !Animate, skipUnsavedModelWarning: !WarnUnsaved),
            None: () => doc.Snapshots.Restore(Name, skipAnimation: !Animate, skipUnsavedModelWarning: !WarnUnsaved)))).OnMainThread;

    private IO<Unit> Saved(RhinoDoc doc) => Calls.Accepted(() => Clients.Match(Some: selected => doc.Snapshots.Save(Name, selected), None: () => doc.Snapshots.Save(Name)));
}

public sealed record SnapshotAddress(TableSource Source, StateName Name) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Source switch {
            RhinoDoc doc => IO.lift(StoreInterpreter () => new SnapshotInterpreter(now, doc, Name)),
            File3dm => IO.fail<StoreInterpreter>(Fault.Of(StorageReason.Unsupported, (Address: this, Source: typeof(File3dm)))),
        };
}

public sealed unsafe class Snapshots : NamedTable {
    private static readonly SearchValues<char> s_leadingBrackets = SearchValues.Create("()[]{}");
    private static readonly SearchValues<char> s_forbidden = SearchValues.Create(";:*?<>|/\\\"");

    private Snapshots() : base(StringComparer.OrdinalIgnoreCase) { }

    public static Snapshots Table { get; } = new();

    // --- [ROWS]

    protected internal override Fin<Unit> Accepted(StateName entry) {
        string name = entry;
        return Fault.Unless(
            !char.IsWhiteSpace(name[0]) && !char.IsWhiteSpace(name[^1]) && !s_leadingBrackets.Contains(name[0])
                && !name.AsSpan().ContainsAny(s_forbidden) && !name.Any(char.IsControl),
            RhinoReason.Unqualified, name);
    }

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Filter(Shown).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Map(static snapshot => new NamedEntry(Table, snapshot.Name, Conversions.Present(snapshot.Id))).Strict());

    protected internal override IO<Unit> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => (Present(doc, entry.Name) >> EditTransaction.Recorded(Renamed(doc, entry.Name, name), _ => Renamed(doc, name, entry.Name))).OnMainThread;

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => IO.lift(() => Filed(file, entry.Name).Map(snapshot => snapshot.Name = name)).Map(unit);

    protected internal override IO<Unit> Delete(RhinoDoc doc, NamedEntry entry)
        => (Present(doc, entry.Name) >> Removed(entry.Name, doc.Snapshots.Contains, (from, to) => Renamed(doc, from, to), name => Deleted(doc, name))).OnMainThread;

    protected internal override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => IO.lift(() => Filed(file, entry.Name)).Bind(snapshot => Calls.Accepted(() => file.AllNamedSnapshots.Delete(snapshot)));

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc, Option<Seq<Guid>> viewports)
        => IO.lift(static () => Native.Available).Bind(native => native ? Temporary(doc.RuntimeSerialNumber) : Duplicate(doc)).OnMainThread;

    private static IO<DocumentHold> Temporary(uint document)
        => Scopes.Owned(Native.Acquire(document, (session, handle) => DocumentNative.rhino_snapshot_hold_add(session, document, handle)))
            .Map(held => new DocumentHold(
                Native.Call<byte>(document, (session, _) => DocumentNative.rhino_snapshot_hold_restore(session, held.Value)).Map(unit), held.Release));

    private static IO<DocumentHold> Duplicate(RhinoDoc doc)
        => from name in IO.lift(AsideName)
           from saved in Calls.Accepted(() => doc.Snapshots.Save(name))
           select new DocumentHold(Calls.Accepted(() => doc.Snapshots.Restore(name)), Deleted(doc, name));

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<Unit>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<Unit>>>(static (doc, path, names) =>
            (from whole in IO.lift(Fault.Unless(names.IsNone, RhinoReason.Unsupported, names))
             from allowed in IO.lift(() => Fault.Unless(
                 !doc.IsHeadless && (!Command.InCommand() || Command.InScriptRunnerCommand()),
                 RhinoReason.Unsupported, (doc.IsHeadless, InCommand: Command.InCommand())))
             from script in IO.lift(() => Calls.Quoted($"_-Snapshots _Import {path.To()} _Enter"))
             from held in IO.lift(() => toHashSet(Conversions.Rows(doc.Snapshots.Names)))
             from ran in EditTransaction.Created(Calls.Script(doc, script), _ =>
                 IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Filter(name => !held.Contains(name)).Strict()).Bind(added => added.IterM(name => Deleted(doc, name))))
             select unit).OnMainThread);

    // --- [CHANGES]

    private static IO<Unit> Renamed(RhinoDoc doc, string from, string to)
        => Calls.Accepted(() => doc.Snapshots.Rename(from, to)
            || (Table.Comparer.Equals(from, to)
                ? Conversions.Rows(doc.Snapshots.Names).Exists(held => StringComparer.Ordinal.Equals(held, to))
                : doc.Snapshots.Contains(to) && !doc.Snapshots.Contains(from)));

    internal static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.Snapshots.Delete(name));

    public static IO<Unit> Edit(TableSource source, StateName name, SnapshotEdit edit)
        => ValidateTexts(edit.Texts) >> (source switch {
            RhinoDoc doc => IO.lift(() => Fault.Unless(edit.Order.IsNone, RhinoReason.Unsupported, (Edit: edit, Source: typeof(RhinoDoc))))
                >> Commits.Write(doc, Present(doc, name) >> EditTexts(doc, name, edit) >> edit.Clients.IterM(client => EditClient(doc, name, client))),
            File3dm file => from supported in IO.lift(() => Fault.Unless(
                                edit.Clients.ForAll(static client => client.PartialRestore.IsNone && client.Data.IsNone), RhinoReason.Unsupported, (Edit: edit, Source: typeof(File3dm))))
                            from snapshot in IO.lift(() => Filed(file, name))
                            from texts in UserText.Write(snapshot, Edited(UserText.Of(snapshot.GetUserStrings()), edit))
                            from clients in edit.Clients.IterM(client => client.Enabled.Traverse(enabled => Calls.Accepted(() => snapshot.EnableClient(client.Id, enabled))).As().Map(unit))
                            from ordered in IO.lift(() => edit.Order.Iter(position => snapshot.Order = position))
                            select unit,
        }).Uninterrupted;

    private static IO<Unit> EditClient(RhinoDoc doc, StateName name, SnapshotClientEdit edit) {
        return from held in edit.Enabled.IsSome || edit.PartialRestore.IsSome
                   ? IO.lift(() => Clients(doc, name).Bind(clients => clients.Find(row => row.Id == edit.Id).ToFin(Fault.Of(RhinoReason.Missing, edit.Id)).Map(Some)))
                   : IO.pure(Option<SnapshotClient>.None)
               from enabled in Changed(held.Map(static client => client.Enabled), edit.Enabled, next => Calls.Accepted(() => doc.Snapshots.EnableClient(name, edit.Id, next)))
               from partial in Changed(held.Bind(static client => client.PartialRestore), edit.PartialRestore, next =>
                   IO.lift(() => Applied(doc, name, rhino_snapshot_change_kind.client_partial_restore, new rhino_snapshot_change_data {
                       client_partial_restore = new rhino_snapshot_client_partial_restore { client = edit.Id, partial = next },
                   })))
               from data in edit.Data.Traverse(next => OptionalData(doc, name, edit.Id).Map(static prior => prior.IfNone(ReadOnlyMemory<byte>.Empty)).Bind(prior =>
                   unless(prior.Span.SequenceEqual(next.Span), UndoRecords.Write(doc, name, IO.pure(prior), Stored, (ReadOnlyMemory<byte>)next.ToArray())).As())).As()
               select unit;

        IO<Unit> Changed(Option<bool> prior, Option<bool> next, Func<bool, IO<Unit>> write)
            => next.Filter(value => Some(value) != prior).Traverse(value =>
                IO.lift(() => Conversions.Required(prior, subject: edit.Id)).Bind(held => UndoRecords.Write(doc, name, IO.pure(held), write, value))).As().Map(unit);

        IO<Unit> Stored(ReadOnlyMemory<byte> payload)
            => IO.lift(() => Native.Pinned(payload, bytes => Applied(doc, name, rhino_snapshot_change_kind.client_data, new rhino_snapshot_change_data {
                client_data = new rhino_snapshot_client_data { client = edit.Id, data = bytes, length = (nuint)payload.Length },
            })));
    }

    // --- [TEXT]

    private static IO<Unit> ValidateTexts(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> values)
        => IO.lift(() => Calls.Each(values.ToSeq(), static (row, index) => Fault.Unless(
            !string.IsNullOrEmpty(row.Key) && !row.Key.Contains('\0', StringComparison.Ordinal)
            && row.Value.ForAll(static value => value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal)), RhinoReason.Unqualified, row.Key, index))).Map(unit);

    private static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Edited(HashMap<EqStringOrdinalIgnoreCase, string, string> held, SnapshotEdit edit)
        => edit.ReplacesTexts
            ? UserText.Replacing(held, toHashMap<EqStringOrdinalIgnoreCase, string, string>(edit.Texts.ToSeq().Choose(static row => row.Value.Map(value => (row.Key, value)))))
            : edit.Texts;

    private static IO<Unit> EditTexts(RhinoDoc doc, StateName name, SnapshotEdit edit)
        => from held in IO.lift(() => UserText.Of(doc.Snapshots.GetUserStrings(name)))
           let changed = Edited(held, edit).Filter((key, value) => held.Find(key) != value)
           let prior = toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(toSeq(changed.Keys).Map(key => (key, held.Find(key))))
           from written in unless(changed.IsEmpty, Native.Available
               ? EditTransaction.Recorded(IO.lift(() => WriteTexts(doc, name, changed)), _ => IO.lift(() => WriteTexts(doc, name, prior)))
               : changed.ToSeq().IterM(row => EditTransaction.Recorded(WriteText(doc, name, row.Key, row.Value), _ => WriteText(doc, name, row.Key, held.Find(row.Key))))).As()
           select written;

    private static IO<Unit> WriteText(RhinoDoc doc, StateName name, string key, Option<string> text)
        => Calls.Accepted(() => text.Match(Some: value => doc.Snapshots.SetUserString(name, key, value), None: () => doc.Snapshots.DeleteUserString(name, key)));

    private static Fin<Unit> WriteTexts(RhinoDoc doc, StateName name, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> texts) {
        Seq<(string Key, string? Value)> entries = texts.ToSeq().Map(static row => (row.Key, row.Value.ValueUnsafe())).Strict();
        char[] units = GC.AllocateUninitializedArray<char>(entries.Sum(static row => row.Key.Length + (row.Value?.Length ?? 0)));
        rhino_text_pair[] rows = GC.AllocateUninitializedArray<rhino_text_pair>(entries.Count);
        fixed (char* start = units) {
            char* next = start;
            foreach ((int index, (string Key, string? Value) entry) in entries.AsEnumerable().Index()) {
                rows[index] = new() {
                    key = Encode(entry.Key, ref next),
                    value = entry.Value is { } value ? Encode(value, ref next) : default,
                };
            }

            return Native.Pinned<rhino_text_pair, Fin<Unit>>(rows.AsMemory(), pairs => Applied(doc, name, rhino_snapshot_change_kind.texts, new rhino_snapshot_change_data {
                texts = new rhino_snapshot_texts { pairs = pairs, count = (nuint)rows.Length },
            }));
        }

        static rhino_text Encode(string text, ref char* next) {
            text.AsSpan().CopyTo(new Span<char>(next, text.Length));
            rhino_text encoded = new() { units = (ushort*)next, count = (nuint)text.Length };
            next += text.Length;
            return encoded;
        }
    }

    // --- [READS]

    public static IO<Seq<SnapshotFacts>> Read(TableSource source)
        => source switch {
            RhinoDoc doc => IO.lift(() => (
                    Rows: Conversions.Rows(doc.Snapshots.Names).Filter(Shown).Map(static (name, order) => (Name: name, Order: order)).Strict(),
                    Registered: Native.Available ? Option<FrozenDictionary<Guid, SnapshotClientInfo>>.None : Some(doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id))))
                .Bind(state => state.Rows.MapM(row => IO.lift(() => Facts(doc, row.Name, row.Order, state.Registered))))
                .OnMainThread,
            File3dm file => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Traverse(static snapshot => StateName.Validated(snapshot.Name).Map(name => new SnapshotFacts(
                    name,
                    snapshot.Order,
                    Conversions.Rows(snapshot.GetClients()).Map(static client => new SnapshotClient(client.Id, client.Name, client.Category, client.IsEnabled, None)).Strict(),
                    UserText.Of(snapshot.GetUserStrings()),
                    (_, _) => IO.lift(() => Conversions.Required(snapshot.GetThumbnail(out string format))
                        .Map(SnapshotThumbnail (bytes) => new SnapshotThumbnail.Encoded(format, bytes))))))
                .As()),
        };

    private static Fin<SnapshotFacts> Facts(RhinoDoc doc, string raw, int order, Option<FrozenDictionary<Guid, SnapshotClientInfo>> registered)
        => from name in StateName.Validated(raw)
           from clients in Clients(doc, name, registered)
           select new SnapshotFacts(name, order, clients, UserText.Of(doc.Snapshots.GetUserStrings(name)), (width, height) => Thumbnail(doc, name, width, height));

    public static IO<ViewportInfo> Camera(RhinoDoc doc, StateName name)
        => Scopes.Transfer(static () => new ViewportInfo(), camera => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rhino_snapshot_camera_read(doc.RuntimeSerialNumber, title, (void*)Interop.NativeNonConstPointer(camera)), camera)))
            .Map(_ => camera))
            .OnMainThread;

    public static IO<ViewInfo> View(RhinoDoc doc, StateName name)
        => Scopes.Transfer(static () => new ViewInfo(), view => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rhino_snapshot_view_read(doc.RuntimeSerialNumber, title, (void*)ViewNonConstPointer(view)), view)))
            .Map(_ => view))
            .OnMainThread;

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint ViewNonConstPointer(ViewInfo view);

    public static IO<ReadOnlyMemory<byte>> Data(RhinoDoc doc, StateName name, Guid client)
        => IO.lift(() => Requested<byte, ReadOnlyMemory<byte>>(doc, name, new() {
            kind = rhino_snapshot_read_kind.client_data, client = client,
        }, static bytes => bytes.ToArray())).OnMainThread;

    internal static IO<Option<ReadOnlyMemory<byte>>> OptionalData(RhinoDoc doc, StateName name, Guid id)
        => (Data(doc, name, id).Map(Some)
                | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
            .Map(static found => found.Filter(static bytes => !bytes.IsEmpty));

    private static Fin<Seq<SnapshotClient>> Clients(RhinoDoc doc, StateName name, Option<FrozenDictionary<Guid, SnapshotClientInfo>> registered = default) {
        if (Native.Available)
            return Requested<rhino_snapshot_client, Seq<SnapshotClient>>(doc, name, new() { kind = rhino_snapshot_read_kind.clients },
                static rows => LanguageExt.Seq.createRange(rows).Map(static row =>
                    new SnapshotClient(row.id, Native.Text(row.name), Native.Text(row.category), row.enabled, Some(row.partial))).Strict());
        FrozenDictionary<Guid, SnapshotClientInfo> catalog = registered.IfNone(() => doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id));
        return Fault.Unless(doc.Snapshots.Contains(name), RhinoReason.Missing, name).Map(_ =>
            Conversions.Rows(doc.Snapshots.GetClientIds(name)).Map(id => {
                Option<SnapshotClientInfo> info = catalog.TryGetValue(id, out SnapshotClientInfo? found) ? Some(found) : None;
                return new SnapshotClient(
                    id,
                    Conversions.Unset(info.Map(static row => row.Name)),
                    Conversions.Unset(info.Map(static row => row.Category)),
                    doc.Snapshots.IsClientEnabled(name, id),
                    None);
            }).Strict());
    }

    private static IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, StateName name, int width, int height)
        => IO.lift(() => Fault.Unless(width > 0 && height > 0 && width <= int.MaxValue / height, RhinoReason.OutOfRange, (width, height)))
            .Bind(_ => Native.Available
                ? IO.lift(() => Requested<rhino_pixels, Fin<SnapshotThumbnail>>(doc, name, new() {
                    kind = rhino_snapshot_read_kind.thumbnail, width = width, height = height,
                }, images => images is [var image, ..]
                    ? Copied(image.region.Width, image.region.Height, image.data, checked((nint)image.stride), image.bottom_up)
                    : Fault.Of(RhinoReason.Missing, name)).Flatten())
                : (from bitmap in use(IO.lift(() => Conversions.Required(doc.Snapshots.GetThumbnail(name, width, height), subject: name)))
                   from rows in use(
                       IO.lift(() => bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb)),
                       locked => IO.lift(() => bitmap.UnlockBits(locked)))
                   select (SnapshotThumbnail)Copied(bitmap.Width, bitmap.Height, (void*)rows.Scan0, rows.Stride)).Bracket())
            .OnMainThread;

    private static SnapshotThumbnail.Pixels Copied(int columns, int lines, void* data, nint stride, bool bottomUp = false) {
        uint[] pixels = GC.AllocateUninitializedArray<uint>(checked(columns * lines));
        for (int row = 0; row < lines; row++)
            new ReadOnlySpan<uint>((byte*)data + checked(stride * (bottomUp ? lines - 1 - row : row)), columns)
                .CopyTo(pixels.AsSpan(row * columns, columns));
        return new SnapshotThumbnail.Pixels(columns, lines, pixels);
    }

    private static Fin<T> Requested<TRow, T>(RhinoDoc doc, StateName name, rhino_snapshot_request request, Func<ReadOnlySpan<TRow>, T> read)
        where TRow : unmanaged
        => Native.Sent(name, title => Native.Read<byte, TRow, T>(name, read, (_, rows) => {
            rhino_snapshot_request query = request with { name = title };
            return DocumentNative.rhino_snapshot_read(doc.RuntimeSerialNumber, &query, rows);
        }).Map(static result => result.Rows));

    // --- [ACCESS]

    private static Fin<Unit> Applied(RhinoDoc doc, StateName name, rhino_snapshot_change_kind kind, rhino_snapshot_change_data data)
        => Native.Sent(name, title => Native.Value<Unit>(name, _ => {
            rhino_snapshot_change change = new() { name = title, kind = kind, data = data };
            return DocumentNative.rhino_snapshot_change_apply(doc.RuntimeSerialNumber, &change);
        }, doc));

    private static Fin<File3dmNamedSnapshot> Filed(File3dm file, string name) => Optional(file.AllNamedSnapshots.FindName(name)).ToFin(Table.Missing(name));

    internal static IO<Unit> Present(RhinoDoc doc, string name) => IO.lift(() => Fault.Unless(doc.Snapshots.Contains(name), RhinoReason.Missing, name));
}

file sealed class SnapshotInterpreter(IO<Instant> now, RhinoDoc doc, StateName name) : StoreInterpreter(now) {
    private const int HeaderLength = sizeof(int) + sizeof(long) + sizeof(byte);

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument;

    // --- [DOCUMENTS]

    protected override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => Addressed(collection, key).Map(client => Execution.Direct(Chunk(client)));

    protected override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, StorageReason.Unsupported, (Address: name, Precondition: when))
           from client in Addressed(collection, key)
           from schema in Fault.Unless(version.ForAll(static number => number >= 0), StorageReason.Invalid, (Address: name, Schema: version))
           let codec = content.Kind.Switch(json: static () => (byte)'J', msgPack: static () => (byte)'M', cbor: static () => (byte)'C')
           select Execution.Direct(
               from at in Now
               let bytes = Encoded(content.Bytes, version, at, codec)
               from edited in Snapshots.Edit(doc, name, new SnapshotEdit { Clients = [new(client) { Data = bytes }] })
               select content.Digest);

    protected override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, StorageReason.Unsupported, (Address: name, Precondition: when))
           from client in Addressed(collection, key)
           select Execution.Direct(Snapshots.OptionalData(doc, name, client).Bind(found => found.IsSome
               ? Snapshots.Edit(doc, name, new SnapshotEdit { Clients = [new(client) { Data = ReadOnlyMemory<byte>.Empty }] }).Map(static _ => true)
               : IO.pure(value: false)).OnMainThread);

    protected override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => ListDocumentValues(collection, page).Map(static plan => plan.Map(static rows => rows.Map(static row => row.Metadata).Strict()));

    protected override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => Client(collection).Map(client => Execution.Direct(page.Over(Seq((string)name), identity, StringComparison.OrdinalIgnoreCase).IsEmpty
            ? IO.pure(Seq<Stored<EncodedBytes>>())
            : Chunk(client).Map(static found => found.ToSeq())));

    // --- [CHUNKS]

    private Fin<Guid> Client(string collection) => parseGuid(collection).ToFin(Fault.Of(StorageReason.Invalid, (Address: name, Collection: collection)));

    private Fin<Guid> Addressed(string collection, string key)
        => (Client(collection), Fault.Unless(Snapshots.Table.Comparer.Equals(name, key), StorageReason.Invalid, (Address: name, Key: key)))
            .Apply(static (client, _) => client).As();

    private IO<Option<Stored<EncodedBytes>>> Chunk(Guid client)
        => Snapshots.OptionalData(doc, name, client).Bind(found => IO.lift(() => found.Traverse(bytes => Decoded(client, bytes)).As()));

    private Fin<Stored<EncodedBytes>> Decoded(Guid client, ReadOnlyMemory<byte> bytes)
        => from header in Fault.Unless(bytes.Length >= HeaderLength, StorageReason.Unreadable, (Address: name, Client: client, bytes.Length))
           let schema = BinaryPrimitives.ReadInt32LittleEndian(bytes.Span)
           let ticks = BinaryPrimitives.ReadInt64LittleEndian(bytes.Span[sizeof(int)..])
           let tag = bytes.Span[HeaderLength - 1]
           from codec in (tag switch {
               (byte)'J' or 0 => Some(CodecKind.Json),
               (byte)'M' or 1 => Some(CodecKind.MsgPack),
               (byte)'C' or 2 => Some(CodecKind.Cbor),
               _ => Option<CodecKind>.None,
           }).ToFin(Fault.Of(StorageReason.Unreadable, (Address: name, Client: client, Schema: schema, Ticks: ticks, Codec: tag)))
           from valid in Fault.Unless(schema >= -1 && ticks >= Instant.MinValue.ToUnixTimeTicks() && ticks <= Instant.MaxValue.ToUnixTimeTicks(),
               StorageReason.Unreadable, (Address: name, Client: client, Schema: schema, Ticks: ticks, Codec: tag))
           let content = bytes[HeaderLength..]
           select new EncodedBytes(codec, content).Stored(name, Instant.FromUnixTimeTicks(ticks), schema >= 0 ? Some(schema) : None);

    private static ReadOnlyMemory<byte> Encoded(ReadOnlyMemory<byte> content, Option<int> version, Instant at, byte codec) {
        byte[] bytes = GC.AllocateUninitializedArray<byte>(checked(HeaderLength + content.Length));
        BinaryPrimitives.WriteInt32LittleEndian(bytes, version.IfNone(-1));
        BinaryPrimitives.WriteInt64LittleEndian(bytes.AsSpan(sizeof(int)), at.ToUnixTimeTicks());
        bytes[HeaderLength - 1] = codec;
        content.Span.CopyTo(bytes.AsSpan(HeaderLength));
        return bytes;
    }
}
