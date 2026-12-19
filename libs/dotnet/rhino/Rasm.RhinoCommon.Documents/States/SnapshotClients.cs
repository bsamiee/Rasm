using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Telemetry;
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

    public Option<IEqualityComparer<TState>> Comparer { get; init; }

    internal IO<Unit> Save(TSubject subject, BinaryArchiveWriter archive) => IO.lift(() => Read(subject)).Flatten().Bind(state => AttachedData.Write(archive, TypeCode, Codec, state));

    internal IO<Unit> Restore(TSubject subject, BinaryArchiveReader archive) => Placed(subject, Decoded(archive));

    internal IO<bool> InAny(BinaryArchiveReader current, SimpleArrayBinaryArchiveReader stored, TextLog? log) {
        IEqualityComparer<TState> comparer = Comparer.IfNone(EqualityComparer<TState>.Default);
        return from now in Decoded(current)
               from found in toSeq(Enumerable.Range(0, stored.Count)).FoldUntilM(initialState: false,
                   (_, index) => Stored(stored.Get(index)).Map(held => held.Exists(state => comparer.Equals(state, now)))
                       | @catch(static error => !error.IsCancellation, static _ => IO.pure(value: false)),
                   static pair => pair.State).As()
               from reported in unless(found, IO.lift(() => log?.Print(string.Create(CultureInfo.InvariantCulture,
                   $"{Codec.Name} ({stored.Count} snapshots checked): current state not saved\n")))).As()
               select found;
    }

    internal IO<Option<SnapshotFrames<TSubject>>> Prepare(TSubject subject, BinaryArchiveReader start, BinaryArchiveReader stop)
        => Tween.Traverse(tween =>
            from first in Decoded(start)
            from last in Decoded(stop)
            select new SnapshotFrames<TSubject>(
                (frame, position) => Placed(frame, IO.lift(() => tween.Between(first, last, position))),
                tween.Bounds.Map(bounds => bounds(subject, PlacedState(subject, first), PlacedState(subject, last))))).As();

    private TState PlacedState(TSubject subject, TState state) => Transformed.Fold(state, (held, place) => place(subject, held));

    private IO<Unit> Placed(TSubject subject, IO<TState> source) => source.Bind(state => Write(subject, PlacedState(subject, state)));

    private IO<TState> Decoded(BinaryArchiveReader archive) => Stored(archive).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))));

    private IO<Option<TState>> Stored(BinaryArchiveReader archive)
        => from positioned in Calls.Accepted(() => archive.SeekFromStart(0UL))
           from stored in AttachedData.Read(archive, TypeCode, Codec)
           select stored.Present;
}

public sealed record SnapshotDefinition<TDocument, TObject>(Guid Client, string Name, Func<string> Category) where TDocument : notnull where TObject : notnull {
    public Option<SnapshotRecord<RhinoDoc, TDocument>> Document { get; init; }

    public Option<(Func<RhinoObject, bool> Supports, SnapshotRecord<SnapshotObject, TObject> Record)> Objects { get; init; }

    public Option<Func<RhinoDoc, IO<Unit>>> Restored { get; init; }

    public Option<Func<SnapshotObject, BinaryArchiveReader, IO<Transform>>> Transformed { get; init; }

