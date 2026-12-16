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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Selection(
    Seq<(Guid Id, ObjectSelection State)> Objects, Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects, Seq<(Guid OwnerId, int Index)> Grips) {

    // --- [READS]

    public static Selection Empty { get; } = new([], [], []);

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
        })).Partition(static found => found is GripObject))
            .Map(static ((Seq<RhinoObject> Grips, Seq<RhinoObject> Objects) held) => new Selection(
                held.Objects.Map(static found => (found.Id, State: ObjectSelection.Of(found))).Filter(static row => row.State.On).Strict(),
                held.Objects.Bind(static found => Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component))).Strict(),
                toSeq(held.Grips.OfType<GripObject>()).Map(static grip => (grip.OwnerId, grip.Index)).Strict()))
            .OnMainThread;

    // --- [WRITES]

    public IO<Unit> Select(RhinoDoc doc, SelectionChange change)
        => (from resolved in IO.lift(() => Resolve(doc))
            from cleared in when(change.Clears, IO.lift(doc.Objects.UnselectAll).Map(unit)).As()
            let parts = change.Applied(ObjectSelection.Persistent)
            from objects in IO.lift(() => Products.Each(toSeq(Objects.GroupBy(row => change.Applied(row.State), static row => row.Id)), (batch, index) => {
                Guid[] ids = [.. batch.Distinct()];
                int count = doc.Objects.Select(ids, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect,
                    ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true);
                return Fault.Unless(count == ids.Length || ids.All(id => ObjectSelection.Of(resolved.Objects[id]) == batch.Key),
                    RhinoReason.Declined, (batch.Key, Accepted: count, Expected: ids.Length), index);
            }))
            from grips in IO.lift(() => {
                int count = doc.Objects.SelectGrips(resolved.Grips, parts.On, syncHighlight: true, parts.PersistentSelect);
                return Fault.Unless(count == resolved.Grips.Count || resolved.Grips.ForAll(grip => ObjectSelection.Of(grip).On == parts.On),
                    RhinoReason.Declined, (Grips, Accepted: count));
            })
            from components in IO.lift(() => Products.Each(SubObjects, (row, index) => {
                int answer = resolved.Objects[row.ObjectId].SelectSubObject(row.Component, parts.On, syncHighlight: true, parts.PersistentSelect);
                return Fault.Unless(answer == parts.Key, RhinoReason.Declined, (row.ObjectId, row.Component, answer), index);
            }))
            select unit).OnMainThread;

    private Fin<(FrozenDictionary<Guid, RhinoObject> Objects, Seq<GripObject> Grips)> Resolve(RhinoDoc doc) {
        Seq<Guid> ids = (Objects.Map(static row => row.Id) + SubObjects.Map(static row => row.ObjectId) + Grips.Map(static row => row.OwnerId)).Distinct();
        return Products.Each(ids, (id, index) => Conversions.Required(doc.Objects.FindId(id), index, id))
            .Bind(found => {
                FrozenDictionary<Guid, RhinoObject> owners = found.ToFrozenDictionary(static owner => owner.Id);
                FrozenDictionary<(Guid, int), GripObject> available = Grips.Map(static row => row.OwnerId).Distinct()
                    .Bind(id => Conversions.Rows(owners[id].GetGrips())).ToFrozenDictionary(static grip => (grip.OwnerId, grip.Index));
                return Products.Each(Grips, (key, index) => available.TryGetValue(key, out GripObject? grip)
                        ? Fin.Succ(grip)
                        : Fault.Of(RhinoReason.Missing, key, index))
                    .Map(grips => (owners, grips.Distinct()));
            });
    }

    public static IO<Unit> Highlight(RhinoDoc doc, Seq<(Guid ObjectId, ComponentIndex Component)> parts, bool active)
        => IO.lift(() => Products.Each(parts, (part, index) =>
            from owner in Conversions.Required(doc.Objects.FindId(part.ObjectId), index, subject: part.ObjectId)
            from highlighted in Fault.Unless(owner.HighlightSubObject(part.Component, active) == active, RhinoReason.Declined, part.Component, index)
            select unit)).Map(static _ => unit).OnMainThread;
}
