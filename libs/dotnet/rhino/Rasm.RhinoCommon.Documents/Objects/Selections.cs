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
                held.Objects.Bind(static found => toSeq(found.GetSelectedSubObjects()).Map(component => (found.Id, component))).Strict(),
                toSeq(held.Grips.OfType<GripObject>()).Map(static grip => (grip.OwnerId, grip.Index)).Strict()))
            .OnMainThread;

    // --- [WRITES]

    public IO<Unit> Select(RhinoDoc doc, SelectionChange change)
        => (from cleared in when(change.Clears, IO.lift(doc.Objects.UnselectAll).Map(static _ => unit)).As()
            let parts = change.Applied(ObjectSelection.Persistent)
            let wanted = toHashSet(Grips)
            from objects in IO.lift(() => toSeq(Objects.GroupBy(row => change.Applied(row.State), static row => row.Id)).Iter(batch => doc.Objects.Select(
                batch, batch.Key.On, syncHighlight: true, batch.Key.PersistentSelect, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true)))
            from grips in IO.lift(() => doc.Objects.SelectGrips(
                Grips.Map(static row => row.OwnerId).Distinct().Bind(owner => Conversions.Rows(doc.Objects.FindId(owner)?.GetGrips())).Filter(grip => wanted.Contains((grip.OwnerId, grip.Index))),
                parts.On, syncHighlight: true, parts.PersistentSelect))
            from components in IO.lift(() => Products.Each(SubObjects, Fin<Unit> ((Guid ObjectId, ComponentIndex Component) row, int index) =>
                from owner in Conversions.Required(doc.Objects.FindId(row.ObjectId), index, subject: row.ObjectId)
                let answer = owner.SelectSubObject(row.Component, parts.On, syncHighlight: true, parts.PersistentSelect)
                from applied in Fault.Unless(answer == parts.Key, RhinoReason.Declined, (row.Component, answer), index)
                select unit))
            select unit).OnMainThread;

    public static IO<Unit> Highlight(RhinoDoc doc, Seq<(Guid ObjectId, ComponentIndex Component)> parts, bool active)
        => IO.lift(() => Products.Each(parts, (part, index) =>
            from owner in Conversions.Required(doc.Objects.FindId(part.ObjectId), index, subject: part.ObjectId)
            from highlighted in Fault.Unless(owner.HighlightSubObject(part.Component, active) == active, RhinoReason.Declined, part.Component, index)
            select unit)).Map(static _ => unit).OnMainThread;
}
