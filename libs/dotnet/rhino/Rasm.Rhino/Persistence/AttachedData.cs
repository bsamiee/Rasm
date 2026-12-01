using System.Runtime.InteropServices;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.Rhino.Persistence;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedUserData<TState> : UserData where TState : notnull {

    // --- [STATE]

    private readonly uint typeCode;
    private readonly DictionaryCodec<TState> codec;
    private readonly Option<Func<TState, Transform, TState>> transformed;
    private StoredRecord<TState> stored = new StoredRecord<TState>.Absent();

    protected DefinedUserData(uint typeCode, DictionaryCodec<TState> codec, Option<Func<TState, Transform, TState>> transformed) =>
        (this.typeCode, this.codec, this.transformed) = (typeCode, codec, transformed);

    public Option<TState> State => stored.Present;

    internal IO<Unit> Assign(TState state) =>
        stored is StoredRecord<TState>.Newer newer
            ? IO.fail<Unit>(codec.Refusal(newer.Raw))
            : IO.lift(() => { stored = new StoredRecord<TState>.Decoded(state); });

    // --- [CALLBACKS]

    public sealed override string Description => GetType().Name;

    public sealed override bool ShouldWrite => stored is not StoredRecord<TState>.Absent;

    protected sealed override bool Write(BinaryArchiveWriter archive) =>
        Session.Run(
            from dictionary in IO.lift(codec.ToDictionary(stored))
            from written in dictionary.Traverse(held => AttachedData.Write(archive, typeCode, held)).As()
            select written.IsSome,
            failed: false);

    protected sealed override bool Read(BinaryArchiveReader archive) =>
        Session.Run(
            from read in AttachedData.Read(archive, typeCode, codec)
            from held in IO.lift(() => stored = read)
            select true,
            failed: false);

    protected sealed override void OnTransform(Transform transform) {
        base.OnTransform(transform);
        transformed.Iter(move => State.Iter(state => stored = new StoredRecord<TState>.Decoded(move(state, transform))));
    }

    protected sealed override void OnDuplicate(UserData source) => stored = ((DefinedUserData<TState>)source).stored;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttachedData {

    // --- [FRAMES]

    public static IO<Unit> Write<T>(BinaryArchiveWriter writer, uint typeCode, DictionaryCodec<T> codec, T value) =>
        IO.lift(() => codec.ToDictionary(value)).Bind(dictionary => Write(writer, typeCode, dictionary));

    public static IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, ArchivableDictionary dictionary) =>
        (from begun in use(Products.Accepted(() => writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0)), _ => Products.Accepted(writer.EndWrite3dmChunk))
         from written in IO.lift(() => writer.WriteDictionary(dictionary))
         select written).Bracket();

    public static IO<StoredRecord<T>> Read<T>(BinaryArchiveReader reader, uint typeCode, DictionaryCodec<T> codec) =>
        from begun in Products.Accepted(() => reader.BeginRead3dmChunk(typeCode, out _, out _))
        from dictionary in IO.lift(reader.ReadDictionary).Finally(Products.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
        from stored in IO.lift(codec.FromDictionary(dictionary))
        select stored;

    public static IO<Option<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read) =>
        from found in IO.lift(() => Conversions.Rows(archive.PlugInData).Find(data => data.PlugInId == plugIn))
        from value in found.Traverse(data => Products.Captured<T>(answer => IO.lift(() => ignore(archive.PlugInData.TryRead(data, (_, reader) => {
            Fin<T> outcome = Session.RunSafe(read(reader), CancellationToken.None);
            answer(outcome);
            return outcome.IsSucc;
        }))))).As()
        select value;

    // --- [USER_DATA]

    public static IO<Option<TData>> Find<TData>(CommonObject target) where TData : UserData =>
        IO.lift(() => Optional(target.UserData.Find(typeof(TData)) as TData));

    public static IO<Unit> Set<TData, TState>(CommonObject target, TState state)
        where TData : DefinedUserData<TState>, new()
        where TState : notnull =>
        from identified in IO.lift(Fault.Unless(Attribute.IsDefined(typeof(TData), typeof(GuidAttribute)), RhinoReason.Unqualified, typeof(TData)))
        from found in Find<TData>(target)
        from stored in found.Match(
            Some: held => held.Assign(state),
            None: () => Products.Transfer(static () => new TData(), data => data.Assign(state) >> Products.Accepted(() => target.UserData.Add(data))).Uninterruptible())
        select stored;

    public static IO<Unit> Remove<TData>(CommonObject target) where TData : UserData =>
        from found in Find<TData>(target)
        from removed in found.Traverse(held =>
            (from data in use(() => held)
             from detached in Products.Accepted(() => target.UserData.Remove(data))
             select detached).Bracket()).As()
        select unit;

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append) =>
        IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true)) >> IO.fail<Unit>(error))).Uninterruptible();
}
