using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.SnapShots;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipFactoryMethods = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class SnapshotText {
    public static Fin<SnapshotText> Validated(string value) => Fault.Unless(Quotable(value), RhinoReason.Unqualified, value).Map(_ => new SnapshotText(value));

    internal static bool Quotable(string value) => value.Length > 0 && !value.AsSpan().ContainsAny('"', '\r', '\n');
}

[ValueObject<string>(SkipFactoryMethods = true, EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class SnapshotName {
    public static Fin<SnapshotName> Validated(string value) => Fault.Unless(SnapshotText.Quotable(value), RhinoReason.Unqualified, value).Map(_ => new SnapshotName(value));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SnapshotChange {

    // --- [CASES]

    public sealed record Save(SnapshotName Name) : SnapshotChange;

    public sealed record Restore(SnapshotName Name) : SnapshotChange;

    public sealed record Delete(SnapshotName Name) : SnapshotChange;

    public sealed record Rename(SnapshotName Name, SnapshotName NewName) : SnapshotChange;

    public sealed record Import(InputPath Path) : SnapshotChange;

    public sealed record UserText(SnapshotName Name, SnapshotText Key, Option<SnapshotText> Value) : SnapshotChange;

    // --- [EXECUTION]

    public IO<Unit> Run(RhinoDoc doc) =>
        from script in IO.lift(() => Script(Conversions.Rows(doc.Snapshots.Names)))
        from ran in Documents.RunScript(doc, script, echo: false, display: None)
        select ran;

    // --- [SCRIPTS]

    private Fin<string> Script(Seq<string> names) => Switch(names,
        save: static Fin<string> (held, change) => held.Exists(stored => change.Name == stored)
            ? $"""_-Snapshots _Save _Parameters=_All "{change.Name}" _Yes _Enter"""
            : $"""_-Snapshots _Save _Parameters=_All "{change.Name}" _Enter""",
        restore: static (held, change) => Present(held, change.Name).Map(_ => $"""_-Snapshots _Restore "{change.Name}" _Enter _Enter"""),
        delete: static (held, change) => Present(held, change.Name).Map(_ => $"""_-Snapshots _Delete "{change.Name}" _Enter"""),
        rename: static (held, change) =>
            (Present(held, change.Name), Fault.Unless(held.ForAll(stored => change.NewName != stored), RhinoReason.Taken, change.NewName))
                .Apply((_, _) => $"""_-Snapshots _Rename "{change.Name}" "{change.NewName}" _Enter""").As(),
        import: static (_, change) => Fault.Unless(SnapshotText.Quotable(change.Path), RhinoReason.Unreadable, change.Path)
            .Map(_ => $"""_-Snapshots _Import "{change.Path}" _Enter"""),
        userText: static (held, change) => Present(held, change.Name).Map(_ => change.Value.Match(
            Some: value => $"""_-Snapshots _UserText "{change.Name}" _Set "{change.Key}" "{value}" _Enter _Enter""",
            None: () => $"""_-Snapshots _UserText "{change.Name}" _Set "{change.Key}" _Enter _Enter _Enter""")));

    private static Fin<Unit> Present(Seq<string> names, SnapshotName name) =>
        Fault.Unless(names.Exists(stored => name == stored), RhinoReason.Missing, name);
}

public sealed record SnapshotState(StateName Name) : NamedState(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Save(RhinoDoc doc) => Snapshots.Ran(doc, SnapshotName.Validated(Name).Map(static SnapshotChange (held) => new SnapshotChange.Save(held)));
}

public sealed record SnapshotRestore(StateName Name) : NamedRestore(Snapshots.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc) => Snapshots.Ran(doc, SnapshotName.Validated(Name).Map(static SnapshotChange (held) => new SnapshotChange.Restore(held)));
}

public sealed record SnapshotObject(RhinoDoc Doc, RhinoObject Object, Transform Transform);

public sealed record SnapshotTween<TSubject, TState>(Func<TState, TState, double, TState> Between, Option<Func<TSubject, TState, TState, BoundingBox>> Bounds = default);

internal sealed record SnapshotFrames<TSubject>(Func<TSubject, double, IO<Unit>> Animate, Option<BoundingBox> Extent);

public sealed record SnapshotRecord<TSubject, TState>(uint TypeCode, DictionaryCodec<TState> Codec, Func<TSubject, IO<TState>> Read, Func<TSubject, TState, IO<Unit>> Write) where TState : notnull {
    public Option<SnapshotTween<TSubject, TState>> Tween { get; init; }

    public Option<Func<TSubject, TState, TState>> Transformed { get; init; }

    internal IO<Unit> Save(TSubject subject, BinaryArchiveWriter archive) =>
        from state in IO.lift(() => Read(subject)).Flatten()
        from written in AttachedData.Write(archive, TypeCode, Codec, state)
        select written;

    internal IO<Unit> Restore(TSubject subject, BinaryArchiveReader archive) =>
        Placed(subject, Decoded(archive));

    internal IO<bool> InAny(BinaryArchiveReader current, SimpleArrayBinaryArchiveReader stored) =>
        from now in Decoded(current)
        from held in toSeq(Range(0, stored.Count)).TraverseM(index => Stored(stored.Get(index))).As()
        select held.Exists(state => state.Exists(value => EqualityComparer<TState>.Default.Equals(value, now)));

    internal IO<Option<SnapshotFrames<TSubject>>> Prepare(TSubject subject, BinaryArchiveReader start, BinaryArchiveReader stop) =>
        Tween.Traverse(tween =>
            from first in Decoded(start)
            from last in Decoded(stop)
            select new SnapshotFrames<TSubject>(
                (frame, position) => Placed(frame, IO.lift(() => tween.Between(first, last, position))),
                tween.Bounds.Map(bounds => bounds(subject, first, last)))).As();

    private IO<Unit> Placed(TSubject subject, IO<TState> source) =>
        source.Bind(state => Write(subject, Transformed.Fold(state, (held, place) => place(subject, held))));

    private IO<TState> Decoded(BinaryArchiveReader archive) =>
        Stored(archive).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))));

    private IO<Option<TState>> Stored(BinaryArchiveReader archive) =>
        from positioned in Products.Accepted(() => archive.SeekFromStart(0UL))
        from stored in AttachedData.Read(archive, TypeCode, Codec)
        select stored.Present;
}

