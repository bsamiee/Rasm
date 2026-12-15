using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentSelection {
    public Seq<(Guid Id, ObjectSelection State)> Objects { get; init; }

    public Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects { get; init; }

    public Seq<(Guid OwnerId, int Index)> Grips { get; init; }

    // --- [READS]

    public static IO<DocumentSelection> Read(RhinoDoc doc)
        => IO.lift(() => {
            (Seq<RhinoObject> grips, Seq<RhinoObject> objects) = Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                IncludeLights = true, IncludeGrips = true, IncludePhantoms = true, IncludeMarkups = true, ReferenceObjects = true, SelectedObjectsFilter = true, SubObjectSelected = true,
            })).Partition(static found => found is GripObject);
            return new DocumentSelection {
                Objects = objects.Map(static found => (found.Id, State: found.Selection)).Filter(static held => held.State.On).Strict(),
                SubObjects = objects.Bind(static found => toSeq(found.GetSelectedSubObjects()).Map(component => (found.Id, component))).Strict(),
                Grips = toSeq(grips.OfType<GripObject>()).Map(static grip => (grip.OwnerId, grip.Index)).Strict(),
            };
        });

    // --- [WRITES]

    public IO<Unit> Restore(RhinoDoc doc) => Clear(doc) >> Select(doc);

    public IO<Unit> Select(RhinoDoc doc) => Select(doc, static state => state);

    public IO<Unit> Unselect(RhinoDoc doc) => Select(doc, static _ => ObjectSelection.Unselected);

    public static IO<Unit> Clear(RhinoDoc doc) => IO.lift(doc.Objects.UnselectAll).Map(unit);

    private IO<Unit> Select(RhinoDoc doc, Func<ObjectSelection, ObjectSelection> change)
        => IO.lift(() => {
            ObjectSelection parts = change(ObjectSelection.Persistent);
            toSeq(Objects.GroupBy(held => change(held.State), static held => held.Id)).Iter(held => doc.Objects.Select(
                held, held.Key.On, syncHighlight: true, held.Key.PersistentSelect, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true));
            toSeq(SubObjects.GroupBy(static held => held.ObjectId, static held => held.Component)).Iter(owned => Optional(doc.Objects.FindId(owned.Key))
                .Iter(found => toSeq(owned).Iter(component => found.SelectSubObject(component, parts.On, syncHighlight: true, parts.PersistentSelect))));
            toSeq(Grips.GroupBy(static held => held.OwnerId, static held => held.Index)).Iter(owned => {
                HashSet<int> indices = toHashSet(owned);
                Conversions.Rows(doc.Objects.FindId(owned.Key)?.GetGrips()).Filter(grip => indices.Contains(grip.Index)).Iter(grip => grip.Select(
                    parts.On, syncHighlight: true, parts.PersistentSelect, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true));
            });
        });
}
