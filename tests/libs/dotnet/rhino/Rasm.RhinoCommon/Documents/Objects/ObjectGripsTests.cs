using Rhino.DocObjects;
using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ObjectGripsTests(Fixtures fixtures) {
    [Fact]
    public Task AnUnknownGripCommitIsRefusedBeforeResolvingAnyOwners()
        => Gen.Int.Where(static value => !Enum.IsDefined((GripCommit)value)).SampleAsync(static async value => {
            GripCommit commit = (GripCommit)value;
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc => ObjectGrips.Commit(doc, new ObjectTarget.Ids([Guid.NewGuid()]), commit)), RhinoReason.Unsupported);
            Assert.Equal(commit, Assert.IsType<GripCommit>(fault.Subject));
        });

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PointsOfASurfaceAndASubDPublishTogetherAndOneUndoReturnsBoth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from sheet in use(static () => NurbsSurface.CreateFromCorners(Point3d.Origin, new Point3d(4, 0, 0), new Point3d(4, 4, 0), new Point3d(0, 4, 0)))
            from box in use(static () => Mesh.CreateFromBox(new BoundingBox(6, 0, 0, 8, 2, 2), xCount: 1, yCount: 1, zCount: 1))
            from cloth in use(() => SubD.CreateFromMesh(box))
            from placed in Commits.Commit(doc, "Place objects", IO.lift(() =>
                Seq(doc.Objects.AddSurface(sheet), doc.Objects.AddSubD(cloth), doc.Objects.AddSurface(sheet))), new Redraw.Silent())
            let owners = new ObjectTarget.Ids(placed)
            let moved = placed.Take(2).Strict()
            let idle = Assert.IsType<RhinoObject>(doc.Objects.FindId(placed[2]), exactMatch: false).RuntimeSerialNumber
            let before = moved.Map(Bounds).Strict()
            from shown in ObjectGrips.Show(doc, owners, new GripSet.ControlPoints())
            from grips in ObjectGrips.Read(doc, owners)
            let highest = moved.Map(id => grips.Filter(grip => grip.OwnerId == id).Last).Somes().Strict()
            from raised in ObjectGrips.Move(doc, highest, new Vector3d(0, 0, 3))
            from published in ObjectGrips.Publish(doc, owners, GripCommit.InPlace, "Drag points", new Redraw.Silent())
            from observed in IO.lift(() => {
                Assert.True(published.Value.Refusal.IsNone);
                Assert.Equal(toHashSet(moved), toHashSet(published.Value.Updated));
                Assert.Equal(idle, Assert.IsType<RhinoObject>(doc.Objects.FindId(placed[2]), exactMatch: false).RuntimeSerialNumber);
                Assert.All(moved.Zip(before), row => Assert.True(Bounds(row.First).Max.Z > row.Second.Max.Z));
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in IO.lift(() => Assert.Equal(before, moved.Map(Bounds).Strict()))
            select unit).Bracket().OnMainThread);

        BoundingBox Bounds(Guid id) => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Geometry.GetBoundingBox(accurate: true);
    }
}
