using System.Buffers.Binary;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

[ValidationError<Fault<RhinoReason>>]
[ValueObject<string>(EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class SnapshotName {
    [MethodShape]
    public static Fin<SnapshotName> Validated(string value) => TryCreate(value, out SnapshotName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal) ? null : Fault.Of(RhinoReason.Unqualified, value);
}

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, Option<bool> PartialRestore);

public closed record SnapshotThumbnail {
    public sealed record Pixels(int Width, int Height, ReadOnlyMemory<uint> Argb) : SnapshotThumbnail;

    public sealed record Encoded(string Format, ReadOnlyMemory<byte> Bytes) : SnapshotThumbnail;
}

public sealed record SnapshotFacts(
    SnapshotName Name, int Order, Seq<SnapshotClient> Clients, HashMap<EqStringOrdinalIgnoreCase, string, string> Text, Func<int, int, IO<SnapshotThumbnail>> Thumbnail);

public closed record SnapshotEdit {
    public sealed record Texts(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Values, bool Replaces = false) : SnapshotEdit;

    public sealed record ClientEnabled(Guid Id, bool Enabled) : SnapshotEdit;

    public sealed record ClientPartialRestore(Guid Id, bool PartialRestore) : SnapshotEdit;

    public sealed record ClientData(Guid Id, ReadOnlyMemory<byte> Data) : SnapshotEdit;

    public sealed record Order(int Position) : SnapshotEdit;
}

public sealed record SnapshotState(StateName Name, Option<Seq<Guid>> Clients = default) : NamedState(Snapshots.Table, Name) {
    protected internal override IO<NamedWrite> Save(RhinoDoc doc) => IO.lift(() => SnapshotName.Validated(Name)).Bind(name => Snapshots.Saved(doc, name, Clients)).Map(static _ => NamedWrite.Undoable);
}

public sealed record SnapshotRestore(StateName Name, Option<Seq<Guid>> Clients = default) : NamedRestore(Snapshots.Table, Name) {
    public bool Animate { get; init; }

    public bool WarnUnsaved { get; init; }

    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => IO.lift(() => SnapshotName.Validated(Name)).Bind(name => Snapshots.Restored(doc, name, Clients, Animate, WarnUnsaved)).Map(static _ => NamedWrite.Undoable);
}

public sealed record SnapshotAddress(TableSource Source, SnapshotName Name) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Source switch {
            RhinoDoc doc => IO.lift(StoreInterpreter () => new SnapshotInterpreter(now, doc, Name)),
            File3dm => IO.fail<StoreInterpreter>(Fault.Of(DataReason.Unsupported, (Address: this, Source: typeof(File3dm)))),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed unsafe class Snapshots : NamedTable {

    // --- [ROWS]

    private Snapshots() : base(StringComparer.OrdinalIgnoreCase) { }

    public static Snapshots Table { get; } = new();

    protected internal override bool Batches => Native.Available;

    protected internal override bool ImportBatches => false;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Map(static snapshot => new NamedEntry(Table, snapshot.Name, Conversions.Present(snapshot.Id))).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => IO.lift(() => (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name)).Apply(static (current, renamed) => (Current: current, Renamed: renamed)).As())
            .Bind(names => Present(doc, names.Current) >> Calls.Accepted(() => doc.Snapshots.Rename(names.Current, names.Renamed)))
            .Map(static _ => NamedWrite.Undoable)
            .OnMainThread;

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => IO.lift(() => Filed(file, entry.Name).Map(snapshot => snapshot.Name = name)).Map(unit);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => IO.lift(() => SnapshotName.Validated(entry.Name)).Bind(name => Deleted(doc, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => IO.lift(() => Filed(file, entry.Name)).Bind(snapshot => Calls.Accepted(() => file.AllNamedSnapshots.Delete(snapshot)));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => iff(
                IO.lift(static () => Native.Available),
                Native.Acquire(doc.RuntimeSerialNumber, (session, handle) => {
                    rhino_hold hold = new() { kind = rhino_hold_kind.snapshot, data = new rhino_hold_data { document = doc.RuntimeSerialNumber } };
                    return DocumentNative.rhino_hold_add(session, &hold, handle);
                })
                    .Map(handle => new NamedWrite(Native.Call<byte>(doc.RuntimeSerialNumber, (session, _) => DocumentNative.rhino_hold_restore(session, handle)).Map(unit))),
                from name in IO.lift(static () => SnapshotName.Validated(Guid.NewGuid().ToString()))
                from saved in Saved(doc, name, None)
                select new NamedWrite(Restored(doc, name, None), Deleted(doc, name)))
            .As()
            .OnMainThread;

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>>(static (doc, path, names) => Whole(
            names,
            IO.lift(() => Calls.Quoted($"_-Snapshots _Import {path.To()} _Enter")).Bind(script => Calls.Script(doc, script)).Map(static _ => NamedWrite.Undoable).OnMainThread));

    // --- [CHANGES]

    internal static IO<Unit> Saved(RhinoDoc doc, SnapshotName name, Option<Seq<Guid>> clients)
        => Calls.Accepted(() => clients.Match(
            Some: selected => doc.Snapshots.Save(name, selected),
            None: () => doc.Snapshots.Save(name))).OnMainThread;

    internal static IO<Unit> Restored(RhinoDoc doc, SnapshotName name, Option<Seq<Guid>> clients, bool animate = false, bool warnUnsaved = false)
        => (Present(doc, name) >> Calls.Accepted(() => clients.Match(
            Some: selected => doc.Snapshots.Restore(name, selected, skipAnimation: !animate, skipUnsavedModelWarning: !warnUnsaved),
            None: () => doc.Snapshots.Restore(name, skipAnimation: !animate, skipUnsavedModelWarning: !warnUnsaved)))).OnMainThread;

    private static IO<Unit> Deleted(RhinoDoc doc, SnapshotName name)
        => (Present(doc, name) >> Calls.Accepted(() => doc.Snapshots.Delete(name))).OnMainThread;

    public static IO<Unit> Edit(TableSource source, SnapshotName name, SnapshotEdit edit)
        => (source, edit) switch {
            (File3dm file, SnapshotEdit.Texts texts) => ValidateTexts(texts.Values)
                >> IO.lift(() => Filed(file, name))
                .Bind(snapshot => UserText.Write(snapshot, texts.Replaces
                    ? UserText.Replacing(UserText.Of(snapshot.GetUserStrings()), Retained(texts.Values))
                    : texts.Values))
                .Uninterrupted,
            (RhinoDoc doc, SnapshotEdit.Texts texts) => ValidateTexts(texts.Values)
                .Bind(_ => iff(IO.lift(static () => Native.Available), IO.lift(() => Texted(doc, name, texts)), Written(doc, name, texts)).As())
                .OnMainThread,
            (File3dm file, SnapshotEdit.ClientEnabled client) =>
                IO.lift(() => Filed(file, name)).Bind(snapshot => Calls.Accepted(() => snapshot.EnableClient(client.Id, client.Enabled))),
            (File3dm file, SnapshotEdit.Order order) => IO.lift(() => Filed(file, name).Map(snapshot => snapshot.Order = order.Position)).Map(unit),
            (File3dm, SnapshotEdit.ClientPartialRestore or SnapshotEdit.ClientData) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(File3dm)))),
            (RhinoDoc doc, SnapshotEdit.ClientEnabled client) => ClientState(
                doc, nameof(SnapshotEdit.ClientEnabled), Present(doc, name) >> IO.lift(() =>
                    Fault.Unless(doc.Snapshots.GetClientIds(name).Contains(client.Id), RhinoReason.Missing, client.Id)
                        .Map(_ => doc.Snapshots.IsClientEnabled(name, client.Id))),
                next => Calls.Accepted(() => doc.Snapshots.EnableClient(name, client.Id, next)), client.Enabled),
            (RhinoDoc doc, SnapshotEdit.ClientPartialRestore client) => ClientState(
                doc, nameof(SnapshotEdit.ClientPartialRestore), IO.lift(() => Clients(doc, name).Bind(clients =>
                    Conversions.Required(clients.Find(row => row.Id == client.Id).Bind(static row => row.PartialRestore), subject: client.Id))),
                next => IO.lift(() => Applied(doc, name, rhino_snapshot_change_kind.client_partial_restore, new rhino_snapshot_change_data {
                    client_partial_restore = new rhino_snapshot_client_partial_restore { client = client.Id, partial = next },
                })), client.PartialRestore),
            (RhinoDoc doc, SnapshotEdit.ClientData { Id: var id, Data: var data }) => IO.lift(() => Native.Pinned(data, bytes => Applied(
                doc, name, rhino_snapshot_change_kind.client_data,
                new rhino_snapshot_change_data { client_data = new rhino_snapshot_client_data { client = id, data = bytes, length = (nuint)data.Length } }))).OnMainThread,
            (RhinoDoc, SnapshotEdit.Order) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(RhinoDoc)))),
        };

    private static IO<Unit> ClientState(RhinoDoc doc, string label, IO<bool> read, Func<bool, IO<Unit>> write, bool value)
        => read.Bind(prior => unless(prior == value, UndoRecords.Write(doc, label, IO.pure(prior), write, value)).As()).Uninterrupted.OnMainThread;

    // --- [TEXT]

    private static IO<Unit> ValidateTexts(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> values)
        => IO.lift(() => Calls.Each(values.ToSeq(), static (row, index) => Fault.Unless(
            !string.IsNullOrEmpty(row.Key) && !row.Key.Contains('\0', StringComparison.Ordinal)
            && row.Value.ForAll(static value => value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal)), RhinoReason.Unqualified, row.Key, index))).Map(unit);

    private static HashMap<EqStringOrdinalIgnoreCase, string, string> Retained(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> values)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(values.ToSeq().Choose(static row => row.Value.Map(value => (row.Key, value))));

    private static IO<Unit> Written(RhinoDoc doc, SnapshotName name, SnapshotEdit.Texts edit)
        => (from present in Present(doc, name)
            from held in IO.lift(() => UserText.Of(doc.Snapshots.GetUserStrings(name)))
            let edits = edit.Replaces ? UserText.Replacing(held, Retained(edit.Values)) : edit.Values
            from written in edits.ToSeq().Filter(row => held.Find(row.Key) != row.Value).Traverse(row => Calls.Accepted(() => row.Value.Match(
                Some: value => doc.Snapshots.SetUserString(name, row.Key, value),
                None: () => doc.Snapshots.DeleteUserString(name, row.Key)))).As()
            select unit).Uninterrupted;

    private static Fin<Unit> Texted(RhinoDoc doc, SnapshotName name, SnapshotEdit.Texts edit) {
        Seq<(string Key, Option<string> Value)> texts = edit.Values.ToSeq();
        string contents = string.Concat(texts.Bind(static row => row.Key.Cons(row.Value.ToSeq())));
        return Native.Sent(contents, buffer => {
            (int Offset, Seq<rhino_text_pair> Pairs) packed = texts.Fold((Offset: 0, Pairs: Seq<rhino_text_pair>()), (held, row) => {
                int start = held.Offset + row.Key.Length;
                (int next, rhino_text value) = row.Value.Match(
                    Some: text => (start + text.Length, new rhino_text { units = buffer.units + start, count = (nuint)text.Length }),
                    None: () => (start, default(rhino_text)));
                return (next, held.Pairs.Add(new rhino_text_pair {
                    key = new rhino_text { units = buffer.units + held.Offset, count = (nuint)row.Key.Length },
                    value = value,
                }));
            });
            rhino_text_pair[] rows = [.. packed.Pairs];
            return Native.Pinned<rhino_text_pair, Fin<Unit>>(rows, pairs => Applied(doc, name,
                rhino_snapshot_change_kind.texts, new rhino_snapshot_change_data {
                    texts = new rhino_snapshot_texts { pairs = pairs, count = (nuint)rows.Length, replaces = edit.Replaces },
                }));
        });
    }

    // --- [READS]

    public static IO<Seq<SnapshotFacts>> Read(TableSource source)
        => source switch {
            RhinoDoc doc => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static (name, order) => (Name: name, Order: order)).Strict())
                .Bind(rows => rows.MapM(row => IO.lift(() => Facts(doc, row.Name, row.Order))))
                .OnMainThread,
            File3dm file => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Traverse(static snapshot => SnapshotName.Validated(snapshot.Name).Map(name => new SnapshotFacts(
                    name,
                    snapshot.Order,
                    Conversions.Rows(snapshot.GetClients()).Map(static client => new SnapshotClient(client.Id, client.Name, client.Category, client.IsEnabled, None)).Strict(),
                    UserText.Of(snapshot.GetUserStrings()),
                    (_, _) => IO.lift(() => Conversions.Required(snapshot.GetThumbnail(out string format))
                        .Map(SnapshotThumbnail (bytes) => new SnapshotThumbnail.Encoded(format, bytes))))))
                .As()),
        };

    private static Fin<SnapshotFacts> Facts(RhinoDoc doc, string raw, int order)
        => from name in SnapshotName.Validated(raw)
           from clients in Clients(doc, name)
           select new SnapshotFacts(name, order, clients, UserText.Of(doc.Snapshots.GetUserStrings(name)), (width, height) => Thumbnail(doc, name, width, height));

    public static IO<ViewportInfo> Camera(RhinoDoc doc, SnapshotName name)
        => Scopes.Transfer(static () => new ViewportInfo(), camera => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rhino_snapshot_camera_read(doc.RuntimeSerialNumber, title, (void*)Interop.NativeNonConstPointer(camera)), camera)))
            .Map(_ => camera))
            .OnMainThread;

    public static IO<ReadOnlyMemory<byte>> Data(RhinoDoc doc, SnapshotName name, Guid client)
        => IO.lift(() => Requested<byte, ReadOnlyMemory<byte>>(doc, name, new() {
            kind = rhino_snapshot_read_kind.client_data, client = client,
        }, static bytes => bytes.ToArray())).OnMainThread;

    private static Fin<Seq<SnapshotClient>> Clients(RhinoDoc doc, SnapshotName name)
        => Requested<rhino_snapshot_client, Seq<SnapshotClient>>(doc, name, new() { kind = rhino_snapshot_read_kind.clients },
            static rows => LanguageExt.Seq.createRange(rows).Map(static row =>
                new SnapshotClient(row.id, Native.Text(row.name), Native.Text(row.category), row.enabled, Some(row.partial))).Strict());

    private static IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, SnapshotName name, int width, int height)
        => IO.lift(() => Requested<rhino_pixels, Fin<SnapshotThumbnail>>(doc, name, new() {
            kind = rhino_snapshot_read_kind.thumbnail, width = width, height = height,
        }, images => images is [var image, ..] ? Copied(image) : Fault.Of(RhinoReason.Missing, name)).Flatten()).OnMainThread;

    private static SnapshotThumbnail.Pixels Copied(rhino_pixels image) {
        int columns = image.region.Width;
        int lines = image.region.Height;
        uint[] pixels = GC.AllocateUninitializedArray<uint>(checked(columns * lines));
        for (int row = 0; row < lines; row++)
            new ReadOnlySpan<uint>((byte*)image.data + checked((nint)image.stride * (image.bottom_up ? lines - 1 - row : row)), columns)
                .CopyTo(pixels.AsSpan(row * columns, columns));
        return new SnapshotThumbnail.Pixels(columns, lines, pixels);
    }

    private static Fin<T> Requested<TRow, T>(RhinoDoc doc, SnapshotName name, rhino_snapshot_request request, Func<ReadOnlySpan<TRow>, T> read)
        where TRow : unmanaged
        => Native.Sent(name, title => Native.Read<byte, TRow, T>(name, read, (_, rows) => {
            rhino_snapshot_request query = request with { name = title };
            return DocumentNative.rhino_snapshot_read(doc.RuntimeSerialNumber, &query, rows);
        }).Map(static result => result.Rows));

    // --- [ARMS]

    private static Fin<Unit> Applied(RhinoDoc doc, SnapshotName name, rhino_snapshot_change_kind kind, rhino_snapshot_change_data data)
        => Native.Sent(name, title => Native.Value<byte>(name, _ => {
            rhino_snapshot_change change = new() { name = title, kind = kind, data = data };
            return DocumentNative.rhino_snapshot_change_apply(doc.RuntimeSerialNumber, &change);
        })).Map(static _ => unit);

    private static Fin<File3dmNamedSnapshot> Filed(File3dm file, string name) => Optional(file.AllNamedSnapshots.FindName(name)).ToFin(Table.Missing(name));

    private static IO<Unit> Present(RhinoDoc doc, SnapshotName name) => IO.lift(() => Fault.Unless(doc.Snapshots.Contains(name), RhinoReason.Missing, name));
}

