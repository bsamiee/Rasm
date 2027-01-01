using System.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(PythonEngine))]
public sealed class InstancesTests {

    // --- [PLACEMENT]

    [Fact]
    public async Task PlacementRejectsAForeignDefinitionWithTheSameIndexAndName() {
        using Rhino.Geometry.Point original = new(new Point3d(2d, 3d, 5d));
        using Rhino.Geometry.Point other = new(new Point3d(7d, 11d, 13d));
        (int foreignIndex, int localIndex, Guid foreignId, Guid localId, Fin<Seq<Guid>> placement, int placed) = await RhinoHost.RunAsync(
            RhinoHost.Headless(source => RhinoHost.Headless(target =>
                from foreign in IO.lift(() => source.InstanceDefinitions[source.InstanceDefinitions.Add("Marker", "", Point3d.Origin, [original])])
                from local in IO.lift(() => target.InstanceDefinitions[target.InstanceDefinitions.Add(foreign.Name, "", Point3d.Origin, [other])])
                from attempt in Instances.Place(target, foreign.Id, [Transform.Identity]).Try().Run().As()
                select (foreign.Index, local.Index, foreign.Id, local.Id, attempt, local.GetReferences(0).Length))));

        Assert.Equal(foreignIndex, localIndex);
        Assert.NotEqual(foreignId, localId);
        Assert.Equal(foreignId, Assert.IsType<Guid>(Expect.FailedReason(placement, RhinoReason.Missing).Subject));
        Assert.Equal(0, placed);
    }

    [Fact]
    public async Task AnInvalidTransformAfterAValidPlacementLeavesNoInstanceBehind() {
        using Rhino.Geometry.Point point = new(Point3d.Origin);
        (Fin<Seq<Guid>> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from index in IO.lift(() => doc.InstanceDefinitions.Add("Pin", "", Point3d.Origin, [point]))
            let definition = doc.InstanceDefinitions[index]
            from result in Instances.Place(doc, definition.Id, [Transform.Identity, Transform.Unset]).Try().Run().As()
            select (result, definition.GetReferences(0).Length)));

