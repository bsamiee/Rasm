using Rasm.Data;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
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

public abstract class DefinedUserData<TState>(uint typeCode, DictionaryCodec<TState> codec, Option<Func<TState, Transform, Fin<TState>>> transformed)
    : UserData where TState : notnull {

    // --- [STATE]

    private readonly Atom<Envelope<TState, ArchivableDictionary>> _stored = Atom<Envelope<TState, ArchivableDictionary>>(new Envelope<TState, ArchivableDictionary>.Absent());

    public Option<TState> State => _stored.Value.Present;

    internal IO<Unit> Assign(TState state)
        => _stored.SwapIO(held => held is Envelope<TState, ArchivableDictionary>.Newer ? held : new Envelope<TState, ArchivableDictionary>.Decoded(state))
            .Bind(held => held is Envelope<TState, ArchivableDictionary>.Newer newer ? IO.fail<Unit>(codec.Refusal(newer.Raw)) : IO.pure(unit));

    // --- [CALLBACKS]

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => _stored.Value is not Envelope<TState, ArchivableDictionary>.Absent;

    protected sealed override bool Write(BinaryArchiveWriter archive)
        => Session.Run(IO.lift(() => codec.ToDictionary(_stored.Value))
            .Bind(dictionary => dictionary.Traverse(held => AttachedData.Write(archive, typeCode, held)).As()))
            .Exists(static written => written.IsSome);

    protected sealed override bool Read(BinaryArchiveReader archive) => Session.Run(AttachedData.Read(archive, typeCode, codec).Bind(read => _stored.SwapIO(_ => read))).IsSucc;

    protected sealed override void OnTransform(Transform transform)
        => ignore(Session.Run(
            from applied in IO.lift(() => base.OnTransform(transform))
            let change = from move in transformed from state in State select move(state, transform)
            from moved in change.Traverse(result => IO.lift(result).Bind(Assign)).As()
            select unit));

    protected sealed override void OnDuplicate(UserData source)
        => ignore(Session.Run(
            from held in IO.lift(() => Conversions.Cast<DefinedUserData<TState>>(source, typeof(TState)))
            from dictionary in IO.lift(() => codec.ToDictionary(held._stored.Value))
            from copy in IO.lift(dictionary.Traverse(raw => codec.FromDictionary(raw.Clone())).As())
            from stored in _stored.SwapIO(_ => copy.IfNone(static () => new Envelope<TState, ArchivableDictionary>.Absent()))
            select unit));
}

public abstract class AttachedDocuments : UserData {
    internal ArchivableDictionary Documents { get; private set; } = new();

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => Documents.Count > 0;

    protected sealed override bool Write(BinaryArchiveWriter archive) => Session.Run(IO.lift(() => archive.WriteDictionary(Documents))).IsSucc;

    protected sealed override bool Read(BinaryArchiveReader archive) => Session.Run(IO.lift(() => Documents = archive.ReadDictionary())).IsSucc;

    protected sealed override void OnDuplicate(UserData source) => Optional(source as AttachedDocuments).Iter(held => Documents = held.Documents.Clone());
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
        => use(IO.lift(() => Fault.Unless(writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0), RhinoReason.Declined, typeCode)), _ => Calls.Accepted(writer.EndWrite3dmChunk))
            .Bind(_ => IO.lift(() => writer.WriteDictionary(dictionary)))
            .Bracket();

    public static IO<Envelope<T, ArchivableDictionary>> Read<T>(BinaryArchiveReader reader, uint typeCode, DictionaryCodec<T> codec)
        => use(
                IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            .Bind(_ => IO.lift(reader.ReadDictionary))
            .Bind(dictionary => IO.lift(codec.FromDictionary(dictionary)))
            .Bracket();

    public static IO<Option<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => IO.lift(() => Optional(archive.PlugInData.FirstOrDefault(data => data.PlugInId == plugIn)))
            .Bind(found => found.Traverse(data => Calls.Captured<T>(answer => IO.lift(() =>
                Fault.Unless(archive.PlugInData.TryRead(data, (_, reader) => fun(answer)(Session.Joined(read(reader))).Return(anything: true)),
                    RhinoReason.Unreadable, plugIn)))).As());

    // --- [USER_DATA]

    public static IO<Option<TData>> Find<TData>(CommonObject target) where TData : UserData => IO.lift(() => Optional(target.UserData.Find(typeof(TData)) as TData));

    public static IO<Unit> Set<TData, TState>(CommonObject target, TState state)
        where TData : DefinedUserData<TState>, new()
        where TState : notnull
        => from identified in IO.lift(Conversions.Identified(typeof(TData)))
           from found in Find<TData>(target)
           from stored in found.Match(
               Some: held => held.Assign(state),
               None: () => Scopes.Transfer(static () => new TData(), data => data.Assign(state) >> Calls.Accepted(() => target.UserData.Add(data))).Uninterrupted)
           select stored;

    public static IO<Unit> Remove<TData>(CommonObject target) where TData : UserData
        => from found in Find<TData>(target)
           from removed in found.Traverse(data => IO.lift(() => Fault.Unless(target.UserData.Remove(data), RhinoReason.Declined, typeof(TData)))
               .Bind(_ => IO.lift(data.Dispose)).Uninterrupted).As()
           select unit;

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append)
        => IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true)) >> IO.fail<Unit>(error))).Uninterrupted;
}
