using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SnapshotObject(RhinoObject Object, Transform Transform);

internal sealed record SnapshotFrames<TSubject>(Func<TSubject, double, IO<Unit>> Show, Option<BoundingBox> Extent);

internal sealed record SnapshotStorage<TSubject>(
    Func<TSubject, BinaryArchiveWriter, IO<Unit>> Save,
    Func<TSubject, BinaryArchiveReader, IO<Unit>> Restore,
    Func<BinaryArchiveReader, SimpleArrayBinaryArchiveReader, TextLog?, IO<bool>> Holds,
    Option<Func<TSubject, BinaryArchiveReader, BinaryArchiveReader, IO<SnapshotFrames<TSubject>>>> Animate);

[Description("Says how a plug-in reads and writes one value of its own. The codec's Transformed moves a saved value with its object")]
public sealed record SnapshotRecord<TSubject, TState>(DictionaryCodec<TState> Codec, Func<TSubject, IO<TState>> Read, Func<TSubject, TState, IO<Unit>> Write)
    where TState : notnull {
    [Description("Blends two saved values while Rhino animates from one snapshot to the next, from 0 to 1")]
    public Option<Func<TState, TState, double, TState>> Between { get; init; }

    [Description("Bounds what an animation between two values draws, so no frame is clipped")]
    public Option<Func<TSubject, TState, TState, BoundingBox>> Bounds { get; init; }

    public Option<IEqualityComparer<TState>> Comparer { get; init; }

    public uint TypeCode { get; init; } = File3dmTypeCodes.TCODE_ANONYMOUS_CHUNK;

    internal SnapshotStorage<TSubject> Storage(Option<Func<TSubject, Transform>> moved) {
        return new(
            (subject, archive) => IO.lift(() => Read(subject)).Flatten().Bind(state => Codec.Write(archive, TypeCode, state)),
            (subject, archive) => Shown(subject, Decoded(archive)),
            Holds,
            Between.Map<Func<TSubject, BinaryArchiveReader, BinaryArchiveReader, IO<SnapshotFrames<TSubject>>>>(between => (subject, start, stop) =>
                from first in Decoded(start)
                from last in Decoded(stop)
                from extent in Bounds.Traverse(bounds =>
                    from opening in Placed(subject, first)
                    from closing in Placed(subject, last)
                    select bounds(subject, opening, closing)).As()
                select new SnapshotFrames<TSubject>((frame, position) => Shown(frame, IO.lift(() => between(first, last, position))), extent)));

        IO<Unit> Shown(TSubject subject, IO<TState> source) => source.Bind(state => Placed(subject, state)).Bind(state => Write(subject, state));

        IO<TState> Placed(TSubject subject, TState state)
            => (from follow in Codec.Transformed from placement in moved select follow(state, placement(subject))).Match(Some: static followed => IO.lift(followed), None: () => IO.pure(state));
    }

    private IO<bool> Holds(BinaryArchiveReader current, SimpleArrayBinaryArchiveReader saved, TextLog? log) {
        IEqualityComparer<TState> comparer = Comparer.IfNone(EqualityComparer<TState>.Default);
        return from now in Decoded(current)
               from found in toSeq(Enumerable.Range(0, saved.Count)).FoldUntilM(initialState: false,
                   (_, index) => Stored(saved.Get(index)).Map(held => held.Exists(state => comparer.Equals(state, now)))
                       | @catch(static error => !error.IsCancellation, static _ => IO.pure(value: false)),
                   static pair => pair.State).As()
               from reported in unless(found, IO.lift(() => log?.Print(string.Create(CultureInfo.InvariantCulture,
                   $"{Codec.Name} ({saved.Count} snapshots checked): current state not saved\n")))).As()
               select found;
    }

    private IO<TState> Decoded(BinaryArchiveReader archive) => Stored(archive).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))));

    private IO<Option<TState>> Stored(BinaryArchiveReader archive)
        => from positioned in Calls.Accepted(() => archive.SeekFromStart(0UL))
           from stored in Codec.Read(archive, TypeCode)
           select stored.Present;
}

public sealed record SnapshotDefinition(Guid Client, string Name, Func<string> Category) {
    private static readonly Atom<Set<Guid>> s_registered = Atom(Set<Guid>());

    internal Option<SnapshotStorage<RhinoDoc>> Document { get; private init; }

    internal Option<(Func<RhinoObject, bool> Supports, SnapshotStorage<SnapshotObject> Storage)> Objects { get; private init; }

    [Description("Runs once every client has restored its part")]
    public Option<Func<RhinoDoc, IO<Unit>>> Restored { get; init; }

    public SnapshotDefinition OfDocument<TState>(SnapshotRecord<RhinoDoc, TState> record) where TState : notnull => this with { Document = Some(record.Storage(None)) };

    public SnapshotDefinition OfObjects<TState>(Func<RhinoObject, bool> supports, SnapshotRecord<SnapshotObject, TState> record) where TState : notnull
        => this with { Objects = Some((supports, record.Storage(Some<Func<SnapshotObject, Transform>>(static subject => subject.Transform)))) };