        Assert.Equal(Some(1), Expect.FailedReason(result, RhinoReason.Invalid).Index);
        Assert.Equal(0, count);
    }

    // --- [PIECES]

    [Fact]
    public async Task PiecesInsideTwoBlocksStandLookAndCountAsRhinoTakesThemApart()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from bay in IO.lift(() => Glazed(doc))
            from pieces in Instances.Placed([bay])
            from styles in pieces.MapM(piece => piece.Attributes(doc))
            from compared in IO.lift(() => {
                bay.Explode(explodeNestedInstances: true, out RhinoObject[] objects, out ObjectAttributes[] attributes, out Transform[] places);
                Assert.Equal(objects.Select(static item => item.Id), pieces.Map(static piece => piece.Object.Id));
                Assert.Equal(places, pieces.Map(static piece => piece.Placement));
                Assert.Equal(attributes.Select(Look), styles.Map(Look));
                Assert.All(pieces, piece => Assert.Equal(piece.Object.Id, bay.SubObjectFromComponentIndex(piece.Part.IfNone(ComponentIndex.Unset)).Id));
                Assert.Equal(pieces.Count, pieces.Map(static piece => piece.Path).Distinct().Count);
            })
            select unit));

    private static InstanceObject Glazed(RhinoDoc doc) {
        using Brep frame = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 1, 0.1, 2).ToBrep());
        using Brep pane = Assert.IsType<Brep>(new BoundingBox(0.1, 0, 0.1, 0.9, 0.05, 1.9).ToBrep());
        using ObjectAttributes own = new() { ColorSource = ObjectColorSource.ColorFromObject, ObjectColor = Color.Brown };
        using ObjectAttributes follows = new() {
            ColorSource = ObjectColorSource.ColorFromParent, PlotColorSource = ObjectPlotColorSource.PlotColorFromParent, PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent,
            LinetypeSource = ObjectLinetypeSource.LinetypeFromParent, MaterialSource = ObjectMaterialSource.MaterialFromParent,
        };
        Guid window = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [frame, pane], [own, follows])].Id;
        using InstanceReferenceGeometry left = new(window, Transform.Translation(3, 0, 1));
        using InstanceReferenceGeometry right = new(window, Transform.Translation(6, 0, 1) * Transform.Rotation(0.5, Vector3d.YAxis, Point3d.Origin));
        int bay = doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [left, frame, right], [follows, own, own]);
        using ObjectAttributes placed = new() { LayerIndex = doc.Layers.Add(new Layer { Name = "North", Color = Color.Teal, PlotWeight = 0.7, IsLocked = true }), DisplayOrder = 3 };
        return Assert.IsType<InstanceObject>(doc.Objects.FindId(
            doc.Objects.AddInstanceObject(bay, Transform.Translation(0, 20, 0) * Transform.Mirror(Point3d.Origin, Vector3d.XAxis), placed)));
    }

    private static (ObjectColorSource, int, ObjectPlotColorSource, int, ObjectPlotWeightSource, double, ObjectLinetypeSource, int, ObjectMaterialSource, int, int) Look(ObjectAttributes held)
        => (held.ColorSource, held.ObjectColor.ToArgb(), held.PlotColorSource, held.PlotColor.ToArgb(), held.PlotWeightSource, held.PlotWeight,
            held.LinetypeSource, held.LinetypeIndex, held.MaterialSource, held.MaterialIndex, held.DisplayOrder);

    [Fact]
    public async Task ABlockAsksForItsOwnFieldsInEitherSpellingAndNotForThoseOfBlocksInside()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from block in IO.lift(() => {
                using TextEntity inner = TextEntity.Create("%<UserText(\"block\",\"Glass\",\"Glass\",\"Clear\")>%", Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d);
                using TextEntity outer = TextEntity.Create("%<BlockAttributeText(\"Mark\",\"Window mark\",\"W1\")>% %<UserText(\"block\",\"Fire\",\"Rating\",\"\")>%",
                    Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d);
                InstanceDefinition glazing = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Glazing", "", Point3d.Origin, [inner])];
                using InstanceReferenceGeometry nested = new(glazing.Id, Transform.Identity);
                return doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Tagged", "", Point3d.Origin, [outer, nested])];
            })
            from fields in block.AttributeFields
            from compared in IO.lift(() => Assert.Equal([("Mark", "Window mark", "W1"), ("Fire", "Rating", "")], fields.Map(static field => (field.Key, field.Prompt, field.DefaultValue))))
            select unit));

    // --- [EXPLOSION]

    [Fact]
    public async Task ExplodingOneLevelPreservesNestedWorldPlacement() {
        using Rhino.Geometry.Point mark = new(new Point3d(2d, 3d, 5d));
        Transform inner = Transform.Translation(7d, 11d, 13d);
        Transform outer = Transform.Translation(17d, 19d, 23d) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        (Guid childId, Guid definitionId, Point3d point, bool removed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from child in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Point", "", Point3d.Origin, [mark])])
             from nested in use(() => new InstanceReferenceGeometry(child.Id, inner))
             from parent in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Nested", "", Point3d.Origin, [nested])])
             let id = doc.Objects.AddInstanceObject(parent.Index, outer)
             from exploded in Instances.Explode(doc, new ObjectTarget.Ids([id]), nested: false, deleteInstances: true)
             let retained = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(exploded)))
             select (child.Id, retained.InstanceDefinition.Id, retained.InstanceXform * mark.Location, doc.Objects.FindId(id) is null)).Bracket()));

        Assert.Equal(childId, definitionId);
        Assert.True(removed);
        RhinoHost.PointsClose(outer * (inner * mark.Location), point, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public async Task ExplodingAMirroredSolidKeepsTheReflectedShellOutward() {
        using Brep box = Assert.IsType<Brep>(new Box(new BoundingBox(2d, 3d, 5d, 4d, 6d, 10d)).ToBrep());
        Transform reflection = Transform.Scale(Plane.WorldXY, -2d, 1d, 1d);
        (BrepSolidOrientation orientation, BoundingBox bounds, double volume) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Solid", "", Point3d.Origin, [box])])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(doc.Objects.AddInstanceObject(definition.Index, reflection)))
            from exploded in Instances.Explode(doc, new ObjectTarget.Ids([instance.Id]), nested: true, deleteInstances: false)
            let solid = Assert.IsType<Brep>(Assert.IsType<RhinoObject>(doc.Objects.FindId(Assert.Single(exploded)), exactMatch: false).Geometry)
            select (solid.SolidOrientation, solid.GetBoundingBox(accurate: true), solid.GetVolume())));

        Assert.Equal(BrepSolidOrientation.Outward, orientation);
        Assert.Equal(new Point3d(-8d, 3d, 5d), bounds.Min);
        Assert.Equal(new Point3d(-4d, 6d, 10d), bounds.Max);
        Assert.Equal(60d, volume, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExplodeLeavesBothDocumentsUnchangedWhenTheInstanceIsForeign() {
        using Rhino.Geometry.Point mark = new(Point3d.Origin);
        (Guid id, Fin<Seq<Guid>> result, bool present, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(source => RhinoHost.Headless(target =>
            from definition in IO.lift(() => source.InstanceDefinitions[source.InstanceDefinitions.Add("Marker", "", Point3d.Origin, [mark])])
            let id = source.Objects.AddInstanceObject(definition.Index, Transform.Identity)
            from attempt in Instances.Explode(target, new ObjectTarget.Ids([id]), nested: true, deleteInstances: true).Try().Run().As()
            select (id, attempt, source.Objects.FindId(id) is not null, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Assert.Equal(id, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
        Assert.True(present);
        Assert.Equal(0, placed);
    }
}
