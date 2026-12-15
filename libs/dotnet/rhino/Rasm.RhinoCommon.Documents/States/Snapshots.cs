using System.Buffers.Binary;
using System.Numerics;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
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

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum SnapshotRestoration {
    None = 0,
    Animate = 1,
    WarnUnsaved = 1 << 1,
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

public sealed record SnapshotClient(Guid Id, string Name, string Category, bool Enabled, Option<bool> PartialRestore);

[SmartEnum]
public sealed partial class SnapshotClientField {
    public static readonly SnapshotClientField Enabled = new(
        static client => Some(client.Enabled), static (client, value) => new rasm_rhino_snapshot_client_state { client = client, states_enabled = true, enabled = value });
    public static readonly SnapshotClientField PartialRestore = new(
        static client => client.PartialRestore, static (client, value) => new rasm_rhino_snapshot_client_state { client = client, states_partial = true, partial = value });

    public Func<SnapshotClient, Option<bool>> Read { get; }

    internal Func<Guid, bool, rasm_rhino_snapshot_client_state> State { get; }
}

public closed record SnapshotThumbnail {
    public sealed record Pixels(int Width, int Height, ReadOnlyMemory<uint> Argb) : SnapshotThumbnail;

    public sealed record Encoded(string Format, ReadOnlyMemory<byte> Bytes) : SnapshotThumbnail;
}

public sealed record SnapshotFacts(
    SnapshotName Name, int Order, Seq<SnapshotClient> Clients, HashMap<EqStringOrdinalIgnoreCase, string, string> Text, Func<int, int, IO<SnapshotThumbnail>> Thumbnail);

public closed record SnapshotEdit {
    public sealed record Text(SnapshotText Key, Option<SnapshotText> Value) : SnapshotEdit;

    public sealed record Texts(HashMap<EqStringOrdinalIgnoreCase, string, string> Values, bool Replaces = false) : SnapshotEdit;

    public sealed record Client(Guid Id, SnapshotClientField Field, bool Value) : SnapshotEdit;

    public sealed record ClientData(Guid Id, ReadOnlyMemory<byte> Data) : SnapshotEdit;

    public sealed record Order(int Position) : SnapshotEdit;
}

public sealed record SnapshotState(StateName Name, Option<Seq<Guid>> Clients = default) : NamedState(Snapshots.Table, Name) {
    protected internal override IO<NamedWrite> Save(RhinoDoc doc) => IO.lift(() => SnapshotName.Validated(Name)).Bind(name => Snapshots.Saved(doc, name, Clients)).Map(static _ => NamedWrite.Undoable);
}

public sealed record SnapshotRestore(StateName Name, Option<Seq<Guid>> Clients = default, SnapshotRestoration Options = SnapshotRestoration.None)
    : NamedRestore(Snapshots.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => IO.lift(() => SnapshotName.Validated(Name)).Bind(name => Snapshots.Restored(doc, name, Clients, Options)).Map(static _ => NamedWrite.Undoable);
}

public sealed record SnapshotAddress(TableSource Source, SnapshotName Name) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Source switch {
            RhinoDoc doc => IO.pure<StoreInterpreter>(new SnapshotInterpreter(now, doc, Name)),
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
            .Bind(names => Ran(
                doc,
                () => Native.Sent(names.Renamed, renamed => Applied(doc, names.Current, rasm_rhino_snapshot_change_kind.rename, new rasm_rhino_snapshot_change_data { renamed = renamed })),
                held => (Present(held, names.Current), Fault.Unless(held.ForAll(stored => names.Renamed != stored), RhinoReason.Taken, names.Renamed))
                    .Apply((_, _) => Products.Quoted($"_-Snapshots _Rename {names.Current} {names.Renamed} _Enter"))
                    .As()
                    .Flatten()))
            .Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name)
        => IO.lift(() => Filed(file, entry.Name).Map(snapshot => snapshot.Name = name)).Map(unit);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => IO.lift(() => SnapshotName.Validated(entry.Name)).Bind(name => Deleted(doc, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => IO.lift(() => Filed(file, entry.Name)).Bind(snapshot => Products.Accepted(() => file.AllNamedSnapshots.Delete(snapshot)));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => iff(
                IO.lift(static () => Native.Available),
                Native.Acquire(doc.RuntimeSerialNumber, (session, handle) => Holding(
                        session, new rasm_rhino_hold { kind = rasm_rhino_hold_kind.snapshot, data = new rasm_rhino_hold_data { document = doc.RuntimeSerialNumber } }, handle))
                    .Map(handle => new NamedWrite(Native.Call<byte>(doc.RuntimeSerialNumber, (session, _) => DocumentNative.rasm_rhino_hold_restore(session, handle)).Map(unit))),
                from name in IO.lift(static () => SnapshotName.Validated(Guid.NewGuid().ToString()))
                from saved in Saved(doc, name, None)
                select new NamedWrite(Restored(doc, name, None, SnapshotRestoration.None), Deleted(doc, name)))
            .As()
            .OnMainThread;

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>>(static (doc, path, names) => Whole(
            names,
            IO.lift(() => Products.Quoted($"_-Snapshots _Import {path.To()} _Enter")).Bind(script => Products.Script(doc, script)).Map(static _ => NamedWrite.Undoable).OnMainThread));

    // --- [CHANGES]

    internal static IO<Unit> Saved(RhinoDoc doc, SnapshotName name, Option<Seq<Guid>> clients)
        => Ran(
            doc,
            () => Selected(clients, selected => Applied(doc, name, rasm_rhino_snapshot_change_kind.save, new rasm_rhino_snapshot_change_data { clients = selected })),
            held => Fault.Unless(clients.IsNone, RhinoReason.Unsupported, (name, Clients: clients)).Bind(_ => held.Exists(stored => name == stored)
                ? Products.Quoted($"_-Snapshots _Save _Parameters=_All {name} _Yes _Enter")
                : Products.Quoted($"_-Snapshots _Save _Parameters=_All {name} _Enter")));

    internal static IO<Unit> Restored(RhinoDoc doc, SnapshotName name, Option<Seq<Guid>> clients, SnapshotRestoration options)
        => Ran(
            doc,
            () => Selected(clients, selected => Applied(doc, name, rasm_rhino_snapshot_change_kind.restore, new rasm_rhino_snapshot_change_data {
                clients = selected with { animates = options.HasFlag(SnapshotRestoration.Animate), warns_unsaved = options.HasFlag(SnapshotRestoration.WarnUnsaved) },
            })),
            held => from supported in Fault.Unless(clients.IsNone && !options.HasFlag(SnapshotRestoration.WarnUnsaved), RhinoReason.Unsupported, (name, Clients: clients, options))
                    from present in Present(held, name)
                    from script in Products.Quoted($"_-Snapshots _Restore {name} _Enter _Enter")
                    select script);

    private static IO<Unit> Deleted(RhinoDoc doc, SnapshotName name)
        => Ran(
            doc,
            () => Applied(doc, name, rasm_rhino_snapshot_change_kind.delete, default),
            held => Present(held, name).Bind(_ => Products.Quoted($"_-Snapshots _Delete {name} _Enter")));

    public static IO<Unit> Edit(TableSource source, SnapshotName name, SnapshotEdit edit)
        => source switch {
            RhinoDoc doc => Edited(doc, name, edit).OnMainThread,
            File3dm file => IO.lift(() => Filed(file, name)).Bind(snapshot => edit switch {
                SnapshotEdit.Text { Key: var key, Value: var value } => Products.Accepted(() =>
                    value.Map(held => snapshot.SetUserString(key, held)).IfNone(() => snapshot.DeleteUserString(key))),
                SnapshotEdit.Texts { Values: var values, Replaces: var replaces } => (when(replaces, IO.lift(snapshot.DeleteAllUserStrings)).As()
                    >> IO.lift(() => Products.Each(toSeq<(string Key, string Value)>(values), (pair, index) =>
                        Fault.Unless(snapshot.SetUserString(pair.Key, pair.Value), RhinoReason.Declined, pair.Key, index))).Map(unit)).As(),
                SnapshotEdit.Client { Id: var id, Field: var field, Value: var value } when field == SnapshotClientField.Enabled => Products.Accepted(() => snapshot.EnableClient(id, value)),
                SnapshotEdit.Client or SnapshotEdit.ClientData => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(File3dm)))),
                SnapshotEdit.Order { Position: var position } => IO.lift(() => snapshot.Order = position).Map(unit),
            }),
        };

    private static IO<Unit> Edited(RhinoDoc doc, SnapshotName name, SnapshotEdit edit)
        => edit switch {
            SnapshotEdit.Text { Key: var key, Value: var value } => Ran(
                doc,
                () => Texted(doc, name, [(key, value.Map(static held => (string)held).IfNone(""))], replaces: false),
                held => Present(held, name).Bind(_ => value
                    .Map(text => Products.Quoted($"_-Snapshots _UserText {name} _Set {key} {text} _Enter _Enter"))
                    .IfNone(() => Products.Quoted($"_-Snapshots _UserText {name} _Set {key} _Enter _Enter _Enter")))),
            SnapshotEdit.Texts { Values: var values, Replaces: var replaces } => iff(
                    IO.lift(static () => Native.Available),
                    IO.lift(() => Texted(doc, name, toSeq<(string Key, string Value)>(values), replaces)),
                    (IO.lift(() => Fault.Unless(!replaces, RhinoReason.Unsupported, edit)) >> toSeq<(string Key, string Value)>(values)
                        .MapM(pair => IO.lift(() => (SnapshotText.Validated(pair.Key), Conversions.Present(pair.Value).Traverse(SnapshotText.Validated).As())
                                .Apply(static (key, value) => new SnapshotEdit.Text(key, value)).As())
                            .Bind(text => Edited(doc, name, text)))
                        .Map(unit)).As())
                .As(),
            SnapshotEdit.Client { Id: var id, Field: var field, Value: var value } =>
                (from clients in IO.lift(() => Requested<rasm_rhino_snapshot_client, SnapshotClient>(doc, name, rasm_rhino_snapshot_read_kind.clients, Client))
                 from current in IO.lift(() => Conversions.Required(clients.Find(row => row.Id == id), subject: id))
                 from prior in IO.lift(() => Conversions.Required(field.Read(current), subject: (field, id)))
                 from changed in unless(prior == value, UndoRecords.Write(
                         doc, nameof(SnapshotEdit.Client), IO.pure(prior),
                         next => IO.lift(() => Applied(doc, name, rasm_rhino_snapshot_change_kind.client_state, new rasm_rhino_snapshot_change_data { client_state = field.State(id, next) })),
                         value))
                     .As()
                 select changed).Uninterruptible(),
            SnapshotEdit.ClientData { Id: var id, Data: var data } => IO.lift(() => Pinned(data.Span, bytes => Applied(
                doc, name, rasm_rhino_snapshot_change_kind.client_data,
                new rasm_rhino_snapshot_change_data { client_data = new rasm_rhino_snapshot_client_data { client = id, data = (byte*)bytes, length = (nuint)data.Length } }))),
            SnapshotEdit.Order => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Edit: edit, Source: typeof(RhinoDoc)))),
        };

    // --- [READS]

    public static IO<Seq<SnapshotFacts>> Read(TableSource source)
        => source switch {
            RhinoDoc doc => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static (name, order) => (Name: name, Order: order)).Strict())
                .Bind(rows => rows.MapM(row => IO.lift(() =>
                    from name in SnapshotName.Validated(row.Name)
                    from clients in Requested<rasm_rhino_snapshot_client, SnapshotClient>(doc, name, rasm_rhino_snapshot_read_kind.clients, Client)
                    from texts in Requested(doc, name, rasm_rhino_snapshot_read_kind.texts, static (rasm_rhino_text_pair pair) => (Key: Native.Text(pair.key), Value: Native.Text(pair.value)))
                    select new SnapshotFacts(name, row.Order, clients, toHashMap<EqStringOrdinalIgnoreCase, string, string>(texts), (width, height) => Thumbnail(doc, name, width, height)))))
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

    public static IO<ViewportInfo> Camera(RhinoDoc doc, SnapshotName name)
        => Products.Transfer(static () => new ViewportInfo(), camera => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rasm_rhino_snapshot_camera_read(doc.RuntimeSerialNumber, title, (void*)Interop.NativeNonConstPointer(camera)), camera)))
            .Map(_ => camera))
            .OnMainThread;

    public static IO<ReadOnlyMemory<byte>> Data(RhinoDoc doc, SnapshotName name, Guid client)
        => IO.lift(() => Requested(doc, name, rasm_rhino_snapshot_read_kind.client_data, static (byte held) => held, client))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes.ToArray())
            .OnMainThread;

    private static IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, SnapshotName name, int width, int height)
        => IO.lift(() => Requested(
                doc, name, rasm_rhino_snapshot_read_kind.thumbnail,
                static (rasm_rhino_pixels image) => (SnapshotThumbnail)new SnapshotThumbnail.Pixels(image.region.width, image.region.height, Enumerable.Range(0, image.region.height)
                    .SelectMany(row => new ReadOnlySpan<uint>(
                        (byte*)image.data + checked((nint)image.stride * (image.bottom_up ? image.region.height - 1 - row : row)), image.region.width).ToArray())
                    .ToArray()),
                width: width, height: height)
            .Bind(static images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(SnapshotThumbnail)))))
            .OnMainThread;

    // --- [ARMS]

    private static SnapshotClient Client(rasm_rhino_snapshot_client row) => new(row.id, Native.Text(row.name), Native.Text(row.category), row.enabled, Some(row.partial));

    private static IO<Unit> Ran(RhinoDoc doc, Func<Fin<Unit>> native, Func<Seq<string>, Fin<string>> script)
        => iff(
                IO.lift(static () => Native.Available),
                IO.lift(native),
                IO.lift(() => script(Conversions.Rows(doc.Snapshots.Names))).Bind(text => Products.Script(doc, text)))
            .As()
            .OnMainThread;

    private static Fin<Unit> Applied(RhinoDoc doc, SnapshotName name, rasm_rhino_snapshot_change_kind kind, rasm_rhino_snapshot_change_data data)
        => Native.Sent(name, title => Native.Value<byte>(name, _ => Changed(doc.RuntimeSerialNumber, new rasm_rhino_snapshot_change { name = title, kind = kind, data = data }))).Map(unit);

    private static Fin<Unit> Texted(RhinoDoc doc, SnapshotName name, Seq<(string Key, string Value)> texts, bool replaces)
        => Sent(texts, [], pairs => Pinned(pairs.AsSpan(), held => Applied(doc, name, rasm_rhino_snapshot_change_kind.texts, new rasm_rhino_snapshot_change_data {
            texts = new rasm_rhino_snapshot_texts { pairs = (rasm_rhino_text_pair*)held, count = (nuint)pairs.Length, replaces = replaces },
        })));

    private static Fin<Unit> Selected(Option<Seq<Guid>> clients, Func<rasm_rhino_snapshot_restore, Fin<Unit>> apply)
        => map(clients.IfNone([]).ToArray(), selected => Pinned(selected.AsSpan(), held => apply(new rasm_rhino_snapshot_restore {
            clients = (Guid*)held, count = (nuint)selected.Length, selected_clients = clients.IsSome,
        })));

    private static Fin<Seq<T>> Requested<TRow, T>(RhinoDoc doc, SnapshotName name, rasm_rhino_snapshot_read_kind kind, Func<TRow, T> read, Guid client = default, int width = 0, int height = 0)
        where TRow : unmanaged
        => Native.Sent(name, title => Native.Rows(name, read, rows => Requests(doc.RuntimeSerialNumber, new rasm_rhino_snapshot_request {
            name = title, client = client, width = width, height = height, kind = kind,
        }, *rows)));

    private static Fin<File3dmNamedSnapshot> Filed(File3dm file, string name) => Optional(file.AllNamedSnapshots.FindName(name)).ToFin(Table.Missing(name));

    private static Fin<Unit> Present(Seq<string> names, SnapshotName name) => Fault.Unless(names.Exists(stored => name == stored), RhinoReason.Missing, name);

    private static T Sent<T>(Seq<(string Key, string Value)> texts, Seq<rasm_rhino_text_pair> sent, Func<rasm_rhino_text_pair[], T> call)
        => texts.Head.Match(
            Some: text => Native.Sent(text.Key, key => Native.Sent(text.Value, value => Sent(texts.Tail, sent.Add(new rasm_rhino_text_pair { key = key, value = value }), call))),
            None: () => call(sent.ToArray()));

    private static T Pinned<TItem, T>(ReadOnlySpan<TItem> items, Func<nint, T> call) where TItem : unmanaged {
        fixed (TItem* held = items) {
            return call((nint)held);
        }
    }

    private static rasm_rhino_status Changed(uint document, rasm_rhino_snapshot_change change) => DocumentNative.rasm_rhino_snapshot_change_apply(document, &change);

    private static rasm_rhino_status Requests(uint document, rasm_rhino_snapshot_request request, rasm_rhino_rows rows) => DocumentNative.rasm_rhino_snapshot_read(document, &request, rows);

    private static rasm_rhino_status Holding(rasm_rhino_session* session, rasm_rhino_hold hold, rasm_rhino_handle* handle) => DocumentNative.rasm_rhino_hold_add(session, &hold, handle);
}

