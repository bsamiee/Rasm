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

    internal IO<int> Replace(RhinoDoc doc, Seq<string> walls, Seq<(string Wall, Seq<(GeometryBase Shape, Option<Action<ObjectAttributes>> Drawn)> Parts)> made)
        => from layer in Layers.Table.Put(doc, LayerName, Style)
           from earlier in walls.Distinct().Strict().MapM(wall => ObjectTarget.UserString(Mark, Some(wall)).In(doc).Map(static found => found.Map(static part => part.Id).Strict()))
           let stale = earlier.Flatten().Strict()
           from cleared in unless(stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           from added in made.Filter(static wall => !wall.Parts.IsEmpty).Strict().MapM(wall => (
               from pairs in wall.Parts.MapM(part => use(doc.CreateDefaultAttributes).Bind(attributes => Calls.Accepted(() => {
                   attributes.LayerIndex = layer.Index;
                   _ = part.Drawn.Iter(drawn => drawn(attributes));
                   return attributes.SetUserString(Mark, wall.Wall);
               }).Map(_ => new GeometryPair(part.Shape, Some(attributes)))))
               from added in ObjectEdits.Add(doc, pairs)
               select added.Count).Bracket())
           select added.Sum(identity);
}