public sealed record SnapshotDefinition<TDocument, TObject>(Guid Client, string Name, Func<string> Category) where TDocument : notnull where TObject : notnull {
    public Option<SnapshotRecord<RhinoDoc, TDocument>> Document { get; init; }

    public Option<(Func<RhinoObject, bool> Supports, SnapshotRecord<SnapshotObject, TObject> Record)> Objects { get; init; }

    public Option<Func<RhinoDoc, IO<Unit>>> Restored { get; init; }

    public IO<Unit> Register => Products.Accepted(() => SnapShotsClient.RegisterSnapShotClient(new DefinedSnapshotClient<TDocument, TObject>(this)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DefinedSnapshotClient<TDocument, TObject>(SnapshotDefinition<TDocument, TObject> definition) : SnapShotsClient where TDocument : notnull where TObject : notnull {

    // --- [STATE]

    private readonly Atom<Option<SnapshotFrames<RhinoDoc>>> _documentFrames = Atom(Option<SnapshotFrames<RhinoDoc>>.None);
    private readonly AtomHashMap<Guid, SnapshotFrames<SnapshotObject>> _objectFrames = AtomHashMap<Guid, SnapshotFrames<SnapshotObject>>();

    // --- [IDENTITY]

    public override Guid PlugInId() => Session.PlugIn.Id;

    public override Guid ClientId() => definition.Client;

    public override string Category() => definition.Category();

    public override string Name() => definition.Name;

    // --- [DOCUMENTS]

    public override bool SupportsDocument() => definition.Document.IsSome;

    public override bool SaveDocument(RhinoDoc doc, BinaryArchiveWriter archive) => Succeeded(definition.Document, doc, (state, subject) => state.Save(subject, archive));

    public override bool RestoreDocument(RhinoDoc doc, BinaryArchiveReader archive) => Succeeded(definition.Document, doc, (state, subject) => state.Restore(subject, archive));

    public override void SnapshotRestored(RhinoDoc doc) => Session.Run(definition.Restored.Traverse(restored => IO.lift(() => restored(doc)).Flatten()).As());

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null) =>
        Session.Run(definition.Document.Map(state => state.InAny(archive, archive_array)).IfNone(IO.pure(value: true)), failed: false);

    // --- [OBJECTS]

    public override bool SupportsObjects() => definition.Objects.IsSome;

    public override bool SupportsObject(RhinoObject doc_object) =>
        Session.Run(IO.lift(() => definition.Objects.Exists(objects => objects.Supports(doc_object))), failed: false);

    public override bool SaveObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveWriter archive) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Save(subject, archive));

