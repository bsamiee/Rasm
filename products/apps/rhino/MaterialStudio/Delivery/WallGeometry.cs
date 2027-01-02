using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallPart(string Wall, GeometryBase Shape) {
    public Option<Func<ObjectAttributes, bool>> Drawn { get; init; }
    public Option<(string Name, Seq<Transform> Places)> Block { get; init; }
}

internal sealed record WallGeometry(string LayerName, string Mark) {
    public Seq<Step<Layer>> Style { get; init; }

    internal IO<int> Replace(RhinoDoc doc, Seq<string> walls, Seq<WallPart> made)
        => from layer in Layers.Table.Put(doc, LayerName, Style)
           let targets = walls.ToFrozenSet(StringComparer.Ordinal)
           from earlier in ObjectTarget.UserString(Mark).In(doc)
           let stale = earlier.Filter(part => Conversions.Present(part.Attributes.GetUserString(Mark)).Exists(targets.Contains)).Strict()
           let prior = toHashSet(stale.OfType<InstanceObject>().Select(static part => part.InstanceDefinition)
               .Where(definition => string.Equals(definition.Description, Mark, StringComparison.Ordinal)).Select(static definition => definition.Id))
           from cleared in unless(stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale.Map(static part => part.Id).Strict()), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           let groups = toSeq(made.Choose(part => part.Block.Map(block => (block.Name, block.Places, Part: part))).GroupBy(static row => row.Name, StringComparer.Ordinal)).Strict()
           from series in groups.MapM(block => toSeq(block).MapM(row => Tagged(doc, layer.Index, row.Part).Map(attributes => (row.Places, Attributes: attributes)))
               .Map(sets => new InstanceSeries(new DefinitionMetadata(block.Key) { Description = Mark }, block.First().Part.Shape, layer.Index, sets)))
           from placed in Instances.Place(doc, series)
           from added in toSeq(made.Filter(static part => part.Block.IsNone).GroupBy(static part => part.Wall, StringComparer.Ordinal)).MapM(wall => (
               from pairs in toSeq(wall).MapM(part => Tagged(doc, layer.Index, part).Map(attributes => new GeometryPair(part.Shape, Some(attributes))))
               from added in ObjectEdits.Add(doc, pairs)
               select added.Count).Bracket())
           from token in cancelToken
           from removed in unless(prior.IsEmpty, DefinitionGraph.Read(doc).Bind(graph =>
               graph.Removable(prior, [], token).IterM(id => Definitions.Remove(doc, id, Prune.Delete)))).As()
           select added.Sum(identity) + placed.Count;

    private IO<ObjectAttributes> Tagged(RhinoDoc doc, int layer, WallPart part)
        => from attributes in use(doc.CreateDefaultAttributes)
           from tagged in Calls.Accepted(() => {
               attributes.LayerIndex = layer;
               return attributes.SetUserString(Mark, part.Wall) && part.Drawn.ForAll(draw => draw(attributes));
           })
           select attributes;
}
