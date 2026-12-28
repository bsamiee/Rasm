#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.FileIO;
#endif
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinksTests(Fixtures fixtures) {
    [Fact]
    public async Task ALinkWithoutAnArchiveReportsTheMissingDefinition() {
        Guid definition = Guid.NewGuid();
        Fault<RhinoReason> missing = await Expect.FailReasonAsync(Links.Closure(new LinkedModel.Missing(definition)), RhinoReason.Missing);

        Assert.Equal(definition, Assert.IsType<Guid>(missing.Subject));
    }

    [Fact]
    public async Task WhatAnInstanceKeepsForAPieceInALinkedFileFollowsThePieceThroughAnUpdateFromAMovedFileAndAnUndo() {
        string drawn = await fixtures.PathAsync("wall.3dm");
        string moved = await fixtures.PathAsync("moved.3dm");
        Vector3d raise = new(0, 0, 3);
        Seq<Point3d> painted = [new Point3d(2, 3, 5), new Point3d(7, 11, 13)];
        PlacedRecord<Point3d> marks = PlacedRecord.Of(DictionaryCodec.Json<Point3d>("Mark", 1) with {
            Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, move) => move * point),
        }, static _ => Point3d.Origin);
        using LineCurve frame = new(Point3d.Origin, new Point3d(0, 0, 2));
        using Point handle = new(new Point3d(1, 0, 1));
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from window in Definitions.Add(doc, new DefinitionMetadata("Window"), Point3d.Origin, [new GeometryPair(frame, None), new GeometryPair(handle, None)])
            from placed in Instances.Place(doc, window, [Transform.Translation(4, 0, 0)])
            from first in RhinoHost.Write(doc, drawn)
            from raised in ObjectEdits.Transform(doc, new ObjectTarget.Ids(placed), Transform.Translation(raise))
            from sill in IO.lift(() => doc.Objects.AddLine(Point3d.Origin, new Point3d(9, 0, 0)))
            from second in RhinoHost.Write(doc, moved)
            select unit));

        (Seq<Option<Point3d>> updated, Seq<Option<Point3d>> undone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<Seq<PlacedObject>> Handles(Seq<Guid> walls)
                => Instances.Placed(walls.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Strict())
                    .Map(static pieces => pieces.Filter(static piece => piece.Object.Geometry is Point).Strict());

            return from wall in Links.CreateFromFile(doc, new PlannedDefinition.FromFile(new DefinitionMetadata("Wall"), FilePath.From(drawn).ThrowIfFail()))
                   from walls in Instances.Place(doc, wall, [Transform.Identity, Transform.Translation(20, 0, 0)])
                   from handles in Handles(walls)
                   from kept in marks.Edit(doc, handles, row => Some(painted[row.Placed.Owner.Id == walls[0] ? 0 : 1]))
                   from loaded in Links.Update(doc, wall, FilePath.From(moved).ThrowIfFail())
                   from after in Handles(walls).Bind(found => marks.Read(found))
                   from back in IO.lift(() => Assert.True(doc.Undo()))
                   from before in Handles(walls).Bind(found => marks.Read(found))
                   select (after.Map(static row => row.Kept).Strict(), before.Map(static row => row.Kept).Strict());
        }));

        Assert.All(painted.Zip(updated), pair => RhinoHost.PointsClose(pair.First + raise, Assert.Single(pair.Second.ToSeq()), RhinoMath.SqrtEpsilon));
        Assert.All(painted.Zip(undone), static pair => RhinoHost.PointsClose(pair.First, Assert.Single(pair.Second.ToSeq()), RhinoMath.SqrtEpsilon));
    }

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
        (int reset, int retained) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from marker in use(static () => new Point(Point3d.Origin))
            let index = doc.InstanceDefinitions.Add("Facade", "", Point3d.Origin, [marker])
            from reference in use(() => FileReference.CreateFromFullPath(path))
            from linked in Calls.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(index, reference,
                InstanceDefinitionUpdateType.Linked, InstanceDefinitionLayerStyle.Reference, quiet: true))
            from loaded in Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(doc.InstanceDefinitions[index]))
            from placed in Calls.Accepted(() => doc.Objects.AddInstanceObject(index, Transform.Identity) != Guid.Empty)
            let definition = doc.InstanceDefinitions[index].Id
            let first = doc.Layers.Single(static layer => layer.IsReference && string.Equals(layer.Name, "Steel", StringComparison.Ordinal))
            let other = doc.Layers.Single(static layer => layer.IsReference && string.Equals(layer.Name, "Glass", StringComparison.Ordinal))
            from changed in IO.lift(() => (first.Color, other.Color) = (System.Drawing.Color.Blue, System.Drawing.Color.Blue))
            from modified in Calls.Accepted(() => doc.Layers.Modify(first, first.Index, quiet: true))
            from second in Calls.Accepted(() => doc.Layers.Modify(other, other.Index, quiet: true))
            from restored in Links.Reset(doc, definition, layers: Some(Seq(first.Id)))
            select (Assert.IsType<Layer>(doc.Layers.FindId(first.Id)).Color.ToArgb(), Assert.IsType<Layer>(doc.Layers.FindId(other.Id)).Color.ToArgb())));

        Assert.Equal((System.Drawing.Color.Red.ToArgb(), System.Drawing.Color.Blue.ToArgb()), (reset, retained));
    }
#endif
}