    [Description("Adds the plug-in's data to every snapshot saved from now on, once per session")]
    public IO<Unit> Register
        => when(IO.lift(() => !s_registered.Value.Contains(Client)),
            IO.lift(static () => Session.Product).Bind(product => Scopes.Transfer(
                    () => new DefinedSnapshotClient(this, product), static client => Calls.Accepted(() => SnapShotsClient.RegisterSnapShotClient(client))))
                >> s_registered.SwapIO(held => held.TryAdd(Client)).Map(unit)).As().OnMainThread;
}

file sealed class DefinedSnapshotClient(SnapshotDefinition definition, Guid plugIn) : SnapShotsClient {
    private sealed class Animation {
        internal Option<SnapshotFrames<RhinoDoc>> Document { get; private set; }

        internal HashMap<Guid, SnapshotFrames<SnapshotObject>> Objects { get; private set; }

        internal Unit Prepare(Option<SnapshotFrames<RhinoDoc>> frames) => ignore(Document = frames);

        internal Unit Prepare(Guid id, SnapshotFrames<SnapshotObject> frames) => ignore(Objects = Objects.AddOrUpdate(id, frames));
    }

    // --- [IDENTITY]

    public override Guid PlugInId() => plugIn;

    public override Guid ClientId() => definition.Client;

    public override string Category() => definition.Category();

    public override string Name() => definition.Name;

    // --- [DOCUMENTS]

    public override bool SupportsDocument() => definition.Document.IsSome;

    public override bool SaveDocument(RhinoDoc doc, BinaryArchiveWriter archive) => Ran(definition.Document, storage => storage.Save(doc, archive));

    public override bool RestoreDocument(RhinoDoc doc, BinaryArchiveReader archive) => Ran(definition.Document, storage => storage.Restore(doc, archive));

    public override void SnapshotRestored(RhinoDoc doc) => ignore(Ran(definition.Restored, restored => IO.lift(() => restored(doc)).Flatten()));

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null)
        => Held(definition.Document, archive, archive_array, text_log);

    // --- [OBJECTS]

    public override bool SupportsObjects() => definition.Objects.IsSome;

    public override bool SupportsObject(RhinoObject doc_object)
        => definition.Objects.Exists(objects => Try.lift(() => objects.Supports(doc_object)).Run().IfFail(static error => Session.Failed(error, nameof(SupportsObject)).Return(anything: false)));

    public override bool SaveObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveWriter archive) {
        SnapshotObject subject = new(doc_object, transform);
        return Ran(definition.Objects, objects => objects.Storage.Save(subject, archive));
    }

    public override bool RestoreObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) {
        SnapshotObject subject = new(doc_object, transform);
        return Ran(definition.Objects, objects => objects.Storage.Restore(subject, archive));
    }

    public override bool ObjectTransformNotification(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) => SupportsObject(doc_object);

    public override bool IsCurrentModelStateInAnySnapshot(
        RhinoDoc doc, RhinoObject doc_object, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null)
        => Held(definition.Objects.Map(static objects => objects.Storage), archive, archive_array, text_log);

    // --- [ANIMATION]

    public override bool SupportsAnimation() => definition.Document.Exists(static storage => storage.Animate.IsSome) || definition.Objects.Exists(static objects => objects.Storage.Animate.IsSome);

    public override void AnimationStart(RhinoDoc doc, int iFrames) => ignore(doc.RuntimeData.Remove(this));

    public override bool PrepareForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Ran(definition.Document, storage => storage.Animate.Traverse(animate => animate(doc, archive_start, archive_stop)).As().Map(frames => Running(doc).Prepare(frames)));

    public override void ExtendBoundingBoxForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = Running(doc).Document.Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateDocument(RhinoDoc doc, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Ran(Running(doc).Document, frames => frames.Show(doc, dPos));

    public override bool PrepareForObjectAnimation(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) {
        SnapshotObject subject = new(doc_object, transform);
        return Ran(definition.Objects, objects => objects.Storage.Animate.Traverse(animate => animate(subject, archive_start, archive_stop)).As()
            .Map(found => found.Iter(frames => Running(doc).Prepare(doc_object.Id, frames))));
    }

    public override void ExtendBoundingBoxForObjectAnimation(
        RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = Running(doc).Objects.Find(doc_object.Id).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) {
        SnapshotObject subject = new(doc_object, transform);
        return Ran(Running(doc).Objects.Find(doc_object.Id), frames => frames.Show(subject, dPos));
    }

    public override bool AnimationStop(RhinoDoc doc) {
        ignore(doc.RuntimeData.Remove(this));
        return true;
    }

    private Animation Running(RhinoDoc doc) => doc.RuntimeData.GetValue(this, static _ => new Animation());

    private static bool Held<TSubject>(
        Option<SnapshotStorage<TSubject>> storage, BinaryArchiveReader current, SimpleArrayBinaryArchiveReader saved, TextLog? log, [CallerMemberName] string member = "")
        => Session.Run(storage.Map(held => held.Holds(current, saved, log)).IfNone(IO.pure(value: true)), member).IfFail(alternative: false);

    private static bool Ran<THeld, T>(Option<THeld> held, Func<THeld, IO<T>> effect, [CallerMemberName] string member = "")
        => Session.Run(held.Traverse(effect).As().Map(static ran => ran.IsSome), member).IfFail(alternative: false);
}
