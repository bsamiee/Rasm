using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tests.Annotation;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<FieldEvaluation>]
public sealed class InstancesTests(Fixtures fixtures) {
    // --- [PLACEMENT]

    [Fact]
    public async Task PlacementRejectsAForeignDefinitionWithTheSameIndexAndName() {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point other = new(new Point3d(7d, 11d, 13d));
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
        using Point point = new(Point3d.Origin);
        (Fin<Seq<Guid>> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from index in IO.lift(() => doc.InstanceDefinitions.Add("Pin", "", Point3d.Origin, [point]))
            let definition = doc.InstanceDefinitions[index]
            from result in Instances.Place(doc, definition.Id, [Transform.Identity, Transform.Unset]).Try().Run().As()
            select (result, definition.GetReferences(0).Length)));

        Assert.Equal(Some(1), Expect.FailedReason(result, RhinoReason.Invalid).Index);
        Assert.Equal(0, count);
    }

    [Fact]
    public async Task AnInstanceOverrideSurvivesSavingAndReopening() {
        string path = await fixtures.PathAsync("Marker.3dm");
        const string Key = "Tag";
        const string Value = "D-27";
        string fieldCode = FieldFormulas.Text([FieldFormulas.Field(nameof(TextFields.UserText), "block", Key, "Door tag", "Unset")]);

        (Guid id, Guid definition) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from style in use(() => doc.DimStyles.Current)
            from text in use(Calls.Of(() => TextEntity.Create(fieldCode, Plane.WorldXY, style, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
            from block in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Door tag", "", Point3d.Origin, [text])])
            from placed in Instances.Place(doc, block.Id, [Transform.Translation(7d, 11d, 13d)], HashMap((Key, Value)))
            from saved in RhinoHost.Write(doc, path)
            select (Assert.Single(placed), block.Id)));

        using File3dm model = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject archived = Assert.IsType<File3dmObject>(model.Objects.FindId(id));
        InstanceReferenceGeometry reference = Assert.IsType<InstanceReferenceGeometry>(archived.Geometry);
        Assert.Equal(definition, reference.ParentIdefId);
        Assert.Equal(Value, archived.Attributes.GetUserString(Key));
    }

    // --- [EXPLOSION]

    [Fact]
    public async Task ExplodingOneLevelPreservesNestedWorldPlacement() {
        using Point mark = new(new Point3d(2d, 3d, 5d));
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
        using Brep box = new Box(new BoundingBox(2d, 3d, 5d, 4d, 6d, 10d)).ToBrep();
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
        using Point mark = new(Point3d.Origin);
        (Guid id, Fin<Seq<Guid>> result, bool present, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(source => RhinoHost.Headless(target =>
            from definition in IO.lift(() => source.InstanceDefinitions[source.InstanceDefinitions.Add("Marker", "", Point3d.Origin, [mark])])
            let id = source.Objects.AddInstanceObject(definition.Index, Transform.Identity)
            from attempt in Instances.Explode(target, new ObjectTarget.Ids([id]), nested: true, deleteInstances: true).Try().Run().As()
            select (id, attempt, source.Objects.FindId(id) is not null, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Fault<RhinoReason> fault = result.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Missing, fault.Reason);
        Assert.Equal(id, Assert.IsType<Guid>(fault.Subject));
        Assert.True(present);
        Assert.Equal(0, placed);
    }
}
