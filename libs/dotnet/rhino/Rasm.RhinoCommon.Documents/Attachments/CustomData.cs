using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedUserData<TState> : UserData where TState : notnull {

    // --- [STATE]

    private readonly uint _typeCode;
    private readonly DictionaryCodec<TState> _codec;
    private readonly Option<Func<TState, Transform, Fin<TState>>> _transformed;
    private readonly Atom<StoredRecord<TState>> _stored = Atom<StoredRecord<TState>>(new StoredRecord<TState>.Absent());

    protected DefinedUserData(uint typeCode, DictionaryCodec<TState> codec, Option<Func<TState, Transform, Fin<TState>>> transformed)
        => (_typeCode, _codec, _transformed) = (typeCode, codec, transformed);

    public Option<TState> State => _stored.Value.Present;

    internal IO<Unit> Assign(TState state)
        => from writable in IO.lift(() => _stored.Value switch {
            StoredRecord<TState>.Decoded or StoredRecord<TState>.Absent => Fin.Succ(unit),
            StoredRecord<TState>.Newer { Raw: var raw } => _codec.Refusal(raw),
        })
           from assigned in _stored.SwapIO(_ => new StoredRecord<TState>.Decoded(state))
           select unit;

    // --- [CALLBACKS]

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite
        => _stored.Value switch {
            StoredRecord<TState>.Decoded or StoredRecord<TState>.Newer => true,
            StoredRecord<TState>.Absent => false,
        };

    protected sealed override bool Write(BinaryArchiveWriter archive)
        => Session.Run(
                from dictionary in IO.lift(() => _codec.ToDictionary(_stored.Value))
                from written in dictionary.Traverse(held => AttachedData.Write(archive, _typeCode, held)).As()
                select written.IsSome)
            .IfFail(alternative: false);

    protected sealed override bool Read(BinaryArchiveReader archive)
        => Session.Run(
                from read in AttachedData.Read(archive, _typeCode, _codec)
                from held in _stored.SwapIO(_ => read)
                select true)
            .IfFail(alternative: false);

    protected sealed override void OnTransform(Transform transform)
        => ignore(Session.Run(IO.lift(() => base.OnTransform(transform)) >> (from move in _transformed from state in State select move(state, transform))
            .Traverse(moved => IO.lift(moved).Bind(state => _stored.SwapIO(_ => new StoredRecord<TState>.Decoded(state))))
            .As()
            .Map(unit)));

    protected sealed override void OnDuplicate(UserData source) => ignore(Optional(source as DefinedUserData<TState>).Map(held => _stored.Swap(_ => held._stored.Value)));
}

public abstract class AttachedDocuments : UserData {
    protected AttachedDocuments() { }

    internal ArchivableDictionary Documents { get; } = new();

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => Documents.Count > 0;

    protected sealed override bool Write(BinaryArchiveWriter archive)
        => Session.Run(IO.lift(fun(() => archive.WriteDictionary(Documents)))).Map(static _ => true).IfFail(alternative: false);

    protected sealed override bool Read(BinaryArchiveReader archive)
        => Session.Run(IO.lift(() => Documents.ReplaceContentsWith(archive.ReadDictionary()))).IfFail(alternative: false);

    protected sealed override void OnDuplicate(UserData source) => ignore(source is AttachedDocuments held && Documents.ReplaceContentsWith(held.Documents.Clone()));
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
        => IO.lift(() => Conversions.Rows(archive.PlugInData).Find(data => data.PlugInId == plugIn))
            .Bind(found => found.Traverse(data => Products.Captured<BinaryArchiveReader, T>(
                answer => ignore(archive.PlugInData.TryRead(data, (_, reader) => fun(answer)(reader).Return(anything: true))), read)).As());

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
           from removed in found.Traverse(held => use(() => held).Bind(data => Products.Accepted(() => target.UserData.Remove(data))).Bracket()).As()
           select unit;

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append)
        => IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true)) >> IO.fail<Unit>(error))).Uninterrupted;
}