    public override bool RestoreObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Restore(subject, archive));

    public override bool ObjectTransformNotification(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive) => SupportsObject(doc_object);

    public override bool IsCurrentModelStateInAnySnapshot(RhinoDoc doc, RhinoObject doc_object, BinaryArchiveReader archive, SimpleArrayBinaryArchiveReader archive_array, TextLog? text_log = null) =>
        Session.Run(definition.Objects.Map(objects => objects.Record.InAny(archive, archive_array)).IfNone(IO.pure(value: true)), failed: false);

    // --- [ANIMATION]

    public override bool SupportsAnimation() =>
        definition.Document.Exists(static state => state.Tween.IsSome) || definition.Objects.Exists(static objects => objects.Record.Tween.IsSome);

    public override void AnimationStart(RhinoDoc doc, int iFrames) { }

    public override bool PrepareForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(definition.Document, doc, (state, subject) => state.Prepare(subject, archive_start, archive_stop).Bind(frames => writeIO(_documentFrames, frames)));

    public override void ExtendBoundingBoxForDocumentAnimation(RhinoDoc doc, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox) =>
        bbox = _documentFrames.Value.Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateDocument(RhinoDoc doc, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(_documentFrames.Value, doc, (frames, subject) => frames.Animate(subject, dPos));

    public override bool PrepareForObjectAnimation(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(definition.Objects, new SnapshotObject(doc, doc_object, transform), (objects, subject) => objects.Record.Prepare(subject, archive_start, archive_stop)
            .Bind(frames => IO.lift(() => _objectFrames.SwapKey(subject.Object.Id, _ => frames))));

    public override void ExtendBoundingBoxForObjectAnimation(
        RhinoDoc doc, RhinoObject doc_object, ref Transform transform, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop, ref BoundingBox bbox) =>
        bbox = _objectFrames.Find(doc_object.Id).Bind(static frames => frames.Extent).Fold(bbox, BoundingBox.Union);

    public override bool AnimateObject(RhinoDoc doc, RhinoObject doc_object, ref Transform transform, double dPos, BinaryArchiveReader archive_start, BinaryArchiveReader archive_stop) =>
        Succeeded(_objectFrames.Find(doc_object.Id), new SnapshotObject(doc, doc_object, transform), (frames, subject) => frames.Animate(subject, dPos));

    public override bool AnimationStop(RhinoDoc doc) =>
        Session.Run(
            from document in writeIO(_documentFrames, None)
            from objects in IO.lift(_objectFrames.Clear)
            select true,
            failed: false);

    private static bool Succeeded<THeld, TSubject, T>(Option<THeld> held, TSubject subject, Func<THeld, TSubject, IO<T>> effect, [CallerMemberName] string member = "") =>
        Session.Run(held.Traverse(present => effect(present, subject)).As().Map(static ran => ran.IsSome), failed: false, member);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Snapshots {
    public static NamedTable Table { get; } = new(nameof(Snapshots), StringComparer.OrdinalIgnoreCase) {
        Batches = false,
        Entries = Listed,
        Rename = static (doc, entry, name) => Ran(doc, (SnapshotName.Validated(entry.Name), SnapshotName.Validated(name))
            .Apply(static SnapshotChange (current, renamed) => new SnapshotChange.Rename(current, renamed)).As()),
        Delete = static (doc, entry) => Ran(doc, SnapshotName.Validated(entry.Name).Map(static SnapshotChange (held) => new SnapshotChange.Delete(held))),
        Hold = static (doc, _) =>
            from name in IO.lift(static () => SnapshotName.Validated(Guid.NewGuid().ToString()))
            from saved in new SnapshotChange.Save(name).Run(doc)
            select new NamedWrite(new SnapshotChange.Restore(name).Run(doc), new SnapshotChange.Delete(name).Run(doc)),
        Import = Some(NamedTable.Whole(static (doc, path) => Ran(doc, new SnapshotChange.Import(path)))),
    };

    private static IO<Seq<NamedEntry>> Listed(RhinoDoc doc) =>
        IO.lift(() => Conversions.Rows(doc.Snapshots.Names).Map(static name => new NamedEntry(Table, name, None)).Strict());

    internal static IO<NamedWrite> Ran(RhinoDoc doc, Fin<SnapshotChange> change) =>
        IO.lift(change).Bind(held => held.Run(doc)).Map(static _ => NamedWrite.Undoable);
}
