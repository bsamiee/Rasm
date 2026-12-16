using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SnapshotObject(RhinoDoc Doc, RhinoObject Object, Transform Transform);

public sealed record SnapshotTween<TSubject, TState>(Func<TState, TState, double, TState> Between, Option<Func<TSubject, TState, TState, BoundingBox>> Bounds = default);

internal sealed record SnapshotFrames<TSubject>(Func<TSubject, double, IO<Unit>> Animate, Option<BoundingBox> Extent);

public sealed record SnapshotRecord<TSubject, TState>(uint TypeCode, DictionaryCodec<TState> Codec, Func<TSubject, IO<TState>> Read, Func<TSubject, TState, IO<Unit>> Write)
    where TState : notnull {
    public Option<SnapshotTween<TSubject, TState>> Tween { get; init; }

    public Option<Func<TSubject, TState, TState>> Transformed { get; init; }

    internal IO<Unit> Save(TSubject subject, BinaryArchiveWriter archive)
        => IO.lift(() => Read(subject)).Flatten().Bind(state => AttachedData.Write(archive, TypeCode, Codec, state));

    internal IO<Unit> Restore(TSubject subject, BinaryArchiveReader archive) => Placed(subject, Decoded(archive));

    internal IO<bool> InAny(BinaryArchiveReader current, SimpleArrayBinaryArchiveReader stored)
        => Decoded(current).Bind(now => toSeq(Enumerable.Range(0, stored.Count)).FoldM(initial: false, (found, index) => iff(
                found,
                IO.pure(value: true),
                Stored(stored.Get(index)).Map(held => held.Exists(state => EqualityComparer<TState>.Default.Equals(state, now))))
            .As()));

    internal IO<Option<SnapshotFrames<TSubject>>> Prepare(TSubject subject, BinaryArchiveReader start, BinaryArchiveReader stop)
        => Tween.Traverse(tween =>
            from first in Decoded(start)
            from last in Decoded(stop)
            select new SnapshotFrames<TSubject>(
                (frame, position) => Placed(frame, IO.lift(() => tween.Between(first, last, position))),
                tween.Bounds.Map(bounds => bounds(subject, first, last)))).As();

    private IO<Unit> Placed(TSubject subject, IO<TState> source) => source.Bind(state => Write(subject, Transformed.Fold(state, (held, place) => place(subject, held))));

    private IO<TState> Decoded(BinaryArchiveReader archive) => Stored(archive).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))));

    private IO<Option<TState>> Stored(BinaryArchiveReader archive)
        => from positioned in Products.Accepted(() => archive.SeekFromStart(0UL))
           from stored in AttachedData.Read(archive, TypeCode, Codec)
           select stored.Present;
}

public sealed record SnapshotDefinition<TDocument, TObject>(Guid Client, string Name, Func<string> Category) where TDocument : notnull where TObject : notnull {
    public Option<SnapshotRecord<RhinoDoc, TDocument>> Document { get; init; }

    public Option<(Func<RhinoObject, bool> Supports, SnapshotRecord<SnapshotObject, TObject> Record)> Objects { get; init; }

    public Option<Func<RhinoDoc, IO<Unit>>> Restored { get; init; }

    public IO<Unit> Register
        => IO.lift(static () => Session.PlugIn).Bind(plugIn => Products.Accepted(() => SnapShotsClient.RegisterSnapShotClient(new DefinedSnapshotClient<TDocument, TObject>(this, plugIn.Id))));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DefinedSnapshotClient<TDocument, TObject>(SnapshotDefinition<TDocument, TObject> definition, Guid plugIn) : SnapShotsClient
    where TDocument : notnull where TObject : notnull {

    // --- [STATE]

    private readonly Atom<Option<SnapshotFrames<RhinoDoc>>> _documentFrames = Atom(Option<SnapshotFrames<RhinoDoc>>.None);
    private readonly AtomHashMap<Guid, SnapshotFrames<SnapshotObject>> _objectFrames = AtomHashMap<Guid, SnapshotFrames<SnapshotObject>>();

    // --- [IDENTITY]

    public override Guid PlugInId() => plugIn;

    public override Guid ClientId() => definition.Client;

    public override string Category() => definition.Category();

    public override string Name() => definition.Name;

    // --- [DOCUMENTS]

    public override bool SupportsDocument() => definition.Document.IsSome;

    public override bool SaveDocument(RhinoDoc doc, BinaryArchiveWriter archive) => Succeeded(definition.Document, doc, (state, subject) => state.Save(subject, archive));

    public override bool RestoreDocument(RhinoDoc doc, BinaryArchiveReader archive) => Succeeded(definition.Document, doc, (state, subject) => state.Restore(subject, archive));

    public override void SnapshotRestored(RhinoDoc doc) => ignore(Session.Run(definition.Restored.Traverse(restored => IO.lift(() => restored(doc)).Flatten()).As()));

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null)
        => Session.Run(definition.Document.Map(state => state.InAny(archive, archive_array)).IfNone(IO.pure(value: true))).IfFail(alternative: false);

    // --- [OBJECTS]

    public override bool SupportsObjects() => definition.Objects.IsSome;

    public override bool SupportsObject(RhinoObject doc_object)
        => Session.Run(IO.lift(() => definition.Objects.Exists(objects => objects.Supports(doc_object)))).IfFail(alternative: false);

    public override bool SaveObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveWriter archive)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Save(subject, archive));

    public override bool RestoreObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Restore(subject, archive));

    public override bool ObjectTransformNotification(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) => SupportsObject(doc_object);

    public override bool IsCurrentModelStateInAnySnapshot(
        RhinoDoc doc, RhinoObject doc_object, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null)
        => Session.Run(definition.Objects.Map(objects => objects.Record.InAny(archive, archive_array)).IfNone(IO.pure(value: true))).IfFail(alternative: false);

    // --- [ANIMATION]

    public override bool SupportsAnimation()
        => definition.Document.Exists(static state => state.Tween.IsSome) || definition.Objects.Exists(static objects => objects.Record.Tween.IsSome);

    public override void AnimationStart(RhinoDoc doc, int iFrames) { }

    public override bool PrepareForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(definition.Document, doc, (state, subject) => state.Prepare(subject, archive_start, archive_stop).Bind(frames => writeIO(_documentFrames, frames)));

    public override void ExtendBoundingBoxForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = _documentFrames.Value.Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateDocument(RhinoDoc doc, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(_documentFrames.Value, doc, (frames, subject) => frames.Animate(subject, dPos));

    public override bool PrepareForObjectAnimation(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Prepare(subject, archive_start, archive_stop)
            .Bind(frames => IO.lift(() => _objectFrames.SwapKey(subject.Object.Id, _ => frames))));

    public override void ExtendBoundingBoxForObjectAnimation(
        RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = _objectFrames.Find(doc_object.Id).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(_objectFrames.Find(doc_object.Id), new SnapshotObject(doc, doc_object, transform), (frames, subject) => frames.Animate(subject, dPos));

    public override bool AnimationStop(RhinoDoc doc)
        => Session.Run(
                from document in writeIO(_documentFrames, None)
                from objects in IO.lift(_objectFrames.Clear)
                select true)
            .IfFail(alternative: false);

    private static bool Succeeded<THeld, TSubject, T>(Option<THeld> held, TSubject subject, Func<THeld, TSubject, IO<T>> effect, [CallerMemberName] string member = "")
        => Session.Run(held.Traverse(present => effect(present, subject)).As().Map(static ran => ran.IsSome), member).IfFail(alternative: false);
}
