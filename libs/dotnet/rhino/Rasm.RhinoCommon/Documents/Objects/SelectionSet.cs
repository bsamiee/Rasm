using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ObjectSelection {
    public static readonly ObjectSelection Unselected = new(0, on: false, persistentSelect: false);
    public static readonly ObjectSelection Selected = new(1, on: true, persistentSelect: false);
    public static readonly ObjectSelection Persistent = new(2, on: true, persistentSelect: true);

    public bool On { get; }
    public bool PersistentSelect { get; }

    public static ObjectSelection Of(RhinoObject found) => Get(found.IsSelected(checkSubObjects: false));
}

public sealed record SelectionSet(
    Seq<(Guid Id, ObjectSelection State)> Objects, Seq<(Guid ObjectId, ComponentIndex Component, ObjectSelection State)> SubObjects,
    Seq<(GripReference Grip, ObjectSelection State)> Grips) {
    public static SelectionSet Empty { get; } = new([], [], []);

    internal (HashSet<Guid> Objects, HashSet<(Guid ObjectId, ComponentIndex Component)> SubObjects, HashSet<GripReference> Grips) Members
        => (toHashSet(Objects.Map(static row => row.Id)), toHashSet(SubObjects.Map(static row => (row.ObjectId, row.Component))), toHashSet(Grips.Map(static row => row.Grip)));

    public static SelectionSet OfObjects(Seq<Guid> ids, ObjectSelection? state = null)
        => new(ids.Distinct().Map(id => (id, state ?? ObjectSelection.Persistent)).Strict(), [], []);

    public static IO<SelectionSet> Of(RhinoDoc doc, ObjectTarget target, ObjectSelection? state = null)
        => target.Placed(doc).Map(pieces => OfPlaced(pieces, state)).OnMainThread;

    public static SelectionSet OfPlaced(Seq<PlacedObject> pieces, ObjectSelection? state = null)
        => From(pieces.Choose(static piece => piece.Object is GripObject grip
            ? GripReference.Of(grip).Map(found => (grip.OwnerId, Option<ComponentIndex>.None, Some(found)))
            : Some((piece.Owner.Id, piece.Part, Option<GripReference>.None))).Strict(), state ?? ObjectSelection.Persistent);

    private static SelectionSet From(Seq<(Guid Id, Option<ComponentIndex> Part, Option<GripReference> Grip)> rows, ObjectSelection state)
        => new(
            rows.Filter(static row => row.Grip.IsNone && row.Part.IsNone).Map(row => (row.Id, state)).Distinct().Strict(),
            rows.Choose(row => row.Part.Map(part => (row.Id, part, state))).Distinct().Strict(),
            rows.Choose(row => row.Grip.Map(grip => (grip, state))).Distinct().Strict());

    private Fin<(FrozenDictionary<Guid, RhinoObject> Objects, Seq<(GripReference Reference, GripObject Grip)> Grips)> Resolve(RhinoDoc doc)
        => GripReference.Resolve(doc, Grips.Map(static row => row.Grip), Objects.Map(static row => row.Id) + SubObjects.Map(static row => row.ObjectId));

    // --- [READS]

    public static IO<SelectionSet> Previous(RhinoDoc doc) => History(() => doc.Objects.GetPreviousSelection());
    public static IO<SelectionSet> LastChanged(RhinoDoc doc) => History(() => doc.Objects.GetLastChanged());

    private static IO<SelectionSet> History(Func<ObjRef[]> read)
        => Scopes.Acquired(Calls.Many(read, minimum: 0)).Bind(static rows => Of(rows)).Bracket().OnMainThread;

    public static IO<SelectionSet> Of(Seq<ObjRef> references, ObjectSelection? state = null)
        => IO.lift(() => Calls.Each(references, static (row, index) => row.Object() switch {
            GripObject grip => GripReference.Of(grip).ToFin(Fault.Of(RhinoReason.Missing, grip.OwnerId, index))
                .Map(found => (Id: grip.OwnerId, Part: Option<ComponentIndex>.None, Grip: Some(found))),
            _ => Conversions.Required(Conversions.Present(row.ObjectId), index, row.RuntimeSerialNumber)
                .Map(id => (Id: id, Part: Conversions.Present(row.GeometryComponentIndex), Grip: Option<GripReference>.None)),
        }).Map(rows => From(rows, state ?? ObjectSelection.Persistent))).OnMainThread;

    public static IO<SelectionSet> Read(RhinoDoc doc)
        => new ObjectTarget.Selected(GripTargets.Grips, IncludeSubObjects: true, UseFastSelection: true) { IncludeInactive = true }
            .In(doc).Map(static rows => Of(rows)).OnMainThread;

    public static SelectionSet Of(Seq<RhinoObject> rows, bool subObjects = true) {
        Seq<RhinoObject> objects = rows.Filter(static found => found is not GripObject).Strict();
        return new(
            objects.Map(static found => (found.Id, State: ObjectSelection.Of(found))).Filter(static row => row.State.On).Strict(),
            subObjects ? objects.Bind(static found => Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component, ObjectSelection.Selected))).Strict() : [],
            rows.Choose(static found => found is GripObject grip ? GripReference.Of(grip).Map(reference => (reference, State: ObjectSelection.Of(grip))) : None)
                .Filter(static row => row.State.On).Strict());
    }

    internal IO<T> Referenced<T>(RhinoDoc doc, Func<Seq<ObjRef>, IO<T>> apply)
        => (from resolved in IO.lift(() => Resolve(doc))
            from whole in Objects.Map(static row => row.Id).Distinct().MapM(id => use(() => new ObjRef(doc, id)))
            from parts in SubObjects.Distinct().MapM(row => use(() => new ObjRef(doc, row.ObjectId, row.Component)))
            from valid in IO.lift(() => Calls.Each(parts, static (part, index) =>
                Fault.Unless(!part.GeometryComponentIndex.IsUnset() && part.Geometry() is not null, RhinoReason.Invalid, (part.ObjectId, part.GeometryComponentIndex), index)))
            from grips in resolved.Grips.MapM(static row => use(() => new ObjRef(row.Grip)))
            from done in apply((whole + parts + grips).Strict())
            select done).Bracket().OnMainThread;

    // --- [WRITES]

    public IO<Unit> Select(RhinoDoc doc, SelectionChange change, Option<ObjectModes> modes = default, bool syncHighlight = true)
        => (from resolved in IO.lift(() => Resolve(doc))
            from prior in Read(doc)
            from applied in IO.lift(() => Applied(doc, change, resolved, modes.IfNone(ObjectModes.Ignored), syncHighlight)).Ensuring(outcome => outcome.IsFail
                ? IO.lift(() => prior.Resolve(doc).Bind(held => prior.Applied(doc, SelectionChange.Replace, held, ObjectModes.Ignored, syncHighlight)))
                : unitIO)
            select applied).OnMainThread;

    private Fin<Unit> Applied(
        RhinoDoc doc, SelectionChange change, (FrozenDictionary<Guid, RhinoObject> Objects, Seq<(GripReference Reference, GripObject Grip)> Grips) resolved,
        ObjectModes modes, bool syncHighlight) {
        FrozenDictionary<GripReference, ObjectSelection> grips = Grips.DistinctBy(static row => row.Grip).ToFrozenDictionary(static row => row.Grip, static row => row.State);
        if (change == SelectionChange.Replace) _ = doc.Objects.UnselectAll();
        return (
            Batched(Objects.Distinct().Map(row => (row.State, resolved.Objects[row.Id])), (rows, state) => doc.Objects.Select(
                rows.Map(static row => row.Id), state.On, syncHighlight, state.PersistentSelect, ignoreGripsState: modes.Ignores, ignoreLayerLocking: modes.Ignores, ignoreLayerVisibility: modes.Ignores)),
            Batched(resolved.Grips.Map(row => (grips[row.Reference], row.Grip)), (rows, state) => doc.Objects.SelectGrips(
                rows, state.On, syncHighlight, state.PersistentSelect)),
            Calls.Each(SubObjects, (row, index) => {
                RhinoObject owner = resolved.Objects[row.ObjectId];
                ObjectSelection wanted = Wanted(row.State, () => owner.IsSubObjectSelected(row.Component));
                int answer = owner.SelectSubObject(row.Component, wanted.On, syncHighlight, wanted.PersistentSelect);
                return Fault.Unless(answer == wanted.Key || (wanted.On && answer > 0), RhinoReason.Declined, (row.ObjectId, row.Component, answer), index);
            })).Apply(static (_, _, _) => unit).As();

        ObjectSelection Wanted(ObjectSelection stated, Func<bool> selected)
            => change == SelectionChange.Exclude || (change == SelectionChange.Toggle && selected()) ? ObjectSelection.Unselected : stated;

        Fin<Seq<Unit>> Batched<T>(Seq<(ObjectSelection State, T Row)> rows, Func<Seq<T>, ObjectSelection, int> select) where T : RhinoObject
            => Calls.Each(toSeq(rows.GroupBy(row => Wanted(row.State, () => ObjectSelection.Of(row.Row).On), static row => row.Row)).Strict(), (batch, index) => {
                Seq<T> wanted = toSeq(batch).Strict();
                int count = select(wanted, batch.Key);
                return Fault.Unless(count == wanted.Count || wanted.ForAll(row => ObjectSelection.Of(row) == batch.Key), RhinoReason.Declined, (batch.Key, Accepted: count, Expected: wanted.Count), index);
            });
    }

    public static IO<SelectionSet> Invert(RhinoDoc doc, Option<ObjectTarget> scope = default)
        => (from candidates in scope.IfNone(static () => new ObjectTarget.All(new ObjectEnumeratorSettings {
            NormalObjects = true,
            LockedObjects = false,
            HiddenObjects = false,
            ReferenceObjects = true,
            IncludeLights = true,
            IncludeMarkups = true,
        })).In(doc)
            let next = OfObjects(candidates.Filter(static found => found.IsSelected(checkSubObjects: false) is 0).Map(static found => found.Id))
            from applied in next.Select(doc, SelectionChange.Replace)
            select next).OnMainThread;
}
