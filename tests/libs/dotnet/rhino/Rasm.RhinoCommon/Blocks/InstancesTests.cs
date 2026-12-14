using Rasm.RhinoCommon.Blocks;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.PlugIns;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Blocks;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InstancesTests(Fixtures fixtures) {

    // --- [PLACEMENT]

    [Fact]
    public async Task PlacementAndPreviewRejectAForeignDefinitionEvenWhenItsIndexAndNameMatch() {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point other = new(new Point3d(7d, 11d, 13d));
        (int foreignIndex, int localIndex, Guid foreignId, Guid localId, Fin<Seq<Guid>> placement, Fin<Unit> preview, int placed) = await RhinoHost.RunAsync(
            RhinoHost.Headless(source => RhinoHost.Headless(target =>
                from foreign in Defined(source, "Marker", original)
                from local in Defined(target, foreign.Name, other)
                from attempt in Instances.Place(target, foreign.Id, [Transform.Identity]).Try().runFin.As()
                from shown in use(foreign.Preview(target, Guid.Empty, default, default, decorations: false, new(24, 24))).Map(unit).Bracket().Try().runFin.As()
                select (foreign.Index, local.Index, foreign.Id, local.Id, attempt, shown, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Assert.Equal(foreignIndex, localIndex);
        Assert.NotEqual(foreignId, localId);
        Assert.Equal(foreignId, Assert.IsType<Guid>(Expect.FailedReason(placement, RhinoReason.Missing).Subject));
        Assert.Equal(foreignId, Assert.IsType<Guid>(Expect.FailedReason(preview, RhinoReason.Missing).Subject));
        Assert.Equal(0, placed);
    }

    [Fact]
    public async Task BlockAttributeAndPlacementSurviveArchiveAndRedo() {
        string path = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "Marker.3dm");
        const string Key = "Tag";
        const string Value = "D-27";
        string fieldCode = FieldFormulas.Text([FieldFormulas.Field(nameof(TextFields.UserText), "block", Key, "Door tag", "Unset")]);
        const string PlugIn = "RhinoDLR_Python.rhp";
        (Guid id, Guid definition, string field, bool undone, Point3d redo, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from engine in when(OperatingSystem.IsMacOS(), IO.lift(() => InputPath.Of(Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", PlugIn, PlugIn)))
                 .Bind(PlugInRegistry.LoadPlugIn).Map(unit)).As()
             from style in use(() => doc.DimStyles.Current)
             from text in use(Products.Of(() => TextEntity.Create(fieldCode, Plane.WorldXY, style, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
             from block in Defined(doc, "Door tag", text)
             from placed in Commits.Commit(doc, "Place marker", new RedrawPolicy.Silent(),
                 Instances.Place(doc, block.Id, [Transform.Translation(7d, 11d, 13d)], HashMap((Key, Value))))
             let id = Assert.Single(placed.Value)
             let live = Assert.IsType<InstanceObject>(doc.Objects.FindId(id))
             from fields in live.AttributeFields()
             from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false })
             from saved in Products.Accepted(() => doc.Write3dmFile(path, options))
             from reverted in Commits.Undo(doc)
             let undone = doc.Objects.FindId(id) is null
             from restored in Commits.Redo(doc)
             let position = Assert.IsType<InstanceObject>(doc.Objects.FindId(id)).InsertionPoint
             select (id, block.Id, Assert.Single(fields).Value, undone, position, RhinoHost.Audit(doc))).Bracket()));

        Assert.Equal(Value, field);
        Assert.True(undone);
        Point3d expected = new(7d, 11d, 13d);
        Assert.Equal(expected, redo);
        Assert.True(audit.Valid, audit.Log);
        using File3dm model = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject archived = Assert.IsType<File3dmObject>(model.Objects.FindId(id));
        InstanceReferenceGeometry reference = Assert.IsType<InstanceReferenceGeometry>(archived.Geometry);
        Assert.Equal((definition, expected, Value), (reference.ParentIdefId, reference.Xform * Point3d.Origin, archived.Attributes.GetUserString(Key)));
    }

    // --- [EXPLOSION]

    [Fact]
    public async Task ExplodeKeepsANestedInstanceAtTheSameWorldPosition() {
        using Point mark = new(new Point3d(2d, 3d, 5d));
        Transform inner = Transform.Translation(7d, 11d, 13d);
        Transform outer = Transform.Translation(17d, 19d, 23d) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        (Guid childId, Guid definitionId, Point3d point, bool removed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from child in Defined(doc, "Point", mark)
             from nested in use(() => new InstanceReferenceGeometry(child.Id, inner))
             from parent in Defined(doc, "Nested", nested)
             from placed in Instances.Place(doc, parent.Id, [outer])
             let id = Assert.Single(placed)
             let original = Assert.IsType<InstanceObject>(doc.Objects.FindId(id))
             from exploded in original.AddExplodedPieces(doc, explodeNested: false, new PieceVisibility.Every(), deleteInstance: true)
             let retained = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(exploded)))
             select (child.Id, retained.InstanceDefinition.Id, retained.InstanceXform * mark.Location, doc.Objects.FindId(id) is null)).Bracket()));

        Assert.Equal(childId, definitionId);
        Assert.True(removed);
        Assert.Equal(0d, point.DistanceTo(new Point3d(3d, 28d, 41d)), RhinoMath.ZeroTolerance);
    }

    [Fact]
    public async Task ExplodeReflectsTheGeometryAndPreservesOutwardOrientation() {
        using Brep box = new Box(new BoundingBox(2d, 3d, 5d, 4d, 6d, 10d)).ToBrep();
        Transform reflection = Transform.Scale(Plane.WorldXY, -2d, 1d, 1d);
        (BrepSolidOrientation orientation, BoundingBox bounds, double volume) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Defined(doc, "Solid", box)
            from placed in Instances.Place(doc, definition.Id, [reflection])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(placed)))
            from exploded in instance.AddExplodedPieces(doc, explodeNested: true, new PieceVisibility.Every(), deleteInstance: false)
            let solid = Assert.IsType<Brep>(doc.Objects.FindId(Assert.Single(exploded)).Geometry)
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
        BoundingBox bounds = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Defined(doc, "Circle", circle)
            from placed in Instances.Place(doc, definition.Id, [scale])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(Assert.Single(placed)))
            from exploded in instance.AddExplodedPieces(doc, explodeNested: true, new PieceVisibility.Every(), deleteInstance: false)
            let outline = Assert.IsType<Curve>(doc.Objects.FindId(Assert.Single(exploded)).Geometry, exactMatch: false)
            select outline.GetBoundingBox(accurate: true)));

        Assert.Equal(0d, bounds.Min.DistanceTo(new Point3d(-9d, -6d, 0d)), RhinoMath.SqrtEpsilon);
        Assert.Equal(0d, bounds.Max.DistanceTo(new Point3d(9d, 6d, 0d)), RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ExplodeLeavesBothDocumentsUnchangedWhenTheInstanceIsForeign() {
        using Point mark = new(Point3d.Origin);
        (Guid id, Fin<Seq<Guid>> result, bool present, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(source => RhinoHost.Headless(target =>
            from definition in Defined(source, "Marker", mark)
            from ids in Instances.Place(source, definition.Id, [Transform.Identity])
            let id = Assert.Single(ids)
            let instance = Assert.IsType<InstanceObject>(source.Objects.FindId(id))
            from attempt in instance.AddExplodedPieces(target, explodeNested: true, new PieceVisibility.Every(), deleteInstance: true).Try().runFin.As()
            select (id, attempt, source.Objects.FindId(id) is not null, target.Objects.ObjectCount(new ObjectEnumeratorSettings())))));

        Fault<RhinoReason> fault = result.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Missing, fault.Reason);
        Assert.Equal(id, Assert.IsType<Guid>(fault.Subject));
        Assert.True(present);
        Assert.Equal(0, placed);
    }

    // --- [INPUTS]

    private static IO<InstanceDefinition> Defined(RhinoDoc doc, string name, GeometryBase member)
        => use(doc.CreateDefaultAttributes).Bind(attributes => IO.lift(
            Conversions.Required(doc.InstanceDefinitions[doc.InstanceDefinitions.Add(name, "", Point3d.Origin, member, attributes)], subject: name))).Bracket();
}
