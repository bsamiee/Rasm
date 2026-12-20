using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.Storage.Documents;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record DocumentFrame {
    internal abstract IO<bool> Filled(RhinoDoc doc, FileWriteOptions options);
    internal abstract IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options);
    internal abstract IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader);
}

public sealed record ArchiveFrame<T>(
    uint TypeCode, DictionaryCodec<T> Codec, T Default,
    Func<RhinoDoc, FileWriteOptions, IO<T>> Held, Func<RhinoDoc, T, IO<Unit>> Restore) : DocumentFrame where T : notnull, IEquatable<T> {
    public IO<Unit> Writable(RhinoDoc doc)
        => Newer(doc).Bind(newer => IO.lift(newer.Match<Fin<Unit>>(Some: raw => Codec.Refusal(raw), None: static () => unit)));

    internal override IO<bool> Filled(RhinoDoc doc, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.IsSome ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.Match(
            Some: raw => AttachedData.Write(writer, TypeCode, raw),
            None: () => Held(doc, options).Bind(value => AttachedData.Write(writer, TypeCode, Codec, value))));

    internal override IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader)
        => AttachedData.Read(reader, TypeCode, Codec).Bind(stored => stored switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Restore(doc, value) >> Forget(doc),
            Envelope<T, ArchivableDictionary>.Absent => Forget(doc),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => IO.lift(() => ignore(doc.RuntimeData[this] = raw)),
        });

    private IO<Unit> Forget(RhinoDoc doc) => IO.lift(() => ignore(doc.RuntimeData.Remove(this)));

    private IO<Option<ArchivableDictionary>> Newer(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ArchivableDictionary>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedUserData<TState>(
    uint typeCode, DictionaryCodec<TState> codec, Option<Func<TState, Transform, Fin<TState>>> transformed, Option<string> description = default)
    : UserData where TState : notnull {

    // --- [STATE]

    private readonly Atom<Envelope<TState, ArchivableDictionary>> _stored = Atom<Envelope<TState, ArchivableDictionary>>(new Envelope<TState, ArchivableDictionary>.Absent());
    private uint _changeSerialNumber;

    public Option<TState> State => _stored.Value.Present;

    public uint ChangeSerialNumber => Volatile.Read(ref _changeSerialNumber);

    internal IO<Unit> Assign(TState state)
        => _stored.SwapIO(held => held is Envelope<TState, ArchivableDictionary>.Newer ? held : new Envelope<TState, ArchivableDictionary>.Decoded(state))
            .Bind(held => held is Envelope<TState, ArchivableDictionary>.Newer newer
                ? IO.fail<Unit>(codec.Refusal(newer.Raw))
                : IO.lift(() => ignore(Interlocked.Increment(ref _changeSerialNumber))));

    // --- [CALLBACKS]

    public sealed override string Description => description.IfNone(() => GetType().Name);

    public sealed override bool ShouldWrite => _stored.Value is not Envelope<TState, ArchivableDictionary>.Absent;

    protected sealed override bool Write(BinaryArchiveWriter archive)
        => Session.Run(IO.lift(() => codec.ToDictionary(_stored.Value))
            .Bind(dictionary => dictionary.Traverse(held => AttachedData.Write(archive, typeCode, held)).As()))
            .Exists(static written => written.IsSome);

    protected sealed override bool Read(BinaryArchiveReader archive)
        => Session.Run(AttachedData.Read(archive, typeCode, codec)
            .Bind(read => _stored.SwapIO(_ => read) >> IO.lift(() => Interlocked.Increment(ref _changeSerialNumber)))).IsSucc;

    protected sealed override void OnTransform(Transform transform)
        => transformed.Match(
            Some: move => _ = State.Iter(state => _ = IO.lift(() => move(state, transform)).Bind(Assign).RunSafe()
                .IfFail(error => Session.Failed(error, nameof(OnTransform)))),
            None: () => base.OnTransform(transform));

    protected sealed override void OnDuplicate(UserData source)
        => ignore(Conversions.Cast<DefinedUserData<TState>>(source, typeof(TState))
            .Map(held => {
                Envelope<TState, ArchivableDictionary> copy = held._stored.Value switch {
                    Envelope<TState, ArchivableDictionary>.Decoded { Value: var value } => new Envelope<TState, ArchivableDictionary>.Decoded(value),
                    Envelope<TState, ArchivableDictionary>.Newer { Raw: var raw } => new Envelope<TState, ArchivableDictionary>.Newer(raw.Clone()),
                    Envelope<TState, ArchivableDictionary>.Absent => new Envelope<TState, ArchivableDictionary>.Absent(),
                };
                _ = _stored.Swap(_ => copy);
                return Interlocked.Increment(ref _changeSerialNumber);
            })
            .IfFail(error => Session.Failed(error, nameof(OnDuplicate)).Return(0u)));
}

public abstract class AttachedDocuments(uint typeCode) : UserData {
    private readonly Atom<ArchivableDictionary> _documents = Atom(new ArchivableDictionary());
    private uint _changeSerialNumber;

    protected AttachedDocuments() : this(0x5241534Du) { }

    internal ArchivableDictionary Documents => _documents.Value;

    public uint ChangeSerialNumber => Volatile.Read(ref _changeSerialNumber);

    internal void MarkChanged() => ignore(Interlocked.Increment(ref _changeSerialNumber));

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => _documents.Value.Count > 0;

    protected sealed override bool Write(BinaryArchiveWriter archive) => Session.Run(AttachedData.Write(archive, typeCode, _documents.Value)).IsSucc;

    protected sealed override bool Read(BinaryArchiveReader archive)
        => Session.Run(IO.lift(() => archive.CurrentPosition).Bind(start =>
                AttachedData.ReadDictionary(archive, typeCode)
                | @catch(static error => error.Only(RhinoReason.Declined), _ => IO.lift(() => {
                    archive.ReadErrorOccured = false;
                    return Fault.Unless(archive.SeekFromStart(start), RhinoReason.Unreadable, typeCode)
                        .Bind(_ => AttachedData.ReadUnframedDictionary(archive, typeCode));
                })))
            .Bind(loaded => _documents.SwapIO(_ => loaded) >> IO.lift(() => Interlocked.Increment(ref _changeSerialNumber))))
            .IsSucc;

    protected sealed override void OnDuplicate(UserData source)
        => ignore(Optional(source as AttachedDocuments).Iter(held => {
            _ = _documents.Swap(_ => held._documents.Value.Clone());
            _ = Interlocked.Increment(ref _changeSerialNumber);
        }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttachedData {

    // --- [FRAMES]

    public static IO<bool> ShouldWrite(RhinoDoc doc, FileWriteOptions options, Seq<DocumentFrame> frames)
        => options is { WriteGeometryOnly: false, WriteUserData: true, WriteSelectedObjectsOnly: false }
            ? frames.ExistsM(frame => frame.Filled(doc, options)).OnMainThread
            : IO.pure(value: false);

    public static IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options, Seq<DocumentFrame> frames)
        => frames.IterM(frame => frame.Write(doc, writer, options)).OnMainThread.Uninterrupted;

    public static IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader, FileReadOptions options, Seq<DocumentFrame> frames)
        => when(options.OpenMode || options.NewMode, frames.IterM(frame => frame.Read(doc, reader))).As().OnMainThread.Uninterrupted;

    public static IO<Unit> Write<T>(BinaryArchiveWriter writer, uint typeCode, DictionaryCodec<T> codec, T value)
        => IO.lift(() => codec.ToDictionary(value)).Bind(dictionary => Write(writer, typeCode, dictionary));

    public static IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, ArchivableDictionary dictionary)
        => use(IO.lift(() => Fault.Unless(writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => writer.EndWrite3dmChunk() && !writer.WriteErrorOccured))
            .Bind(_ => IO.lift(() => {
                writer.WriteDictionary(dictionary);
                return Fault.Unless(!writer.WriteErrorOccured, RhinoReason.Unwritable, typeCode);
            }))
            .Bracket();

    public static IO<Envelope<T, ArchivableDictionary>> Read<T>(BinaryArchiveReader reader, uint typeCode, DictionaryCodec<T> codec)
        => ReadDictionary(reader, typeCode).Bind(dictionary => IO.lift(codec.FromDictionary(dictionary)));

    internal static IO<ArchivableDictionary> ReadDictionary(BinaryArchiveReader reader, uint typeCode)
        => use(
                IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            .Bind(_ => IO.lift(() => ReadUnframedDictionary(reader, typeCode)))
            .Bracket();

    internal static Fin<ArchivableDictionary> ReadUnframedDictionary(BinaryArchiveReader reader, uint typeCode) {
        ArchivableDictionary? dictionary = reader.ReadDictionary();
        return Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, typeCode)
            .Bind(_ => Conversions.Required(dictionary, subject: typeCode));
    }

    public static IO<Option<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => IO.lift(() => Optional(archive.PlugInData.FirstOrDefault(data => data.PlugInId == plugIn)))
            .Bind(found => found.Traverse(entry => ReadEntry(archive, plugIn, entry, read)).As());

    public static IO<Seq<T>> ReadAll<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => IO.lift(() => Conversions.Rows(archive.PlugInData).Filter(data => data.PlugInId == plugIn).Strict())
            .Bind(entries => entries.MapM(entry => ReadEntry(archive, plugIn, entry, read)));

    private static IO<T> ReadEntry<T>(File3dm archive, Guid plugIn, File3dmPlugInData entry, Func<BinaryArchiveReader, IO<T>> read)
        => IO.env.Bind(environment => Calls.Captured<T>(answer => IO.lift(() =>
            Fault.Unless(
                archive.PlugInData.TryRead(entry, (_, reader) => {
                    Fin<T> result = read(reader).RunSafe(environment)
                        .Bind(value => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, plugIn).Map(_ => value));
                    answer(result);
                    return true;
                }),
                RhinoReason.Unreadable, plugIn))));

    // --- [USER_DATA]

    public static IO<Option<TData>> Find<TData>(CommonObject target) where TData : UserData
        => Hosted(target, IO.lift(() => target.HasUserData ? Optional(target.UserData.Find(typeof(TData)) as TData) : None));

    public static IO<Unit> Set<TData, TState>(CommonObject target, TState state)
        where TData : DefinedUserData<TState>, new()
        where TState : notnull
        => Hosted(target,
            from identified in IO.lift(Conversions.Identified(typeof(TData)))
            from found in Find<TData>(target)
            from stored in found.Match(
                Some: held => held.Assign(state),
                None: () => Scopes.Transfer(static () => new TData(), data => data.Assign(state) >> Calls.Accepted(() => target.UserData.Add(data))).Uninterrupted)
            select stored);

    public static IO<Unit> Remove<TData>(CommonObject target) where TData : UserData
        => Hosted(target,
            from found in Find<TData>(target)
            from removed in found.Traverse(data => IO.lift(() => Fault.Unless(target.UserData.Remove(data), RhinoReason.Declined, typeof(TData)))
                .Bind(_ => IO.lift(data.Dispose)).Uninterrupted).As()
            select unit);

    public static IO<Unit> Copy(CommonObject source, CommonObject destination)
        => Hosted(source, destination, IO.lift(() => UserData.Copy(source, destination))).Uninterrupted;

    public static IO<Unit> Purge(CommonObject target)
        => Hosted(target, IO.lift(target.UserData.Purge)).Uninterrupted;

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append)
        => Hosted(source, destination, IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            id == Guid.Empty
                ? unitIO
                : IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                    .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true))
                        .Catch(rollback => IO.fail<Unit>(Error.Many(error, rollback)))
                        >> IO.fail<Unit>(error)))).Uninterrupted;

    private static IO<T> Hosted<T>(CommonObject target, IO<T> work) => IO.lift(() => target.IsDocumentControlled).Bind(hosted => hosted ? work.OnMainThread : work);

    private static IO<T> Hosted<T>(CommonObject first, CommonObject second, IO<T> work)
        => IO.lift(() => first.IsDocumentControlled || second.IsDocumentControlled).Bind(hosted => hosted ? work.OnMainThread : work);
}
