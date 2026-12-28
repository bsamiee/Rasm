using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallGeometry(string LayerName, string Mark) {
    public Seq<Step<Layer>> Style { get; init; }

    internal IO<int> Replace(RhinoDoc doc, Seq<(string Wall, Seq<(GeometryBase Shape, Action<ObjectAttributes> Drawn)> Parts)> walls)
        => from layer in Layers.Table.Put(doc, LayerName, Style)
           from earlier in walls.Map(static wall => wall.Wall).Distinct().Strict().MapM(wall => new ObjectTarget.UserString(Mark, Some(wall)).In(doc).Map(static found => found.Map(static part => part.Id).Strict()))
           let stale = earlier.Flatten().Strict()
           from cleared in unless(stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           from added in walls.MapM(wall => Added(doc, layer.Index, wall.Wall, wall.Parts))
           select added.Sum(identity);

    private IO<int> Added(RhinoDoc doc, int layer, string wall, Seq<(GeometryBase Shape, Action<ObjectAttributes> Drawn)> parts)
        => (from pairs in parts.MapM(part => use(doc.CreateDefaultAttributes).Bind(attributes => Calls.Accepted(() => {
            attributes.LayerIndex = layer;
            part.Drawn(attributes);
            return attributes.SetUserString(Mark, wall);
        }).Map(_ => new GeometryPair(part.Shape, Some(attributes)))))
            from added in ObjectEdits.Add(doc, pairs)
            select added.Count).Bracket();
}
