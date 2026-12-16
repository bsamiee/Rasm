using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TransferMode { Append, Replace }

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedUserData<TState>(uint typeCode, DictionaryCodec<TState> codec, Option<Func<TState, Transform, Fin<TState>>> transformed)
    : UserData where TState : notnull {

    // --- [STATE]

    private readonly Atom<StoredRecord<TState>> _stored = Atom<StoredRecord<TState>>(new StoredRecord<TState>.Absent());

    public Option<TState> State => _stored.Value.Present;

    internal IO<Unit> Assign(TState state)
        => _stored.SwapIO(held => held is StoredRecord<TState>.Newer ? held : new StoredRecord<TState>.Decoded(state))
            .Bind(held => held is StoredRecord<TState>.Newer newer ? IO.fail<Unit>(codec.Refusal(newer.Raw)) : IO.pure(unit));

    // --- [CALLBACKS]

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => _stored.Value is not StoredRecord<TState>.Absent;

    protected sealed override bool Write(BinaryArchiveWriter archive)
        => Session.Run(IO.lift(() => codec.ToDictionary(_stored.Value))
            .Bind(dictionary => dictionary.Traverse(held => AttachedData.Write(archive, typeCode, held)).As()))
            .Exists(static written => written.IsSome);

    protected sealed override bool Read(BinaryArchiveReader archive)
        => Session.Run(AttachedData.Read(archive, typeCode, codec).Bind(read => _stored.SwapIO(_ => read))).IsSucc;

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
            from stored in _stored.SwapIO(_ => copy.IfNone(static () => new StoredRecord<TState>.Absent()))
            select unit));
}

public abstract class AttachedDocuments : UserData {
    internal ArchivableDictionary Documents { get; private set; } = new();

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => Documents.Count > 0;

    protected sealed override bool Write(BinaryArchiveWriter archive) => Session.Run(IO.lift(() => archive.WriteDictionary(Documents))).IsSucc;

    protected sealed override bool Read(BinaryArchiveReader archive) => Session.Run(IO.lift(() => Documents = archive.ReadDictionary())).IsSucc;

    protected sealed override void OnDuplicate(UserData source)
        => Optional(source as AttachedDocuments).Iter(held => Documents = held.Documents.Clone());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttachedData {

    // --- [FRAMES]

    public static IO<Unit> Write<T>(BinaryArchiveWriter writer, uint typeCode, DictionaryCodec<T> codec, T value)
        => IO.lift(() => codec.ToDictionary(value)).Bind(dictionary => Write(writer, typeCode, dictionary));

    public static IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, ArchivableDictionary dictionary)
        => use(IO.lift(() => Fault.Unless(writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0), RhinoReason.Declined, typeCode)), _ => Products.Accepted(writer.EndWrite3dmChunk))
            .Bind(_ => IO.lift(() => writer.WriteDictionary(dictionary)))
            .Bracket();

    public static IO<StoredRecord<T>> Read<T>(BinaryArchiveReader reader, uint typeCode, DictionaryCodec<T> codec)
        => use(IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)), _ => Products.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            .Bind(_ => IO.lift(reader.ReadDictionary))
            .Bind(dictionary => IO.lift(codec.FromDictionary(dictionary)))
            .Bracket();

    public static IO<Option<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => IO.lift(() => Optional(archive.PlugInData.FirstOrDefault(data => data.PlugInId == plugIn)))
            .Bind(found => found.Traverse(data => Products.Captured<T>(answer => IO.lift(() =>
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
               None: () => Products.Transfer(static () => new TData(), data => data.Assign(state) >> Products.Accepted(() => target.UserData.Add(data))).Uninterrupted)
           select stored;

    public static IO<Unit> Remove<TData>(CommonObject target) where TData : UserData
        => from found in Find<TData>(target)
           from removed in found.Traverse(data => IO.lift(() => Fault.Unless(target.UserData.Remove(data), RhinoReason.Declined, typeof(TData)))
               .Bind(_ => IO.lift(data.Dispose)).Uninterrupted).As()
           select unit;

    public static IO<Unit> Move(CommonObject source, CommonObject destination, TransferMode mode)
        => IO.lift(Conversions.Known(mode)).Bind(_ => IO.lift(() => UserData.MoveUserDataFrom(source))).Bind(id =>
            IO.lift(() => UserData.MoveUserDataTo(destination, id, append: mode is TransferMode.Append))
                .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true)) >> IO.fail<Unit>(error))).Uninterrupted;
}
