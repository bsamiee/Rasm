using Rasm.RhinoCommon.Documents.Tests.Annotation;
using CsCheck;
#if !WINDOWS
using System.Runtime.Versioning;
#endif
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

[Collection<FieldEvaluation>]
public sealed class InstancesTests(Fixtures fixtures) {
    [Fact]
    public async Task PlacementAndPreviewRejectAForeignDefinitionEvenWhenItsIndexAndNameMatch() {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point other = new(new Point3d(7d, 11d, 13d));
        (int foreignIndex, int localIndex, Guid foreignId, Guid localId, Fin<Seq<Guid>> placement, Fin<Unit> preview, int placed) = await RhinoHost.RunAsync(
            RhinoHost.Headless(source => RhinoHost.Headless(target =>
                from foreign in IO.lift(() => source.InstanceDefinitions[source.InstanceDefinitions.Add("Marker", "", Point3d.Origin, [original])])
                from local in IO.lift(() => target.InstanceDefinitions[target.InstanceDefinitions.Add(foreign.Name, "", Point3d.Origin, [other])])
                from attempt in Instances.Place(target, foreign.Id, [Transform.Identity]).Try().Run().As()
                from shown in use(foreign.Preview(target, Guid.Empty, default, default, decorations: false, new(24, 24))).Map(unit).Bracket().Try().Run().As()
                select (foreign.Index, local.Index, foreign.Id, local.Id, attempt, shown, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Assert.Equal(foreignIndex, localIndex);
        Assert.NotEqual(foreignId, localId);
        Assert.Equal(foreignId, Assert.IsType<Guid>(Expect.FailedReason(placement, RhinoReason.Missing).Subject));
        Assert.Equal(foreignId, Assert.IsType<Guid>(Expect.FailedReason(preview, RhinoReason.Missing).Subject));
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
    public async Task BlockAttributeAndPlacementSurviveArchiveAndRedo() {
        string path = await fixtures.PathAsync("Marker.3dm");
        const string Key = "Tag";
        const string Value = "D-27";
        string fieldCode = FieldFormulas.Text([FieldFormulas.Field(nameof(TextFields.UserText), "block", Key, "Door tag", "Unset")]);

        (Guid id, Guid definition, string field, bool undone, Point3d redo, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from engine in FieldEvaluation.Load
             from style in use(() => doc.DimStyles.Current)
             from text in use(Products.Of(() => TextEntity.Create(fieldCode, Plane.WorldXY, style, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
             from block in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Door tag", "", Point3d.Origin, [text])])
             from placed in Commits.Commit(doc, "Place marker",
                 Instances.Place(doc, block.Id, [Transform.Translation(7d, 11d, 13d)], HashMap((Key, Value))), Some<Redraw>(new Redraw.Silent()))
             let id = Assert.Single(placed.Value)
             let live = Assert.IsType<InstanceObject>(doc.Objects.FindId(id))
             from fields in live.AttributeFields()
             from saved in RhinoHost.Write(doc, path)
             from reverted in UndoRecords.Undo(doc)
             let undone = doc.Objects.FindId(id) is null
             from restored in UndoRecords.Redo(doc)
             let position = Assert.IsType<InstanceObject>(doc.Objects.FindId(id)).InsertionPoint
             select (id, block.Id, Assert.Single(fields).Value, undone, position, RhinoHost.Audit(doc))).Bracket()));

        Assert.Equal(Value, field);
        Assert.True(undone);
        Point3d expected = new(7d, 11d, 13d);
        RhinoHost.PointsClose(expected, redo, RhinoMath.ZeroTolerance);
        Assert.True(audit.Valid, audit.Log);
        using File3dm model = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject archived = Assert.IsType<File3dmObject>(model.Objects.FindId(id));
        InstanceReferenceGeometry reference = Assert.IsType<InstanceReferenceGeometry>(archived.Geometry);
        Assert.Equal((definition, expected, Value), (reference.ParentIdefId, reference.Xform * Point3d.Origin, archived.Attributes.GetUserString(Key)));
    }

    [Fact]
    public async Task ExplodeKeepsANestedInstanceAtTheSameWorldPosition() {
        using Point mark = new(new Point3d(2d, 3d, 5d));
        Transform inner = Transform.Translation(7d, 11d, 13d);
        Transform outer = Transform.Translation(17d, 19d, 23d) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        (Guid childId, Guid definitionId, Point3d point, bool removed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from child in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Point", "", Point3d.Origin, [mark])])
             from nested in use(() => new InstanceReferenceGeometry(child.Id, inner))
             from parent in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Nested", "", Point3d.Origin, [nested])])
             from placed in Instances.Place(doc, parent.Id, [outer])
             let id = Assert.Single(placed)
             from exploded in Instances.Explode(doc, new ObjectTarget.Ids([id]), nested: false, deleteInstances: true)
             let retained = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(exploded)))
             select (child.Id, retained.InstanceDefinition.Id, retained.InstanceXform * mark.Location, doc.Objects.FindId(id) is null)).Bracket()));

        Assert.Equal(childId, definitionId);
        Assert.True(removed);
        RhinoHost.PointsClose(outer * (inner * mark.Location), point, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public async Task ExplodeReflectsTheGeometryAndPreservesOutwardOrientation() {
        using Brep box = new Box(new BoundingBox(2d, 3d, 5d, 4d, 6d, 10d)).ToBrep();
        Transform reflection = Transform.Scale(Plane.WorldXY, -2d, 1d, 1d);
        (BrepSolidOrientation orientation, BoundingBox bounds, double volume) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Solid", "", Point3d.Origin, [box])])
            from placed in Instances.Place(doc, definition.Id, [reflection])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(placed)))
            from exploded in Instances.Explode(doc, new ObjectTarget.Ids([instance.Id]), nested: true, deleteInstances: false)
            let solid = Assert.IsType<Brep>(Assert.IsType<RhinoObject>(doc.Objects.FindId(Assert.Single(exploded)), exactMatch: false).Geometry)
            select (solid.SolidOrientation, solid.GetBoundingBox(accurate: true), solid.GetVolume())));

        Assert.Equal(BrepSolidOrientation.Outward, orientation);
        Assert.Equal(new Point3d(-8d, 3d, 5d), bounds.Min);
        Assert.Equal(new Point3d(-4d, 6d, 10d), bounds.Max);
        Assert.Equal(60d, volume, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExplodingANonUniformlyScaledCircleProducesAnEllipse() {
        using ArcCurve circle = new(new Circle(3d));
        Transform scale = Transform.Scale(Plane.WorldXY, 3d, 2d, 1d);
        (BoundingBox bounds, double area, bool retained) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Circle", "", Point3d.Origin, [circle])])
            from placed in Instances.Place(doc, definition.Id, [scale])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(placed)))
            from exploded in Instances.Explode(doc, new ObjectTarget.Ids([instance.Id]), nested: true, deleteInstances: false)
            let outline = Assert.IsType<Curve>(Assert.IsType<RhinoObject>(doc.Objects.FindId(Assert.Single(exploded)), exactMatch: false).Geometry, exactMatch: false)
            from measure in use(() => AreaMassProperties.Compute(outline))
            select (outline.GetBoundingBox(accurate: true), measure.Area, doc.Objects.FindId(Assert.Single(placed)) is InstanceObject)));

        Assert.True(retained);
        Assert.Equal(54d * Math.PI, area, ModelGrid.Model.Absolute);

        RhinoHost.PointsClose(new Point3d(-9d, -6d, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(9d, 6d, 0d), bounds.Max, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExplodeLeavesBothDocumentsUnchangedWhenTheInstanceIsForeign() {
        using Point mark = new(Point3d.Origin);
        (Guid id, Fin<Seq<Guid>> result, bool present, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(source => RhinoHost.Headless(target =>
            from definition in IO.lift(() => source.InstanceDefinitions[source.InstanceDefinitions.Add("Marker", "", Point3d.Origin, [mark])])
            from ids in Instances.Place(source, definition.Id, [Transform.Identity])
            let id = Assert.Single(ids)
            from attempt in Instances.Explode(target, new ObjectTarget.Ids([id]), nested: true, deleteInstances: true).Try().Run().As()
            select (id, attempt, source.Objects.FindId(id) is not null, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Fault<RhinoReason> fault = result.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Missing, fault.Reason);
        Assert.Equal(id, Assert.IsType<Guid>(fault.Subject));
        Assert.True(present);
        Assert.Equal(0, placed);
    }

    [Fact]
    public Task ChangingTheInsertionPlaneRebasesTheMemberAndCompensatesEveryPlacementOnlyWhenRequested()
        => ModelGrid.Point.Select(ModelGrid.Point, Gen.Bool).SampleAsync(static async (point, origin, keep) => {
            Plane insertion = new(origin, Vector3d.YAxis, -Vector3d.XAxis);
            Point3d local = new(point.Y - origin.Y, origin.X - point.X, point.Z - origin.Z);
            Transform first = Transform.Translation(3, -7, 11);
            Transform second = Transform.Scale(Plane.WorldXY, 2, 3, 1) * Transform.Rotation(Math.PI / 3, Vector3d.YAxis, Point3d.Origin);

            (Point3d member, Point3d a, Point3d b) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from mark in use(() => new Point(point))
                let index = doc.InstanceDefinitions.Add("Anchor", "", Point3d.Origin, [mark])
                let definition = doc.InstanceDefinitions[index].Id
                let one = doc.Objects.AddInstanceObject(index, first)
                let two = doc.Objects.AddInstanceObject(index, second)
                from moved in Definitions.Move(doc, definition, insertion, keep)
                let rebased = Assert.IsType<Point>(Assert.Single(doc.InstanceDefinitions.FindId(definition).GetObjects()).Geometry).Location
                select (rebased, Assert.IsType<InstanceObject>(doc.Objects.FindId(one)).InstanceXform * rebased,
                    Assert.IsType<InstanceObject>(doc.Objects.FindId(two)).InstanceXform * rebased)));

            Point3d placed = keep ? point : local;
            RhinoHost.PointsClose(local, member, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(first * placed, a, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(second * placed, b, ModelGrid.Model.Absolute);
        });

#if !WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ResettingOneLinkedLayerRestoresItsSourceColorAndLeavesOtherOverridesAlone() {
        string path = await fixtures.PathAsync("elevation.3dm");
        using File3dm file = new();
        using ObjectAttributes steel = new() { LayerIndex = file.AllLayers.AddLayer("Steel", System.Drawing.Color.Red) };
        using ObjectAttributes glass = new() { LayerIndex = file.AllLayers.AddLayer("Glass", System.Drawing.Color.Green) };
        file.Objects.AddPoint(Point3d.Origin, steel);
        file.Objects.AddPoint(new Point3d(1, 2, 3), glass);
        Assert.True(file.Write(path, new File3dmWriteOptions()));

        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (LinkedLayer reading, int reset, int retained) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from marker in use(static () => new Point(Point3d.Origin))
            let index = doc.InstanceDefinitions.Add("Facade", "", Point3d.Origin, [marker])
            from reference in use(() => FileReference.CreateFromFullPath(path))
            from linked in Products.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(index, reference,
                InstanceDefinitionUpdateType.Linked, InstanceDefinitionLayerStyle.Reference, true))
            from loaded in Products.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(doc.InstanceDefinitions[index]))
            from placed in Products.Accepted(() => doc.Objects.AddInstanceObject(index, Transform.Identity) != Guid.Empty)
            let definition = doc.InstanceDefinitions[index].Id
            let first = doc.Layers.Single(static layer => layer.IsReference && layer.Name == "Steel")
            let other = doc.Layers.Single(static layer => layer.IsReference && layer.Name == "Glass")
            from changed in IO.lift(() => { first.Color = other.Color = System.Drawing.Color.Blue; })
            from modified in Products.Accepted(() => doc.Layers.Modify(first, first.Index, true))
            from second in Products.Accepted(() => doc.Layers.Modify(other, other.Index, true))
            from layers in Links.Layers(doc, definition)
            from restored in Links.Reset(doc, definition, layers: Some(Seq(first.Id)))
            select (layers.Single(row => row.Id == first.Id), doc.Layers.FindId(first.Id).Color.ToArgb(), doc.Layers.FindId(other.Id).Color.ToArgb())));

        Assert.Equal(System.Drawing.Color.Red.ToArgb(), reading.Authored.Color.ToArgb());
        Assert.Equal(System.Drawing.Color.Blue.ToArgb(), reading.Current.Color.ToArgb());
        Assert.Equal((System.Drawing.Color.Red.ToArgb(), System.Drawing.Color.Blue.ToArgb()), (reset, retained));
    }
#endif
}
