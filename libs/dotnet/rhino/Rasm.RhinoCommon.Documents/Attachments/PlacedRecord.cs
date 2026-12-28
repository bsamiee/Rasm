using System.ComponentModel;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.DocObjects;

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

    private sealed record Held(Seq<Keeper> Way, PlacedValue<T> Value);

    private sealed record Change(PlacedValue<T> Answer, Guid Owner, Step<ObjectAttributes> Step, Seq<(Guid Member, string Key, Step<ObjectAttributes> Step)> Inner);

    // --- [READS]

    public IO<Seq<PlacedValue<T>>> Read(Seq<PlacedObject> placed) => IO.lift(() => Found(placed).Map(static rows => rows.Map(static row => row.Value).Strict())).OnMainThread;

    private Fin<Seq<Held>> Found(Seq<PlacedObject> placed) {
        Func<PlacedObject, Fin<Seq<Keeper>>> ways = PlacedRecord.Ways();
        return placed.Map(piece => from way in ways(piece)
                                   from kept in First(way)
                                   select new Held(way, new PlacedValue<T>(piece, kept, Usual(way.Map(static keeper => keeper.Name).Strict())))).Traverse(identity).As();
    }

    private Fin<Option<T>> First(Seq<Keeper> keepers)
        => keepers.Map(Kept).Find(static found => found.IsFail || found.Exists(static held => held.IsSome)).IfNone(static () => Option<T>.None);

    private Fin<Option<T>> Kept(Keeper keeper)
        => Stored(keeper.Object, keeper.Place).Bind(found => Transformed.Filter(_ => !keeper.Placement.IsIdentity)
            .Match(Some: follow => found.Traverse(value => follow(value, keeper.Placement)).As(), None: () => Fin.Succ(found)));

    // --- [WRITES]

    [Description("Keeps what the change answers, and nothing for none. The rest of a block's instances stay as they are. Objects their mode or layer locks are left out of the answer")]
    public IO<Seq<PlacedValue<T>>> Edit(RhinoDoc doc, Seq<PlacedObject> placed, Func<PlacedValue<T>, Fin<Option<T>>> change, Option<ObjectModes> modes = default)
        => Written(doc, placed, modes, held =>
            from next in change(held.Value)
            from inside in First(held.Way.Tail)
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
        => new(answer, held.Value.Placed.Owner.Id, Store(held.Way[0].Place, kept), inner.Strict());

    private IO<Seq<PlacedValue<T>>> Written(RhinoDoc doc, Seq<PlacedObject> placed, Option<ObjectModes> modes, Func<Held, Fin<Change>> change)
        => (from changes in IO.lift(() => Found(placed.Filter(static piece => !piece.Owner.IsReference).Strict()).Bind(rows => rows.Traverse(change).As()))
            from written in Commits.Write(doc,
                from done in PlacedRecord.Applied(doc, changes.Map(static row => (row.Owner, row.Step)), modes)
                let made = changes.Filter(row => done.Contains(row.Owner)).Strict()
                let inner = toSeq(made.Bind(static row => row.Inner).DistinctBy(static row => (row.Member, row.Key))).Map(static row => (row.Member, row.Step)).Strict()
                from passed in PlacedRecord.Applied(doc, inner, Some(ObjectModes.Ignored))
                select made.Map(static row => row.Answer).Strict())
            select written).OnMainThread;

    // --- [EXPLODING]

    [Description("Steps that give each piece of an exploded instance what the instance kept for it, for Instances.Explode")]
    public IO<Func<PlacedObject, Seq<Step<ObjectAttributes>>>> Carried(RhinoDoc doc, ObjectTarget instances)
        => (from found in instances.In(doc)
            from placed in Instances.Placed(found, static _ => BlockEntry.Keep | BlockEntry.Open)
            from rows in IO.lift(() => Carried(placed))
            let steps = rows.ToLookup(static row => row.Path, static row => row.Step)
            select fun((PlacedObject piece) => toSeq(steps[piece.Path]).Strict())).OnMainThread;

    private Fin<Seq<(Seq<Guid> Path, Step<ObjectAttributes> Step)>> Carried(Seq<PlacedObject> placed) {
        Func<PlacedObject, Fin<Seq<Keeper>>> ways = PlacedRecord.Ways();
        return placed.Bind(static piece => toSeq(Enumerable.Range(1, piece.Within.Count)).Map(depth => (Piece: piece, Depth: depth)))
            .Traverse(row => ways(row.Piece).Bind(way => Carried(row.Piece, way, row.Depth))).As().Map(static rows => rows.Somes().Strict());
    }

    private Fin<Option<(Seq<Guid> Path, Step<ObjectAttributes> Step)>> Carried(PlacedObject piece, Seq<Keeper> way, int depth)
        => First(way.Take(depth)).Map(kept => kept.Map(value => (Path: piece.Path.Take(depth + 1).Strict(), Step: Store(way[depth].Place, Some(value)))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlacedRecord {

    // --- [STORES]

    public static PlacedRecord<T> Of<T>(DictionaryCodec<T> codec, Func<Seq<Guid>, T> usual) {
        return new((holder, place) => At(place).Read(holder), (place, value) => At(place).Edit<ObjectAttributes>(_ => Fin.Succ(value)), usual) {
            Transformed = codec.Transformed,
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

    [Description("Id each member of a block had when something was first kept for it, or has now. Rhino gives a member a new id when its block is edited, and passes its attributes on")]
    internal static Fin<FrozenDictionary<Guid, Guid>> Names(InstanceDefinition definition)
        => Conversions.Rows(definition.GetObjects()).Traverse(static member => Name.Read(member).Map(first => (member.Id, First: first))).As().Map(static members => {
            FrozenDictionary<Guid, Guid> bearers = members.Choose(static row => row.First.Map(first => (First: first, row.Id)))
                .GroupBy(static row => row.First, static row => row.Id)
                .ToFrozenDictionary(static named => named.Key, static named => named.Any(id => id == named.Key) ? named.Key : named.First());
            return members.ToFrozenDictionary(static row => row.Id, row => row.First.Filter(first => bearers[first] == row.Id).IfNone(row.Id));
        });

    internal static Func<PlacedObject, Fin<Seq<Keeper>>> Ways() {
        Func<InstanceDefinition, Fin<FrozenDictionary<Guid, Guid>>> names = memoUnsafe<InstanceDefinition, Fin<FrozenDictionary<Guid, Guid>>>(Names);
        return placed => Way(placed, placed.Within.Scan(Transform.Identity, static (held, outer) => held * outer.InstanceXform).Strict());

        Fin<Seq<Keeper>> Way(PlacedObject placed, Seq<Transform> placements) => placed.Within.Zip(placed.Within.Tail.Map<RhinoObject>(static inner => inner).Add(placed.Object), (outer, member) =>
                names(outer.InstanceDefinition).Bind(held => held.TryGetValue(member.Id, out Guid name) ? Fin.Succ(name) : Fault.Of(RhinoReason.Missing, member.Id))
                    .Map(name => (Object: member, Name: name, Open: !member.IsReference && outer.InstanceDefinition.UpdateType is not InstanceDefinitionUpdateType.Linked)))
            .Traverse(identity).As()
            .Map(inner => (Object: placed.Owner, Name: placed.Owner.Id, Open: !placed.Owner.IsReference).Cons(inner).Strict())
            .Map(static way => way.Map((step, depth) => new Keeper(step.Object, step.Name, Place(way.Skip(depth + 1).Map(static inner => inner.Name).Strict()), placements[depth], step.Open)).Strict());

        static string Place(Seq<Guid> inner)
            => inner.IsEmpty ? "" : $" {ContentKeys.Of(nameof(PlacedObject), hash => inner.Fold(hash, static (held, name) => held.Id(name))).Id:N}";
    }

    // --- [WRITES]

    internal static IO<FrozenSet<Guid>> Applied(RhinoDoc doc, Seq<(Guid Object, Step<ObjectAttributes> Step)> steps, Option<ObjectModes> modes) {
        ILookup<Guid, Step<ObjectAttributes>> held = steps.ToLookup(static row => row.Object, static row => row.Step);
        return ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(held.Select(static row => row.Key)).Strict()), found => toSeq(held[found.Id]).Strict(), modes)
            .Map(static done => done.ToFrozenSet());
    }
}
