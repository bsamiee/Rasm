using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallGeometry(string LayerName, string Mark) {
    public Seq<Step<Layer>> Style { get; init; }

    internal IO<int> Replace(RhinoDoc doc, Seq<string> walls, Seq<(string Wall, Seq<(GeometryBase Shape, Option<Action<ObjectAttributes>> Drawn)> Parts)> made)
        => from layer in Layers.Table.Put(doc, LayerName, Style)
           let targets = walls.ToFrozenSet(StringComparer.Ordinal)
           from earlier in ObjectTarget.UserString(Mark).In(doc)
           let stale = earlier.Filter(part => Conversions.Present(part.Attributes.GetUserString(Mark)).Exists(targets.Contains)).Map(static part => part.Id).Strict()
           from cleared in unless(stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           from added in made.Filter(static wall => !wall.Parts.IsEmpty).Strict().MapM(wall => (
               from pairs in wall.Parts.MapM(part => Tagged(doc, layer.Index, wall.Wall, part))
               from added in ObjectEdits.Add(doc, pairs)
               select added.Count).Bracket())
           select added.Sum(identity);

    private IO<GeometryPair> Tagged(RhinoDoc doc, int layer, string wall, (GeometryBase Shape, Option<Action<ObjectAttributes>> Drawn) part)
        => from attributes in use(doc.CreateDefaultAttributes)
           from tagged in Calls.Accepted(() => {
               attributes.LayerIndex = layer;
               _ = part.Drawn.Iter(drawn => drawn(attributes));
               return attributes.SetUserString(Mark, wall);
           })
           select new GeometryPair(part.Shape, Some(attributes));
}