file sealed class SnapshotInterpreter(IO<Instant> now, RhinoDoc doc, SnapshotName name) : StoreInterpreter(now) {
    private const int HeaderLength = sizeof(int) + sizeof(long) + sizeof(byte);

    // --- [DOCUMENTS]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents;

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Addressed(collection, key).Map(client => Chunk(client).Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, DataReason.Unsupported, (Address: name, Precondition: when))
           from client in Addressed(collection, key)
           from schema in Fault.Unless(version.ForAll(static number => number >= 0), DataReason.Invalid, (Address: name, Schema: version))
           let codec = CodecKind.Items.Index().First(row => row.Item == content.Kind).Index
           select (from at in Now
                   let bytes = Encoded(content.Bytes, version, at, checked((byte)codec))
                   from edited in Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client, bytes))
                   select IO.pure(Digest(content.Bytes.Span)));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Client(collection).Map(client => (page.Over(Seq((string)name), identity).IsEmpty
                ? IO.pure(Option<Stored<EncodedBytes>>.None)
                : Chunk(client))
            .Map(static listed => IO.pure(listed.Map(static chunk =>
                new Stored<Unit>(chunk.Key, unit, chunk.Revision, chunk.UpdatedAt, chunk.ByteCount, chunk.SchemaVersion)).ToSeq())));

    // --- [CHUNKS]

    private static Revision Digest(ReadOnlySpan<byte> bytes) => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes));

    private Fin<Guid> Client(string collection) => parseGuid(collection).ToFin(Fault.Of(DataReason.Invalid, (Address: name, Collection: collection)));

    private Fin<Guid> Addressed(string collection, string key)
        => (Client(collection), Fault.Unless(name == key, DataReason.Invalid, (Address: name, Key: key))).Apply(static (client, _) => client).As();

    private IO<Option<Stored<EncodedBytes>>> Chunk(Guid client)
        => (Snapshots.Data(doc, name, client).Map(Some) | @catch(
                static error => error.Only(RhinoReason.Missing, RhinoReason.Declined),
                static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
            .Bind(found => IO.lift(() => found.Filter(static bytes => !bytes.IsEmpty).Traverse(bytes => Decoded(client, bytes)).As()));

    private Fin<Stored<EncodedBytes>> Decoded(Guid client, ReadOnlyMemory<byte> bytes)
        => from header in Fault.Unless(bytes.Length >= HeaderLength, DataReason.Unreadable, (Address: name, Client: client, bytes.Length))
           let schema = BinaryPrimitives.ReadInt32LittleEndian(bytes.Span)
           let ticks = BinaryPrimitives.ReadInt64LittleEndian(bytes.Span[sizeof(int)..])
           let codec = bytes.Span[HeaderLength - 1]
           from valid in Fault.Unless(schema >= -1 && ticks >= Instant.MinValue.ToUnixTimeTicks() && ticks <= Instant.MaxValue.ToUnixTimeTicks() && codec < CodecKind.Items.Count,
               DataReason.Unreadable, (Address: name, Client: client, Schema: schema, Ticks: ticks, Codec: codec))
           let content = bytes[HeaderLength..]
           select new Stored<EncodedBytes>(name, new EncodedBytes(CodecKind.Items[codec], content),
               Digest(content.Span), Instant.FromUnixTimeTicks(ticks), content.Length, Conversions.Present(schema));

    private static ReadOnlyMemory<byte> Encoded(ReadOnlyMemory<byte> content, Option<int> version, Instant at, byte codec) {
        byte[] bytes = GC.AllocateUninitializedArray<byte>(checked(HeaderLength + content.Length));
        BinaryPrimitives.WriteInt32LittleEndian(bytes, version.IfNone(-1));
        BinaryPrimitives.WriteInt64LittleEndian(bytes.AsSpan(sizeof(int)), at.ToUnixTimeTicks());
        bytes[HeaderLength - 1] = codec;
        content.Span.CopyTo(bytes.AsSpan(HeaderLength));
        return bytes;
    }
}
