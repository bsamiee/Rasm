using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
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

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SelectionChange {
    public static readonly SelectionChange Added = new(selects: true, clears: false);
    public static readonly SelectionChange Removed = new(selects: false, clears: false);
    public static readonly SelectionChange Replaced = new(selects: true, clears: true);

    public bool Selects { get; }

    public bool Clears { get; }

    internal ObjectSelection Applied(ObjectSelection held) => Selects ? held : ObjectSelection.Unselected;
}

public sealed record Selection(
    Seq<(Guid Id, ObjectSelection State)> Objects, Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects, Seq<GripReference> Grips) {
    public HashMap<(Guid ObjectId, ComponentIndex Component), ObjectSelection> SubObjectStates { get; init; }

    public HashMap<GripReference, ObjectSelection> GripStates { get; init; }

    public static Selection Empty { get; } = new([], [], []);

    // --- [FACTORIES]

    public static Selection OfObjects(Seq<Guid> ids, ObjectSelection? state = null)
        => new(ids.Distinct().Map(id => (id, state ?? ObjectSelection.Persistent)).Strict(), [], []);

    public static IO<Selection> Of(RhinoDoc doc, ObjectTarget target)
        => target.In(doc).Map(static rows => OfObjects(rows.Filter(static row => row is not GripObject).Map(static row => row.Id)) with {
            Grips = rows.Choose(static row => row is GripObject grip ? GripReference.Of(grip) : None).Strict(),
        });

    public static Selection OfPlaced(Seq<PlacedObject> pieces, ObjectSelection? state = null)
        => Of(
            OfObjects(pieces.Filter(static piece => piece.Part.IsNone).Map(static piece => piece.Object.Id), state).Objects,
            pieces.Choose(piece => piece.Part.Map(part => (piece.Owner.Id, part, state ?? ObjectSelection.Persistent))).Distinct().Strict(), []);

    public static Selection Of(
        Seq<(Guid Id, ObjectSelection State)> objects,
        Seq<(Guid ObjectId, ComponentIndex Component, ObjectSelection State)> subObjects,
        Seq<(GripReference Grip, ObjectSelection State)> grips)
        => new(
            objects,
            subObjects.Map(static row => (row.ObjectId, row.Component)).Strict(),
            grips.Map(static row => row.Grip).Strict()) {
            SubObjectStates = toHashMap(subObjects.Map(static row => ((row.ObjectId, row.Component), row.State))),
            GripStates = toHashMap(grips.Map(static row => (row.Grip, row.State))),
        };

    // --- [READS]

    public static IO<Selection> Read(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            HiddenObjects = true,
            LockedObjects = true,
            IncludeLights = true,
            IncludeGrips = true,
            IncludePhantoms = true,
            IncludeMarkups = true,
            ReferenceObjects = true,
            SelectedObjectsFilter = true,
            SubObjectSelected = true,
            UseFastSelection = true,
        }))).Map(static rows => Of(rows)).OnMainThread;

    public static Selection Of(Seq<RhinoObject> rows, bool subObjects = true) {
        Seq<RhinoObject> objects = rows.Filter(static found => found is not GripObject).Strict();
        return Of(
            objects.Map(static found => (found.Id, State: ObjectSelection.Of(found))).Filter(static row => row.State.On).Strict(),
            subObjects ? objects.Bind(static found => Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component, ObjectSelection.Selected))).Strict() : [],
            rows.Choose(static found => found is GripObject grip ? GripReference.Of(grip).Map(reference => (reference, State: ObjectSelection.Of(grip))) : None)
                .Filter(static row => row.State.On).Strict());
    }

    public static IO<(bool Any, bool ReferenceObject, bool ReferenceBlock)> Any(RhinoDoc doc)
        => IO.lift(() => (doc.Objects.AnySelectedObjects(out bool referenceObject, out bool referenceBlock), referenceObject, referenceBlock)).OnMainThread;

    public static IO<int> Count(RhinoDoc doc, bool checkSubObjects = false)
        => IO.lift(() => checked((int)doc.Objects.GetSelectedObjectCount(checkSubObjects))).OnMainThread;

    public static IO<ObjectType> Types(RhinoDoc doc)
        => IO.lift(doc.Objects.GetSelectedObjectTypes).OnMainThread;

    // --- [WRITES]

    public IO<Unit> Select(RhinoDoc doc, SelectionChange change)
        => (from resolved in IO.lift(() => Resolve(doc))
            from prior in Read(doc)
            from applied in IO.lift(() => Applied(doc, change, resolved))
                | @catch(error => IO.lift(() => prior.Resolve(doc).Bind(held => prior.Applied(doc, SelectionChange.Replaced, held)))
                    .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Unit>(error))
            select applied).OnMainThread;

    private Fin<Unit> Applied(
        RhinoDoc doc, SelectionChange change, (FrozenDictionary<Guid, RhinoObject> Objects, Seq<(GripReference Reference, GripObject Grip)> Grips) resolved) {
        if (change.Clears) _ = doc.Objects.UnselectAll();
        return (
            Batched(Objects.Distinct().Map(row => (row.State, resolved.Objects[row.Id])), (rows, state) => doc.Objects.Select(
                rows.Map(static row => row.Id), state.On, syncHighlight: true, state.PersistentSelect, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true)),
            Batched(resolved.Grips.Map(row => (GripStates.Find(row.Reference).IfNone(ObjectSelection.Persistent), row.Grip)), (rows, state) => doc.Objects.SelectGrips(
                rows, state.On, syncHighlight: true, state.PersistentSelect)),
            Calls.Each(SubObjects, (row, index) => {
                ObjectSelection wanted = change.Applied(SubObjectStates.Find(row).IfNone(ObjectSelection.Persistent));
                int answer = resolved.Objects[row.ObjectId].SelectSubObject(row.Component, wanted.On, syncHighlight: true, wanted.PersistentSelect);
                return Fault.Unless(answer == wanted.Key || (wanted.On && answer > 0), RhinoReason.Declined, (row.ObjectId, row.Component, answer), index);
            })).Apply(static (_, _, _) => unit).As();

        Fin<Seq<Unit>> Batched<T>(Seq<(ObjectSelection State, T Row)> rows, Func<Seq<T>, ObjectSelection, int> select) where T : RhinoObject
            => Calls.Each(toSeq(rows.GroupBy(row => change.Applied(row.State), static row => row.Row)).Strict(), (batch, index) => {
                Seq<T> wanted = toSeq(batch).Strict();
                int count = select(wanted, batch.Key);
                return Fault.Unless(count == wanted.Count || wanted.ForAll(row => ObjectSelection.Of(row) == batch.Key), RhinoReason.Declined, (batch.Key, Accepted: count, Expected: wanted.Count), index);
            });
    }

    private Fin<(FrozenDictionary<Guid, RhinoObject> Objects, Seq<(GripReference Reference, GripObject Grip)> Grips)> Resolve(RhinoDoc doc) {
        Seq<Guid> gripOwners = Grips.Map(static row => row.OwnerId).Distinct();
        Seq<Guid> ids = (Objects.Map(static row => row.Id) + SubObjects.Map(static row => row.ObjectId) + gripOwners).Distinct();
        return from found in Calls.Each(ids, (id, index) => Conversions.Required(doc.Objects.FindId(id), index, id))
               let owners = found.ToFrozenDictionary(static owner => owner.Id)
               from grips in GripReference.Resolve(Grips, gripOwners.Map(id => owners[id]))
               select (owners, grips);
    }

    public static IO<Selection> Invert(RhinoDoc doc, Option<ObjectTarget> scope = default)
        => (from candidates in scope.IfNone(static () => new ObjectTarget.All(new ObjectEnumeratorSettings {
            NormalObjects = true,
            LockedObjects = false,
            HiddenObjects = false,
            ReferenceObjects = true,
            IncludeLights = true,
            IncludeMarkups = true,
        })).In(doc)
            let next = OfObjects(candidates.Filter(static found => found.IsSelected(checkSubObjects: false) is 0).Map(static found => found.Id))
            from applied in next.Select(doc, SelectionChange.Replaced)
            select next).OnMainThread;

    public static IO<Unit> Highlight(RhinoDoc doc, Seq<(Guid ObjectId, ComponentIndex Component)> parts, bool active)
        => IO.lift(() => Calls.Each(parts, (part, index) =>
            from owner in Conversions.Required(doc.Objects.FindId(part.ObjectId), index, subject: part.ObjectId)
            from highlighted in Fault.Unless(owner.HighlightSubObject(part.Component, active) == active, RhinoReason.Declined, part.Component, index)
            select unit)).Map(static _ => unit).OnMainThread;

    public static IO<Seq<Guid>> Highlight(RhinoDoc doc, ObjectTarget target, bool active)
        => target.Each(doc, found => found.Highlight(active) == active);

    // --- [REFERENCES]

    internal IO<T> Referenced<T>(RhinoDoc doc, Func<Seq<ObjRef>, IO<T>> use)
        => (from resolved in IO.lift(() => Resolve(doc))
            from whole in Scopes.Acquired(IO.lift(() => Objects.Map(static row => row.Id).Distinct().Map(id => new ObjRef(doc, id)).Strict()))
            from parts in Scopes.Acquired(IO.lift(() => SubObjects.Distinct().Map(row => new ObjRef(doc, row.ObjectId, row.Component)).Strict()))
            from valid in IO.lift(() => Calls.Each(parts, static (part, index) =>
                Fault.Unless(!part.GeometryComponentIndex.IsUnset() && part.Geometry() is not null, RhinoReason.Invalid, (part.ObjectId, part.GeometryComponentIndex), index)))
            from grips in Scopes.Acquired(IO.lift(() => resolved.Grips.Map(static row => new ObjRef(row.Grip)).Strict()))
            from done in use((whole + parts + grips).Strict())
            select done).Bracket();
}
