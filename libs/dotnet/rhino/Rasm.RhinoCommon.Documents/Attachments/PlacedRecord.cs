using System.Collections.Generic;
using System.ComponentModel;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacedValue<T>(PlacedObject Placed, Option<T> Kept, T Usual) {
    public T Value => Kept.IfNone(Usual);
}

internal sealed record Keeper(RhinoObject Object, Guid Name, string Place, Transform Placement, bool Open);

[Description("""
    Value kept for an object wherever it stands. For a piece inside a block it lies on the outermost instance, so each instance has its own and a copy takes it along.
    The outermost object that keeps one decides, then those further in, then the piece itself
    """)]
public sealed record PlacedRecord<T>(
    Func<RhinoObject, string, Fin<Option<T>>> Stored, Func<string, Option<T>, Step<ObjectAttributes>> Store, Func<Seq<Guid>, T> Usual) {
    [Description("Takes a value kept inside a block to where the piece stands in the model. Omit for one that holds no place")]
    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }

    internal Option<string> Name { get; init; }

    private sealed record Held(Seq<Keeper> Way, PlacedValue<T> Value);

    private sealed record Change(PlacedValue<T> Answer, Guid Owner, Seq<Step<ObjectAttributes>> Steps, Seq<(Guid Member, string Key, Step<ObjectAttributes> Step)> Inner);

    // --- [READS]

    public IO<Seq<PlacedValue<T>>> Read(Seq<PlacedObject> placed) => Found(placed).Map(static rows => rows.Map(static row => row.Value).Strict());

    private IO<Seq<Held>> Found(Seq<PlacedObject> placed)
        => PlacedRecord.Ways(placed, ways => placed.Map(piece => from way in ways(piece)
                                                                 from kept in First(piece, way)
                                                                 select new Held(way, new PlacedValue<T>(piece, kept, Usual(way.Map(static keeper => keeper.Name).Strict())))).Traverse(identity).As());

    private Fin<Option<T>> First(PlacedObject piece, Seq<Keeper> keepers)
        => keepers.Map(keeper => Kept(piece, keeper)).Find(static found => found.IsFail || found.Exists(static held => held.IsSome)).IfNone(static () => Option<T>.None);

    private Fin<Option<T>> Kept(PlacedObject piece, Keeper keeper)
        => Stored(keeper.Object, keeper.Place).Bind(found => Transformed.Filter(_ => found.IsSome).Match(
            Some: follow => from motion in Stand(keeper.Place).Match(Some: stand => PlacedRecord.Motion(piece, keeper, stand), None: () => Fin.Succ(keeper.Placement))
                            from value in motion.IsIdentity ? Fin.Succ(found) : found.Traverse(held => follow(held, motion)).As()
                            select value,
            None: () => Fin.Succ(found)));

    private Option<DictionaryCodec<Seq<Placed<Point3d>>>> Stand(string place)
        => Name.Filter(_ => place.Length > 0 && Transformed.IsSome).Map(name => DictionaryCodec.Placed<Point3d>($"{name}{place} Stand", 1));

    // --- [WRITES]

    [Description("Keeps what the change answers, and nothing for none. The rest of a block's instances stay as they are. Objects their mode or layer locks are left out of the answer")]
    public IO<Seq<PlacedValue<T>>> Edit(RhinoDoc doc, Seq<PlacedObject> placed, Func<PlacedValue<T>, Fin<Option<T>>> change, Option<ObjectModes> modes = default)
        => Written(doc, placed, modes, held =>
            from next in change(held.Value)
            from inside in First(held.Value.Placed, held.Way.Tail)
            let kept = next || inside.Map(_ => held.Value.Usual)
            select Changed(held, held.Value with { Kept = kept }, kept, kept.IsNone ? [] : held.Way.Tail.Filter(static keeper => keeper.Open)
                .Map(static keeper => (keeper.Object.Id, PlacedRecord.Name.Name, PlacedRecord.Name.Save<ObjectAttributes>(keeper.Name)))));

    [Description("Takes the value from every object on the way to a piece, its block's definition included, and answers what each piece had")]
    public IO<Seq<PlacedValue<T>>> Remove(RhinoDoc doc, Seq<PlacedObject> placed, Option<ObjectModes> modes = default)
        => Written(doc, placed, modes, held =>
            from inside in held.Way.Tail.Map(keeper => Stored(keeper.Object, keeper.Place).Map(found => (Keeper: keeper, Holds: found.IsSome))).Traverse(identity).As()
            let holding = inside.Filter(static row => row.Holds).Map(static row => row.Keeper).Strict()
            select Changed(held, held.Value, Conversions.Present(holding.Exists(static keeper => !keeper.Open), held.Value.Usual),
                holding.Filter(static keeper => keeper.Open).Map(keeper => (keeper.Object.Id, keeper.Place, Store(keeper.Place, None)))))
            .Map(static rows => rows.Filter(static row => row.Kept.IsSome).Strict());

    private Change Changed(Held held, PlacedValue<T> answer, Option<T> kept, Seq<(Guid Member, string Key, Step<ObjectAttributes> Step)> inner)
        => new(answer, held.Value.Placed.Owner.Id, Steps(held.Value.Placed, held.Way[0].Place, kept), inner.Strict());

    private Seq<Step<ObjectAttributes>> Steps(PlacedObject piece, string place, Option<T> value)
        => Seq(Store(place, value)) + Stand(place).Map(stand => stand.Edit<ObjectAttributes>(_ => Fin.Succ(value.Map(_ => Seq(PlacedRecord.Standing(piece)))))).ToSeq();

    private IO<Seq<PlacedValue<T>>> Written(RhinoDoc doc, Seq<PlacedObject> placed, Option<ObjectModes> modes, Func<Held, Fin<Change>> change)
        => from rows in Found(placed.Filter(static piece => !piece.Owner.IsReference).Strict())
           from changes in IO.lift(() => rows.Traverse(change).As()).OnMainThread
           from written in Commits.Write(doc,
               from done in PlacedRecord.Applied(doc, changes.Bind(static row => row.Steps.Map(step => (row.Owner, step))).Strict(), modes)
               let made = changes.Filter(row => done.Contains(row.Owner)).Strict()
               let inner = toSeq(made.Bind(static row => row.Inner).DistinctBy(static row => (row.Member, row.Key))).Map(static row => (row.Member, row.Step)).Strict()
               from passed in PlacedRecord.Applied(doc, inner, Some(ObjectModes.Ignored))
               select made.Map(static row => row.Answer).Strict())
           select written;

    // --- [EXPLODING]

    [Description("Steps that give each piece of an exploded instance what the instance kept for it, for Instances.Explode")]
    public IO<Func<PlacedObject, Seq<Step<ObjectAttributes>>>> Carried(RhinoDoc doc, ObjectTarget instances)
        => from found in instances.In(doc)
           from placed in Instances.Placed(found, static _ => BlockEntry.Keep | BlockEntry.Open)
           from rows in PlacedRecord.Ways(placed, ways => placed
               .Bind(static piece => toSeq(Enumerable.Range(1, piece.Within.Count)).Map(depth => (Piece: piece, Depth: depth)))
               .Traverse(row => ways(row.Piece).Bind(way => Carried(row.Piece, way, row.Depth))).As())
           let steps = rows.Flatten().ToLookup(static row => row.Path, static row => row.Step)
           select fun((PlacedObject piece) => toSeq(steps[piece.Path]).Strict());

    private Fin<Seq<(Seq<Guid> Path, Step<ObjectAttributes> Step)>> Carried(PlacedObject piece, Seq<Keeper> way, int depth)
        => First(piece, way.Take(depth)).Map(kept => kept.ToSeq().Bind(value => Steps(piece, way[depth].Place, Some(value)))
            .Map(step => (Path: piece.Path.Take(depth + 1).Strict(), Step: step)).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlacedRecord {

    // --- [STORES]

    public static PlacedRecord<T> Of<T>(DictionaryCodec<T> codec, Func<Seq<Guid>, T> usual) {
        return new((holder, place) => At(place).Read(holder), (place, value) => At(place).Edit<ObjectAttributes>(_ => Fin.Succ(value)), usual) {
            Transformed = codec.Transformed,
            Name = codec.Name,
        };

        DictionaryCodec<T> At(string place) => codec with { Name = codec.Name + place };
    }

    [Description("Keeps the value as user text, where a person can read and type it")]
    public static PlacedRecord<T> Text<T>(string key, Func<string, Fin<T>> read, Func<T, string> write, Func<Seq<Guid>, T> usual)
        => new(
            (holder, place) => Conversions.Present(holder.Attributes.GetUserString(key + place)).Traverse(read).As(),
            (place, value) => UserText.Staged<ObjectAttributes>(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key + place, value.Map(write))), static staged => staged),
            usual);

    // --- [NAMES]

    internal static DictionaryCodec<Guid> Name { get; } = DictionaryCodec.Json<Guid>("BlockMember", 1);

    [Description("""
        Id each member of a block had when something was first kept for it, or has now. Rhino gives a member a new id when its block is edited, and passes its attributes on.
        A member of a linked block goes by its id in the file, as Rhino gives it another one each time it loads the file again
        """)]
    internal static Fin<FrozenDictionary<Guid, Guid>> Names(InstanceDefinition definition)
        => Conversions.Rows(definition.GetObjects()).Traverse(static member => Name.Read(member)
            .Map(first => (member.Id, First: first, Filed: Filed(member).Value.Find(member.Id)))).As().Map(static members => {
                FrozenDictionary<Guid, Guid> bearers = members.Choose(static row => row.First.Map(first => (First: first, row.Id)))
                    .GroupBy(static row => row.First, static row => row.Id)
                    .ToFrozenDictionary(static named => named.Key, static named => named.Any(id => id == named.Key) ? named.Key : named.First());
                return members.ToFrozenDictionary(static row => row.Id, row => (row.First.Filter(first => bearers[first] == row.Id) || row.Filed).IfNone(row.Id));
            });

    private static Atom<HashMap<Guid, Guid>> Filed(RhinoObject member) => member.Document.RuntimeData.GetValue(typeof(PlacedRecord), static _ => Atom(HashMap<Guid, Guid>()));

    [Description("""
        Reads the ids the pieces of linked blocks have in their files, once for each time Rhino loaded one.
        While a file differs from what is loaded, its pieces go by the ids known so far
        """)]
    internal static IO<Unit> Load(Func<IEnumerable<InstanceDefinition>> blocks) {
        return IO.lift(() => toSeq(blocks().DistinctBy(static block => block.Id).Where(Unread)).Strict()).OnMainThread.Bind(static unread => unread.IterM(static (InstanceDefinition block) => (
                IO.lift(() => FilePath.From(block.SourceArchive)).Bind(path => Archives.Use(path,
                    model => IO.lift(() => Matched(model, block, Conversions.Rows(model.Objects).Filter(static item => !item.Attributes.IsInstanceDefinitionObject).Strict())).OnMainThread,
                    Some((File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.ObjectTable, File3dm.ObjectTypeFilter.Any))))
                | @catch(static error => !error.IsCancellation, static _ => IO.pure(Seq<(Guid Member, Guid Name)>())))
            .Bind(named => IO.lift(() => {
                Seq<(Guid Member, Guid Name)> known = (toSeq(block.GetObjectIds()).Map(static id => (Member: id, Name: id)) + named).Strict();
                _ = Filed(block.Object(0)).Swap(rows => rows.AddOrUpdateRange(known));
            }).OnMainThread)));

        static bool Unread(InstanceDefinition block)
            => block is { IsLinkedType: true, ObjectCount: > 0 } && !block.GetObjectIds().All(Filed(block.Object(0)).Value.ContainsKey)
                && block.ArchiveFileStatus is InstanceDefinitionArchiveFileStatus.LinkedFileIsUpToDate;

        static Seq<(Guid Member, Guid Name)> Matched(File3dm model, InstanceDefinition block, Seq<File3dmObject> stored) {
            Seq<RhinoObject> members = Conversions.Rows(block.GetObjects());
            Func<File3dmObject, bool> modeled = static item => item.Attributes.Space is not ActiveSpace.PageSpace;
            return Seq<Func<File3dmObject, bool>>(static _ => true, modeled, item => modeled(item) && Inner(item).ForAll(static inner => !inner.IsLinkedType))
                .Map(rule => stored.Filter(rule).Strict()).Find(rows => rows.Count == members.Count).IfNone([])
                .Zip(members).Bind(pair => Seq((Member: pair.Second.Id, Name: pair.First.Id)) + (pair.Second is InstanceObject { InstanceDefinition: { IsLinkedType: false } inner }
                    ? Matched(model, inner, Inner(pair.First).ToSeq().Bind(static found => toSeq(found.GetObjectIds())).Choose(id => Optional(model.Objects.FindId(id))).Strict())
                    : [])).Strict();

            Option<InstanceDefinitionGeometry> Inner(File3dmObject item)
                => Optional(item.Geometry as InstanceReferenceGeometry).Bind(placed => Optional(model.AllInstanceDefinitions.FindId(placed.ParentIdefId)));
        }
    }

    [Description("An object's id, or the id of a piece in one instance through copies and edits of the definition")]
    public static IO<Seq<Guid>> Ids(Seq<PlacedObject> pieces)
        => Ways<Guid>(pieces, way => pieces.Traverse(piece => way(piece).Map(static path => path is [var single] ? single.Name
            : ContentKeys.Of("PlacedObject", hash => path.Fold(hash, static (held, member) => held.Id(member.Name))).Id)).As());

    internal static IO<Seq<T>> Ways<T>(Seq<PlacedObject> placed, Func<Func<PlacedObject, Fin<Seq<Keeper>>>, Fin<Seq<T>>> read) {
        return Load(() => placed.Bind(static piece => piece.Within).DistinctBy(static outer => outer.RuntimeSerialNumber).Select(static outer => outer.InstanceDefinition).OfType<InstanceDefinition>())
            >> IO.lift(() => {
                Func<InstanceDefinition, Fin<FrozenDictionary<Guid, Guid>>> names = memoUnsafe<InstanceDefinition, Fin<FrozenDictionary<Guid, Guid>>>(Names);
                return read(piece => Way(names, piece, piece.Within.Scan(Transform.Identity, static (held, outer) => held * outer.InstanceXform).Strict()));
            }).OnMainThread;

        static Fin<Seq<Keeper>> Way(Func<InstanceDefinition, Fin<FrozenDictionary<Guid, Guid>>> names, PlacedObject placed, Seq<Transform> placements)
            => placed.Within.Zip(placed.Within.Tail.Map<RhinoObject>(static inner => inner).Add(placed.Object), (outer, member) =>
                    names(outer.InstanceDefinition).Bind(held => held.TryGetValue(member.Id, out Guid name) ? Fin.Succ(name) : Fault.Of(RhinoReason.Missing, member.Id))
                        .Map(name => (Object: member, Name: name, Open: !member.IsReference && outer.InstanceDefinition.UpdateType is not InstanceDefinitionUpdateType.Linked)))
                .Traverse(identity).As()
                .Map(inner => (Object: placed.Owner, Name: placed.Owner.Id, Open: !placed.Owner.IsReference).Cons(inner).Strict())
                .Map(way => way.Map((step, depth) => new Keeper(step.Object, step.Name, Place(way.Skip(depth + 1).Map(static inner => inner.Name).Strict()), placements[depth], step.Open)).Strict());

        static string Place(Seq<Guid> inner)
            => inner.IsEmpty ? "" : $" {ContentKeys.Of("PlacedObject", hash => inner.Fold(hash, static (held, name) => held.Id(name))).Id:N}";
    }

    // --- [PLACES]

    [Description("Axes a piece stands in, and its center in them")]
    internal static Placed<Point3d> Standing(PlacedObject piece) {
        Transform stand = piece.Object is InstanceObject block ? piece.Placement * block.InstanceXform : piece.Placement;
        Point3d center = piece.Placement * (RhinoObject.GetTightBoundingBox([piece.Object], out BoundingBox extent) ? extent.Center : Point3d.Origin);
        return new(stand * Point3d.Origin, stand * Vector3d.XAxis, stand * Vector3d.YAxis, stand * Vector3d.ZAxis, stand.TryGetInverse(out Transform back) ? back * center : Point3d.Origin);
    }

    [Description("""
        Takes what an object keeps for a piece inside it to where the piece stands now.
        A piece moved within its block since then takes it along. A new base point of the block moves neither
        """)]
    internal static Fin<Transform> Motion(PlacedObject piece, Keeper keeper, DictionaryCodec<Seq<Placed<Point3d>>> stand) {
        Placed<Point3d> now = Standing(piece);
        return stand.Read(keeper.Object).Bind(found => found.Bind(static rows => rows.Head)
            .Filter(prior => (keeper.Placement * (prior.ToModel * prior.Value)).DistanceTo(now.ToModel * now.Value) > piece.Owner.Document.ModelAbsoluteTolerance).Match(
                Some: prior => Fault.Unless(prior.ToModel.TryGetInverse(out Transform back), RhinoReason.Unsupported, (stand.Name, prior)).Map(_ => now.ToModel * back),
                None: () => Fin.Succ(keeper.Placement)));
    }

    // --- [WRITES]

    internal static IO<FrozenSet<Guid>> Applied(RhinoDoc doc, Seq<(Guid Object, Step<ObjectAttributes> Step)> steps, Option<ObjectModes> modes) {
        ILookup<Guid, Step<ObjectAttributes>> held = steps.ToLookup(static row => row.Object, static row => row.Step);
        return ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(held.Select(static row => row.Key)).Strict()), found => toSeq(held[found.Id]).Strict(), modes)
            .Map(static done => done.ToFrozenSet());
    }
}