    public IO<Unit> Register
        => IO.lift(() => Fault.Unless(!(Objects.Exists(static objects => objects.Record.Transformed.IsSome) && Transformed.IsSome), RhinoReason.Invalid, Client)
                .Bind(_ => Session.Product))
            .Bind(product => SnapshotClientRegistry.Register(
                Client,
                () => new DefinedSnapshotClient<TDocument, TObject>(this, product),
                static client => client.Evict))
            .OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class SnapshotClientRegistry {
    private static readonly SnapshotClientRegistry s_shared = new();
    private readonly Lock _gate = new();
    private (HashMap<Guid, (SnapShotsClient Client, Action<uint> Evict)> Clients, EnvIO? Watcher) _state =
        (HashMap<Guid, (SnapShotsClient Client, Action<uint> Evict)>(), null);

    internal static IO<Unit> Register<TClient>(Guid id, Func<TClient> create, Func<TClient, Action<uint>> evict) where TClient : SnapShotsClient
        => IO.lift(() => {
                lock (s_shared._gate) return s_shared._state.Clients.ContainsKey(id);
            }).Bind(present => present
                ? unitIO
                : Scopes.Transfer(create, client =>
                    Calls.Accepted(() => SnapShotsClient.RegisterSnapShotClient(client))
                        .Bind(_ => IO.lift(() => {
                            EnvIO? created;
                            lock (s_shared._gate) {
                                HashMap<Guid, (SnapShotsClient Client, Action<uint> Evict)> clients = s_shared._state.Clients.AddOrUpdate(id, (client, evict(client)));
                                created = s_shared._state.Watcher is null ? EnvIO.New(token: CancellationToken.None) : null;
                                s_shared._state = (clients, s_shared._state.Watcher ?? created);
                            }

                            if (created is null) return;
                            Fin<Unit> subscribed = Session.Run(
                                DocumentEvents.Closing.WithHeadless(HeadlessSources.All)
                                    .Subscribe(static args => {
                                        HashMap<Guid, (SnapShotsClient Client, Action<uint> Evict)> clients;
                                        lock (s_shared._gate) clients = s_shared._state.Clients;
                                        clients.Values.Iter(entry => entry.Evict(args.DocumentSerialNumber));
                                    })
                                    .Scoped(Some(created)),
                                nameof(Register));
                            if (subscribed.IsFail) {
                                EnvIO? retired;
                                lock (s_shared._gate) {
                                    bool owned = ReferenceEquals(s_shared._state.Watcher, created);
                                    retired = owned ? s_shared._state.Watcher : null;
                                    s_shared._state = owned ? (s_shared._state.Clients, null) : s_shared._state;
                                }

                                retired?.Dispose();
                            }
                        }))))
            .OnMainThread;
}

file sealed class DefinedSnapshotClient<TDocument, TObject>(SnapshotDefinition<TDocument, TObject> definition, Guid plugIn) : SnapShotsClient
    where TDocument : notnull where TObject : notnull {

    // --- [STATE]

    private readonly AtomHashMap<uint, SnapshotFrames<RhinoDoc>> _documentFrames = AtomHashMap<uint, SnapshotFrames<RhinoDoc>>();
    private readonly AtomHashMap<(uint Document, Guid Object), SnapshotFrames<SnapshotObject>> _objectFrames =
        AtomHashMap<(uint Document, Guid Object), SnapshotFrames<SnapshotObject>>();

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
        => Session.Run(definition.Document.Map(state => state.InAny(archive, archive_array, text_log)).IfNone(IO.pure(value: true))).IfFail(alternative: false);

    // --- [OBJECTS]

    public override bool SupportsObjects() => definition.Objects.IsSome;

    public override bool SupportsObject(RhinoObject doc_object)
        => definition.Objects.Match(
            Some: objects => Try.lift(() => objects.Supports(doc_object)).Run().IfFail(static error => Session.Failed(error, nameof(SupportsObject)).Return(value: false)),
            None: static () => false);

    public override bool SaveObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveWriter archive)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Save(subject, archive));

    public override bool RestoreObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Restore(subject, archive));

    public override bool ObjectTransformNotification(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) {
        SnapshotObject subject = new(doc, doc_object, transform);
        return SupportsObject(doc_object) && definition.Transformed.Match(
            None: static () => true,
            Some: notify => Session.Run(IO.lift(() => notify(subject, archive)).Flatten()
                    .Bind(static value => IO.lift(Fault.Unless(value.IsValid, RhinoReason.Invalid, value).Map(_ => value))))
                is Fin<Transform>.Succ(var next) && (transform = next).IsValid);
    }

    public override bool IsCurrentModelStateInAnySnapshot(
        RhinoDoc doc, RhinoObject doc_object, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null)
        => Session.Run(definition.Objects.Map(objects => objects.Record.InAny(archive, archive_array, text_log)).IfNone(IO.pure(value: true))).IfFail(alternative: false);

    // --- [ANIMATION]

    public override bool SupportsAnimation() => definition.Document.Exists(static state => state.Tween.IsSome) || definition.Objects.Exists(static objects => objects.Record.Tween.IsSome);

    public override void AnimationStart(RhinoDoc doc, int iFrames) => Evict(doc.RuntimeSerialNumber);

    public override bool PrepareForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(definition.Document, doc, (state, subject) =>
            Prepare(_documentFrames, subject.RuntimeSerialNumber, state.Prepare(subject, archive_start, archive_stop)));

    public override void ExtendBoundingBoxForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = _documentFrames.Find(doc.RuntimeSerialNumber).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateDocument(RhinoDoc doc, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(_documentFrames.Find(doc.RuntimeSerialNumber), doc, (frames, subject) => frames.Animate(subject, dPos));

    public override bool PrepareForObjectAnimation(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) =>
            Prepare(_objectFrames, (doc.RuntimeSerialNumber, subject.Object.Id), objects.Record.Prepare(subject, archive_start, archive_stop)));

    public override void ExtendBoundingBoxForObjectAnimation(
        RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox)
        => bbox = _objectFrames.Find((doc.RuntimeSerialNumber, doc_object.Id)).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop)
        => Succeeded(_objectFrames.Find((doc.RuntimeSerialNumber, doc_object.Id)), new SnapshotObject(doc, doc_object, transform), (frames, subject) => frames.Animate(subject, dPos));

    public override bool AnimationStop(RhinoDoc doc) {
        Evict(doc.RuntimeSerialNumber);
        return true;
    }

    internal void Evict(uint serial) {
        _documentFrames.Remove(serial);
        _objectFrames.FilterInPlace((key, _) => key.Document != serial);
    }

    private static IO<Unit> Prepare<TKey, TSubject>(AtomHashMap<TKey, SnapshotFrames<TSubject>> cache, TKey key, IO<Option<SnapshotFrames<TSubject>>> frames)
        where TKey : notnull
        => from cleared in IO.lift(() => cache.Remove(key))
           from prepared in frames
           from set in IO.lift(() => prepared.Iter(value => cache.AddOrUpdate(key, value)))
           select unit;

    private static bool Succeeded<THeld, TSubject, T>(Option<THeld> held, TSubject subject, Func<THeld, TSubject, IO<T>> effect, [CallerMemberName] string member = "")
        => Session.Run(held.Traverse(present => effect(present, subject)).As().Map(static ran => ran.IsSome), member).IfFail(alternative: false);
}