internal sealed class SnapshotInterpreter(IO<Instant> now, RhinoDoc doc, SnapshotName name) : StoreInterpreter(now) {
    private const int HeaderLength = sizeof(int) + sizeof(long) + sizeof(byte);

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key, Option<int> maxVersion)
        => Addressed(collection, key).Map(client => Chunk(client).Map(found => found.Map(chunk => chunk.Schema.Filter(schema => maxVersion.Exists(max => schema > max)).Match(
                Some: Stored<EncodedBytes> (version) => new Stored<EncodedBytes>.Newer(key, version, chunk.Content, chunk.Revision, chunk.At, chunk.Content.Bytes.Length),
                None: () => new Stored<EncodedBytes>.Current(key, chunk.Content, chunk.Revision, chunk.At, chunk.Content.Bytes.Length, chunk.Schema))))
            .Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => when.Match(
            Some: held => Unsupported<Revision>((Address: name, Precondition: held)),
            None: () => from client in Addressed(collection, key)
                        from codec in DictionaryCodec.Encodings.Map(static (encoding, index) => (encoding.Name, Index: index))
                            .Find(encoding => encoding.Name == content.GetType().Name)
                            .Map(static encoding => (byte)encoding.Index)
                            .ToFin(Fault.Of(DataReason.Unsupported, (Address: name, Content: content.GetType())))
                        from revision in Revision.From(ContentDigest.Compute(DigestKind.XxHash128, content.Bytes.Span).Hex)
                        select (from at in Now
                                from edited in Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client, Header(version, at, codec, content.Bytes)))
                                select revision).Map(static written => IO.pure(written)));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => parseGuid(collection).ToFin(Fault.Of(DataReason.Invalid, (Address: name, Collection: collection))).Map(client =>
            (from facts in Snapshots.Read(doc)
             from listed in iff(
                     facts.Exists(fact => fact.Name == name && fact.Clients.Exists(held => held.Id == client))
                         && prefix.ForAll(start => ((string)name).StartsWith(start, StringComparison.Ordinal))
                         && limit.ForAll(static count => count > 0),
                     Chunk(client),
                     IO.pure(Option<(EncodedBytes Content, Option<int> Schema, Instant At, Revision Revision)>.None))
                 .As()
             select listed.Map(chunk => (Stored<Unit>)new Stored<Unit>.Current(name, unit, chunk.Revision, chunk.At, chunk.Content.Bytes.Length, chunk.Schema)).ToSeq())
            .Map(static rows => IO.pure(rows)));

    // --- [CHUNKS]

    private Fin<Guid> Addressed(string collection, string key)
        => (parseGuid(collection).ToFin(Fault.Of(DataReason.Invalid, (Address: name, Collection: collection))), Fault.Unless(name == key, DataReason.Invalid, (Address: name, Key: key)))
            .Apply(static (client, _) => client)
            .As();

    private IO<Option<(EncodedBytes Content, Option<int> Schema, Instant At, Revision Revision)>> Chunk(Guid client)
        => (Snapshots.Data(doc, name, client).Map(Some) | @catch(
                static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing || reason == RhinoReason.Declined),
                static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
            .As()
            .Bind(found => IO.lift(() => found.Filter(static bytes => !bytes.IsEmpty).Traverse(bytes =>
                from header in Fault.Unless(bytes.Length >= HeaderLength, DataReason.Unreadable, (Address: name, Client: client, bytes.Length))
                let schema = BinaryPrimitives.ReadInt32LittleEndian(bytes.Span)
                let content = bytes[HeaderLength..]
                from encoded in DictionaryCodec.Encodings.At(bytes.Span[HeaderLength - 1]).ToFin(Fault.Of(DataReason.Unreadable, (Address: name, Client: client, Codec: bytes.Span[HeaderLength - 1])))
                from revision in Revision.From(ContentDigest.Compute(DigestKind.XxHash128, content.Span).Hex)
                select (encoded.Content(content), Conversions.Present(schema >= 0, schema), Instant.FromUnixTimeTicks(BinaryPrimitives.ReadInt64LittleEndian(bytes.Span[sizeof(int)..])), revision)).As()));

    private static ReadOnlyMemory<byte> Header(Option<int> version, Instant at, byte codec, ReadOnlyMemory<byte> content)
        => (byte[])[.. LittleEndian(version.IfNone(-1)), .. LittleEndian(at.ToUnixTimeTicks()), codec, .. content.Span];

    private static byte[] LittleEndian<T>(T value) where T : IBinaryInteger<T> => map(new byte[value.GetByteCount()], bytes => ignore(value.WriteLittleEndian(bytes)).Return(bytes));
}
