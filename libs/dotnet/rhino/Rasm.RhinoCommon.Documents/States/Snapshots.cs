using System.Buffers;
using System.Buffers.Binary;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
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

    public static Fin<SnapshotName> From(StateName name) => Validated(name);

    public StateName ToStateName() => StateName.Create(this);

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = Snapshots.IsValidName(value) ? null : Fault.Of(RhinoReason.Unqualified, value);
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

    private static readonly SearchValues<char> s_leadingBrackets = SearchValues.Create("()[]{}");
    private static readonly SearchValues<char> s_forbidden = SearchValues.Create(";:*?<>|/\\\"");

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint ViewNonConstPointer(ViewInfo view);

    // --- [ROWS]

    private Snapshots() : base(StringComparer.OrdinalIgnoreCase) { }

    public static Snapshots Table { get; } = new();

    protected internal override bool Batches => true;

    protected internal override bool ImportBatches => false;

    internal static bool IsValidName(string value)
        => value.Length > 0
            && !char.IsWhiteSpace(value[0])
            && !char.IsWhiteSpace(value[^1])
            && !s_leadingBrackets.Contains(value[0])
            && !value.AsSpan().ContainsAny(s_forbidden)
            && !value.Any(char.IsControl);

    protected internal override Fin<Unit> Accepted(StateName entry) => Fault.Unless(IsValidName(entry), RhinoReason.Unqualified, (string)entry);

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => IO.lift(() => Conversions.Rows(file.AllNamedSnapshots).Map(static snapshot => new NamedEntry(Table, snapshot.Name, Conversions.Present(snapshot.Id))).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => IO.lift(() => (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name)).Apply(static (current, renamed) => (Current: current, Renamed: renamed)).As())
            .Bind(names => Present(doc, names.Current) >> Calls.Accepted(() => doc.Snapshots.Rename(names.Current, names.Renamed)
                || (Table.Comparer.Equals(names.Current, names.Renamed)
                    ? Conversions.Rows(doc.Snapshots.Names).Exists(held => StringComparer.Ordinal.Equals(held, (string)names.Renamed))
                    : doc.Snapshots.Contains(names.Renamed) && !doc.Snapshots.Contains(names.Current))))
            .Map(static _ => NamedWrite.Undoable)
            .OnMainThread;

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => IO.lift(() => Filed(file, entry.Name).Map(snapshot => snapshot.Name = name)).Map(unit);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => IO.lift(() => SnapshotName.Validated(entry.Name)).Bind(name => Deleted(doc, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => IO.lift(() => Filed(file, entry.Name)).Bind(snapshot => Calls.Accepted(() => file.AllNamedSnapshots.Delete(snapshot)));

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc, HoldScope scope)
        => IO.lift(static () => Native.Available).Bind(native => native
                ? IO.lift(() => Session.Native.Bind(session => {
                    uint serial = doc.RuntimeSerialNumber;
                    return session.Invoke<rhino_handle>(serial, (host, handle) => {
                        rhino_hold hold = new() { kind = rhino_hold_kind.snapshot, data = new rhino_hold_data { document = serial } };
                        rhino_status status = DocumentNative.rhino_hold_add(host, &hold, handle);
                        if (handle->pool is not 0 && status is not rhino_status.done) _ = DocumentNative.rhino_release(host, *handle);
                        return status;
                    }).Map(handle => {
                        Atom<int> releases = Atom(0);
                        IO<Unit> release = IO.lift(() => releases.Swap(static count => count < 2 ? count + 1 : count) is 1
                                ? session.Invoke<byte>(serial, (host, _) => DocumentNative.rhino_release(host, handle)).Map(static _ => unit)
                                    .BindFail(static error => error.Only(RhinoReason.Missing) ? Fin.Succ(unit) : error)
                                : Fin.Succ(unit))
                            .OnMainThread.Uninterrupted;
                        IO<Unit> revert = IO.lift(() => releases.Value is 0
                                ? session.Invoke<byte>(serial, (host, _) => DocumentNative.rhino_hold_restore(host, handle)).Map(static _ => unit)
                                : Fault.Of(RhinoReason.Missing, serial))
                            .OnMainThread;
                        return new DocumentHold(revert, release);
                    });
                }))
                : from layers in LayerStates.Table.Hold(doc, scope)
                  from objects in NamedPositions.Table.Hold(doc, scope)
                      | @catch(error => Calls.Each(Seq(layers.Revert, layers.Release)).Map(unit).Uninterrupted
                          .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<DocumentHold>(error))
                  select layers.Combine(objects))
            .OnMainThread;

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => Hold(doc, new HoldScope(viewport.Map(static id => Seq(id)))).Map(static hold => new NamedWrite(hold.Revert, hold.Release));

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>>(static (doc, path, names) => Whole(
            names,
            (from allowed in IO.lift(() => Fault.Unless(
                    !doc.IsHeadless && (!Command.InCommand() || Command.InScriptRunnerCommand()),
                    RhinoReason.Unsupported, (doc.IsHeadless, InCommand: Command.InCommand())))
             from script in IO.lift(() => Calls.Quoted($"_-Snapshots _Import {path.To()} _Enter"))
             from ran in Calls.Script(doc, script)
             select NamedWrite.Undoable).OnMainThread));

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

    public static IO<Unit> Edit(TableSource source, StateName name, SnapshotEdit edit)
        => IO.lift(() => SnapshotName.From(name)).Bind(valid => Edit(source, valid, edit));

    public static IO<Unit> Edit(TableSource source, SnapshotName name, SnapshotEdit edit)
        => (source, edit) switch {
            (File3dm file, SnapshotEdit.Texts texts) => ValidateTexts(texts.Values)
                >> IO.lift(() => Filed(file, name))
                .Bind(snapshot => UserText.Write(snapshot, texts.Replaces
                    ? UserText.Replacing(UserText.Of(snapshot.GetUserStrings()), Retained(texts.Values))
                    : texts.Values))
                .Uninterrupted,
            (RhinoDoc doc, SnapshotEdit.Texts texts) => (
                from validated in ValidateTexts(texts.Values)
                from present in Present(doc, name)
                from held in IO.lift(() => UserText.Of(doc.Snapshots.GetUserStrings(name)))
                let edits = texts.Replaces ? UserText.Replacing(held, Retained(texts.Values)) : texts.Values
                from written in edits.ToSeq().Filter(row => held.Find(row.Key) != row.Value).Traverse(row => Calls.Accepted(() => row.Value.Match(
                    Some: value => doc.Snapshots.SetUserString(name, row.Key, value),
                    None: () => doc.Snapshots.DeleteUserString(name, row.Key)))).As()
                select unit).Uninterrupted.OnMainThread,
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
            (RhinoDoc doc, SnapshotEdit.ClientData { Id: var id, Data: var data }) =>
                (Present(doc, name) >> (Data(doc, name, id).Map(Some)
                        | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
                    .Bind(prior => prior.Exists(existing => existing.Span.SequenceEqual(data.Span))
                        ? unitIO
                        : UndoRecords.Write(
                            doc,
                            nameof(SnapshotEdit.ClientData),
                            IO.pure(prior.IfNone(ReadOnlyMemory<byte>.Empty)),
                            payload => IO.lift(() => Native.Pinned(payload, bytes => Applied(
                                doc, name, rhino_snapshot_change_kind.client_data,
                                new rhino_snapshot_change_data { client_data = new rhino_snapshot_client_data { client = id, data = bytes, length = (nuint)payload.Length } }))),
                            data)))
                .Uninterrupted.OnMainThread,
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

    // --- [READS]

    public static IO<Seq<SnapshotFacts>> Read(TableSource source)
        => source switch {
            RhinoDoc doc => IO.lift(() => (
                    Rows: Conversions.Rows(doc.Snapshots.Names).Map(static (name, order) => (Name: name, Order: order)).Strict(),
                    Registered: Native.Available ? Option<FrozenDictionary<Guid, SnapshotClientInfo>>.None : Some(doc.Snapshots.RegisteredClients.ToFrozenDictionary(static info => info.Id))))
                .Bind(state => state.Rows.MapM(row => IO.lift(() => Facts(doc, row.Name, row.Order, state.Registered))))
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

    private static Fin<SnapshotFacts> Facts(RhinoDoc doc, string raw, int order, Option<FrozenDictionary<Guid, SnapshotClientInfo>> registered)
        => from name in SnapshotName.Validated(raw)
           from clients in Clients(doc, name, registered)
           select new SnapshotFacts(name, order, clients, UserText.Of(doc.Snapshots.GetUserStrings(name)), (width, height) => Thumbnail(doc, name, width, height));

    public static IO<ViewportInfo> Camera(RhinoDoc doc, StateName name)
        => IO.lift(() => SnapshotName.From(name)).Bind(valid => Camera(doc, valid));

    public static IO<ViewportInfo> Camera(RhinoDoc doc, SnapshotName name)
        => Scopes.Transfer(static () => new ViewportInfo(), camera => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rhino_snapshot_camera_read(doc.RuntimeSerialNumber, title, (void*)Interop.NativeNonConstPointer(camera)), camera)))
            .Map(_ => camera))
            .OnMainThread;

    public static IO<ViewInfo> View(RhinoDoc doc, StateName name)
        => IO.lift(() => SnapshotName.From(name)).Bind(valid => View(doc, valid));

    public static IO<ViewInfo> View(RhinoDoc doc, SnapshotName name)
        => Scopes.Transfer(static () => new ViewInfo(), view => IO.lift(() => Native.Sent(name, title => Native.Value<byte>(
                name, _ => DocumentNative.rhino_snapshot_view_read(doc.RuntimeSerialNumber, title, (void*)ViewNonConstPointer(view)), view)))
            .Map(_ => view))
            .OnMainThread;

    public static IO<ReadOnlyMemory<byte>> Data(RhinoDoc doc, StateName name, Guid client)
        => IO.lift(() => SnapshotName.From(name)).Bind(valid => Data(doc, valid, client));

    public static IO<ReadOnlyMemory<byte>> Data(RhinoDoc doc, SnapshotName name, Guid client)
        => IO.lift(() => Requested<byte, ReadOnlyMemory<byte>>(doc, name, new() {
            kind = rhino_snapshot_read_kind.client_data, client = client,
        }, static bytes => bytes.ToArray())).OnMainThread;

    private static Fin<Seq<SnapshotClient>> Clients(RhinoDoc doc, SnapshotName name, Option<FrozenDictionary<Guid, SnapshotClientInfo>> registered = default) {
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

    private static IO<SnapshotThumbnail> Thumbnail(RhinoDoc doc, SnapshotName name, int width, int height)
        => IO.lift(() => Fault.Unless(width > 0 && height > 0 && width <= int.MaxValue / height, RhinoReason.OutOfRange, (width, height)))
            .Bind(_ => Native.Available
                ? IO.lift(() => Requested<rhino_pixels, Fin<SnapshotThumbnail>>(doc, name, new() {
                    kind = rhino_snapshot_read_kind.thumbnail, width = width, height = height,
                }, images => images is [var image, ..] ? Copied(image) : Fault.Of(RhinoReason.Missing, name)).Flatten())
                : (from bitmap in use(IO.lift(() => Conversions.Required(doc.Snapshots.GetThumbnail(name, width, height), subject: name)))
                   from rows in use(
                       IO.lift(() => bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb)),
                       locked => IO.lift(() => bitmap.UnlockBits(locked)))
                   select CopyBitmap(bitmap.Width, bitmap.Height, rows)).Bracket())
            .OnMainThread;

    private static SnapshotThumbnail CopyBitmap(int columns, int lines, BitmapData rows) {
        uint[] pixels = GC.AllocateUninitializedArray<uint>(checked(columns * lines));
        byte* origin = (byte*)rows.Scan0;
        for (int row = 0; row < lines; row++)
            new ReadOnlySpan<uint>(origin + checked((nint)rows.Stride * row), columns)
                .CopyTo(pixels.AsSpan(row * columns, columns));
        return new SnapshotThumbnail.Pixels(columns, lines, pixels);
    }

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

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument;

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Addressed(collection, key).Map(client => Chunk(client).Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, DataReason.Unsupported, (Address: name, Precondition: when))
           from client in Addressed(collection, key)
           from schema in Fault.Unless(version.ForAll(static number => number >= 0), DataReason.Invalid, (Address: name, Schema: version))
           let codec = content.Kind.Switch(json: static () => (byte)'J', msgPack: static () => (byte)'M', cbor: static () => (byte)'C')
           select (from at in Now
                   let bytes = Encoded(content.Bytes, version, at, codec)
                   from edited in Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client, bytes))
                   select IO.pure(Digest(content.Bytes.Span)));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, DataReason.Unsupported, (Address: name, Precondition: when))
           from client in Addressed(collection, key)
           select (Snapshots.Data(doc, name, client).Map(Some)
                   | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
               .Bind(found => found.Exists(static bytes => !bytes.IsEmpty)
                   ? Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client, ReadOnlyMemory<byte>.Empty)).Map(static _ => IO.pure(value: true))
                   : IO.pure(IO.pure(value: false)));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Client(collection).Map(client => (page.Over(Seq((string)name), identity, StringComparison.OrdinalIgnoreCase).IsEmpty
                ? IO.pure(Option<Stored<EncodedBytes>>.None)
                : Chunk(client))
            .Map(static listed => IO.pure(listed.Map(static chunk =>
                new Stored<Unit>(chunk.Key, unit, chunk.Revision, chunk.UpdatedAt, chunk.ByteCount, chunk.SchemaVersion)).ToSeq())));

    // --- [CHUNKS]

    private static Revision Digest(ReadOnlySpan<byte> bytes) => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes));

    private Fin<Guid> Client(string collection) => parseGuid(collection).ToFin(Fault.Of(DataReason.Invalid, (Address: name, Collection: collection)));

    private Fin<Guid> Addressed(string collection, string key)
        => (Client(collection), Fault.Unless(Snapshots.Table.Comparer.Equals(name, key), DataReason.Invalid, (Address: name, Key: key)))
            .Apply(static (client, _) => client).As();

    private IO<Option<Stored<EncodedBytes>>> Chunk(Guid client)
        => (Snapshots.Data(doc, name, client).Map(Some) | @catch(
                static error => error.Only(RhinoReason.Missing),
                static _ => IO.pure(Option<ReadOnlyMemory<byte>>.None)))
            .Bind(found => IO.lift(() => found.Filter(static bytes => !bytes.IsEmpty).Traverse(bytes => Decoded(client, bytes)).As()));

    private Fin<Stored<EncodedBytes>> Decoded(Guid client, ReadOnlyMemory<byte> bytes)
        => from header in Fault.Unless(bytes.Length >= HeaderLength, DataReason.Unreadable, (Address: name, Client: client, bytes.Length))
           let schema = BinaryPrimitives.ReadInt32LittleEndian(bytes.Span)
           let ticks = BinaryPrimitives.ReadInt64LittleEndian(bytes.Span[sizeof(int)..])
           let tag = bytes.Span[HeaderLength - 1]
           from codec in (tag switch {
               (byte)'J' or 0 => Some(CodecKind.Json),
               (byte)'M' or 1 => Some(CodecKind.MsgPack),
               (byte)'C' or 2 => Some(CodecKind.Cbor),
               _ => Option<CodecKind>.None,
           }).ToFin(Fault.Of(DataReason.Unreadable, (Address: name, Client: client, Schema: schema, Ticks: ticks, Codec: tag)))
           from valid in Fault.Unless(schema >= -1 && ticks >= Instant.MinValue.ToUnixTimeTicks() && ticks <= Instant.MaxValue.ToUnixTimeTicks(),
               DataReason.Unreadable, (Address: name, Client: client, Schema: schema, Ticks: ticks, Codec: tag))
           let content = bytes[HeaderLength..]
           select new Stored<EncodedBytes>(name, new EncodedBytes(codec, content),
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
