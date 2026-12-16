using System.Buffers.Binary;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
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
    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => IO.lift(() => SnapshotName.Validated(Name)).Bind(name => Snapshots.Saved(doc, name, Clients)).Map(static _ => NamedWrite.Undoable);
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

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Map(static snapshot => new NamedEntry(Table, snapshot.Name, Conversions.Present(snapshot.Id))).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => IO.lift(() => (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name)).Apply(static (current, renamed) => (Current: current, Renamed: renamed)).As())
            .Bind(names => Ran(
                doc,
                () => Native.Sent(names.Renamed, renamed => Applied(doc, names.Current, rhino_snapshot_change_kind.rename, new rhino_snapshot_change_data { renamed = renamed })),
                held => (Present(held, names.Current), Fault.Unless(held.ForAll(stored => names.Renamed != stored), RhinoReason.Taken, names.Renamed))
                    .Apply((_, _) => Calls.Quoted($"_-Snapshots _Rename {names.Current} {names.Renamed} _Enter"))
                    .As()
                    .Flatten()))
            .Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name)
        => IO.lift(() => Filed(file, entry.Name).Map(snapshot => snapshot.Name = name)).Map(unit);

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
        => Ran(
            doc,
            () => Selected(clients, selected => Applied(doc, name, rhino_snapshot_change_kind.save, new rhino_snapshot_change_data { clients = selected })),
            held => Fault.Unless(clients.IsNone, RhinoReason.Unsupported, (name, Clients: clients)).Bind(_ => held.Exists(stored => name == stored)
                ? Calls.Quoted($"_-Snapshots _Save _Parameters=_All {name} _Yes _Enter")
                : Calls.Quoted($"_-Snapshots _Save _Parameters=_All {name} _Enter")));

    internal static IO<Unit> Restored(RhinoDoc doc, SnapshotName name, Option<Seq<Guid>> clients, bool animate = false, bool warnUnsaved = false)
        => Ran(
            doc,
            () => Selected(clients, selected => Applied(doc, name, rhino_snapshot_change_kind.restore, new rhino_snapshot_change_data {
                clients = selected with { animates = animate, warns_unsaved = warnUnsaved },
            })),
            held => from supported in Fault.Unless(clients.IsNone && !warnUnsaved, RhinoReason.Unsupported, (name, Clients: clients, WarnUnsaved: warnUnsaved))
                    from present in Present(held, name)
                    from script in Calls.Quoted($"_-Snapshots _Restore {name} _Enter _Enter")
                    select script);

    private static IO<Unit> Deleted(RhinoDoc doc, SnapshotName name)
        => Ran(
            doc,
            () => Applied(doc, name, rhino_snapshot_change_kind.delete, default),
            held => Present(held, name).Bind(_ => Calls.Quoted($"_-Snapshots _Delete {name} _Enter")));

    public static IO<Unit> Edit(TableSource source, SnapshotName name, SnapshotEdit edit)
        => (source, edit) switch {
            (File3dm file, SnapshotEdit.Texts texts) => ValidateTexts(texts.Values)
                >> IO.lift(() => NonEmpty(texts).Bind(_ => Filed(file, name)))
                .Bind(snapshot => UserText.Write(snapshot, texts.Replaces
                    ? UserText.Replacing(UserText.Of(snapshot.GetUserStrings()), Retained(texts.Values))
                    : texts.Values))
                .Uninterrupted,
            (RhinoDoc doc, SnapshotEdit.Texts texts) => ValidateTexts(texts.Values)
                .Bind(_ => iff(IO.lift(static () => Native.Available), IO.lift(() => Texted(doc, name, texts)), Scripted(doc, name, texts)).As())
                .OnMainThread,
            (File3dm file, SnapshotEdit.ClientEnabled client) =>
                IO.lift(() => Filed(file, name)).Bind(snapshot => Calls.Accepted(() => snapshot.EnableClient(client.Id, client.Enabled))),
            (File3dm file, SnapshotEdit.Order order) => IO.lift(() => Filed(file, name).Map(snapshot => snapshot.Order = order.Position)).Map(unit),
            (File3dm, SnapshotEdit.ClientPartialRestore or SnapshotEdit.ClientData) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(File3dm)))),
            (RhinoDoc doc, SnapshotEdit.ClientEnabled client) => ClientState(
                doc, name, client.Id, nameof(SnapshotEdit.ClientEnabled), static held => Some(held.Enabled),
                static (id, next) => new rhino_snapshot_client_state { client = id, states_enabled = true, enabled = next }, client.Enabled),
            (RhinoDoc doc, SnapshotEdit.ClientPartialRestore client) => ClientState(
                doc, name, client.Id, nameof(SnapshotEdit.ClientPartialRestore), static held => held.PartialRestore,
                static (id, next) => new rhino_snapshot_client_state { client = id, states_partial = true, partial = next }, client.PartialRestore),
            (RhinoDoc doc, SnapshotEdit.ClientData { Id: var id, Data: var data }) => IO.lift(() => Native.Pinned(data, bytes => Applied(
                doc, name, rhino_snapshot_change_kind.client_data,
                new rhino_snapshot_change_data { client_data = new rhino_snapshot_client_data { client = id, data = bytes, length = (nuint)data.Length } }))).OnMainThread,
            (RhinoDoc, SnapshotEdit.Order) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(RhinoDoc)))),
        };

    private static IO<Unit> ClientState(
        RhinoDoc doc, SnapshotName name, Guid id, string label, Func<SnapshotClient, Option<bool>> read, Func<Guid, bool, rhino_snapshot_client_state> state, bool value)
        => (from clients in IO.lift(() => Clients(doc, name))
            from current in IO.lift(() => Conversions.Required(clients.Find(row => row.Id == id), subject: id))
            from prior in IO.lift(() => Conversions.Required(read(current), subject: (label, id)))
            from changed in unless(prior == value, UndoRecords.Write(
                    doc, label, IO.pure(prior),
                    next => IO.lift(() => Applied(doc, name, rhino_snapshot_change_kind.client_state, new rhino_snapshot_change_data { client_state = state(id, next) })),
                    value)).As()
            select changed).Uninterrupted.OnMainThread;

    // --- [TEXT]

    private static IO<Unit> ValidateTexts(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> values)
        => IO.lift(() => Calls.Each(values.ToSeq(), static (row, index) => Fault.Unless(
            !string.IsNullOrEmpty(row.Key) && !row.Key.Contains('\0', StringComparison.Ordinal)
            && row.Value.ForAll(static value => !value.Contains('\0', StringComparison.Ordinal)), RhinoReason.Unqualified, row.Key, index))).Map(unit);

    private static Fin<Unit> NonEmpty(SnapshotEdit.Texts edit)
        => Fault.Unless(edit.Values.ToSeq().ForAll(static row => row.Value.ForAll(static value => value.Length > 0)), RhinoReason.Unsupported, edit);

    private static HashMap<EqStringOrdinalIgnoreCase, string, string> Retained(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> values)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(values.ToSeq().Choose(static row => row.Value.Map(value => (row.Key, value))));

    private static IO<Unit> Scripted(RhinoDoc doc, SnapshotName name, SnapshotEdit.Texts edit)
        => from supported in IO.lift(() => NonEmpty(edit))
           from open in IO.lift(() => Calls.Scripted(doc))
           from present in IO.lift(() => Present(Conversions.Rows(open.Snapshots.Names), name))
           from changes in edit.Replaces
               ? Stored(open, name).Map(held => UserText.Replacing(held, Retained(edit.Values)).ToSeq()
                   .Filter(row => held.Find(row.Key) != row.Value).Strict())
               : IO.pure(edit.Values.ToSeq())
           from scripts in IO.lift(changes.Traverse(row => row.Value.Match(
               Some: value => Calls.Quoted($"_-Snapshots _UserText {name} _Set {row.Key} {value} _Enter _Enter"),
               None: () => Calls.Quoted($"_-Snapshots _UserText {name} _Set {row.Key} _Enter _Enter _Enter"))).As())
           from written in when(!scripts.IsEmpty, Calls.Script(open, string.Join(' ', scripts))).As()
           select written;

    private static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> Stored(RhinoDoc doc, SnapshotName name)
        => (from folder in Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory()),
                static folder => IO.lift(() => folder.Delete(recursive: true)))
            from file in IO.lift(() => FilePath.From(Path.Join(folder.FullName, Path.GetRandomFileName())))
            let path = file.With(ModelFormat.Extension)
            let format = ModelFormat.Default with { RenderMeshes = false, PreviewImage = false, Bitmaps = false, History = false, PlugInData = true, Backups = None }
            from written in Exchange.Write(doc, new WriteTarget.Copy(path), format)
            from texts in Archives.Use(new ArchiveSource.Located(path) {
                Filter = Some((File3dm.TableTypeFilter.Settings | File3dm.TableTypeFilter.UserTable, File3dm.ObjectTypeFilter.None)),
            }, archive => IO.lift(() => Filed(archive.Model, name).Map(static snapshot => UserText.Of(snapshot.GetUserStrings()))))
            select texts).Bracket();

    private static Fin<Unit> Texted(RhinoDoc doc, SnapshotName name, SnapshotEdit.Texts edit) {
        Seq<(string Key, Option<string> Value)> texts = edit.Values.ToSeq();
        string contents = string.Concat(texts.Bind(static row => row.Key.Cons(row.Value.ToSeq())));
        return Native.Sent(contents, buffer => {
            (int Offset, Seq<rhino_text_pair> Pairs) packed = texts.Fold((Offset: 0, Pairs: Seq<rhino_text_pair>()), (held, row) => {
                int start = held.Offset + row.Key.Length;
                (int next, rhino_text value) = row.Value.Match(
                    Some: text => (start + text.Length, new rhino_text { units = buffer.units + (text.Length is 0 ? held.Offset : start), count = (nuint)text.Length }),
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
           from texts in Requested<rhino_text_pair, HashMap<EqStringOrdinalIgnoreCase, string, string>>(doc, name,
               new() { kind = rhino_snapshot_read_kind.texts }, static pairs => toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                   LanguageExt.Seq.createRange(pairs).Map(static pair => (Native.Text(pair.key), Native.Text(pair.value)))))
           select new SnapshotFacts(name, order, clients, texts, (width, height) => Thumbnail(doc, name, width, height));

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

    private static IO<Unit> Ran(RhinoDoc doc, Func<Fin<Unit>> native, Func<Seq<string>, Fin<string>> script)
        => iff(
                IO.lift(static () => Native.Available),
                IO.lift(native),
                IO.lift(() => script(Conversions.Rows(doc.Snapshots.Names))).Bind(text => Calls.Script(doc, text)))
            .As()
            .OnMainThread;

    private static Fin<Unit> Applied(RhinoDoc doc, SnapshotName name, rhino_snapshot_change_kind kind, rhino_snapshot_change_data data)
        => Native.Sent(name, title => Native.Value<byte>(name, _ => {
            rhino_snapshot_change change = new() { name = title, kind = kind, data = data };
            return DocumentNative.rhino_snapshot_change_apply(doc.RuntimeSerialNumber, &change);
        })).Map(static _ => unit);

    private static Fin<Unit> Selected(Option<Seq<Guid>> clients, Func<rhino_snapshot_restore, Fin<Unit>> apply) {
        Guid[] ids = [.. clients.IfNone([])];
        return Native.Pinned<Guid, Fin<Unit>>(ids, held => apply(new rhino_snapshot_restore {
            clients = held, count = (nuint)ids.Length, selected_clients = clients.IsSome,
        }));
    }

    private static Fin<File3dmNamedSnapshot> Filed(File3dm file, string name) => Optional(file.AllNamedSnapshots.FindName(name)).ToFin(Table.Missing(name));

    private static Fin<Unit> Present(Seq<string> names, SnapshotName name) => Fault.Unless(names.Exists(stored => name == stored), RhinoReason.Missing, name);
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
