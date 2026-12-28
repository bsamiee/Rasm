using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GripsTests(Fixtures fixtures) {
    private sealed record Placed(Guid Surface, Guid SubD, Guid Idle) {
        internal Seq<Guid> Moved => [Surface, SubD];

        internal ObjectTarget All => new ObjectTarget.Ids([Surface, SubD, Idle]);
    }

    [Fact]
    public Task AnUnknownGripCommitIsRefusedBeforeResolvingAnyOwners()
        => Gen.Int.Where(static value => !Enum.IsDefined((GripCommit)value)).SampleAsync(static async value => {
            GripCommit commit = (GripCommit)value;
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
                Grips.Commit(doc, new ObjectTarget.Ids([Guid.NewGuid()]), commit)), RhinoReason.Unsupported);
            Assert.Equal(commit, Assert.IsType<GripCommit>(fault.Subject));
        });

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PointsOfASurfaceAndASubDPublishTogetherAndOneUndoReturnsBoth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(
            from placed in Raised(doc)
            let idle = doc.Objects.FindId(placed.Idle).RuntimeSerialNumber
            let before = placed.Moved.Map(id => Bounds(doc, id)).Strict()
            from published in Grips.Publish(doc, placed.All, GripCommit.InPlace, "Drag points", new Redraw.Silent())
            from observed in IO.lift(() => {
                Assert.True(published.Value.Refusal.IsNone);
                Assert.Equal(toHashSet(placed.Moved), toHashSet(published.Value.Updated));
                Assert.Equal(idle, doc.Objects.FindId(placed.Idle).RuntimeSerialNumber);
                Assert.All(placed.Moved.Zip(before), row => Assert.True(Bounds(doc, row.First).Max.Z > row.Second.Max.Z));
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in IO.lift(() => Assert.Equal(before, placed.Moved.Map(id => Bounds(doc, id)).Strict()))
            select unit);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task GroupedCopiesShareOneNewGroupAndLeaveTheOriginalsInTheirs() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(
            from placed in Raised(doc)
            let frame = doc.Groups.Add("Frame", placed.Moved)
            from published in Grips.Publish(doc, placed.All, GripCommit.GroupedCopies, "Copy points", new Redraw.Silent())
            from observed in IO.lift(() => {
            Assert.True(published.Value.Refusal.IsNone);
            Seq<Guid> copies = published.Value.Updated;
            Assert.Equal(2, copies.Count);
            Assert.Empty(copies.Intersect(placed.Moved));
            int added = Assert.Single(copies.Bind(id => toSeq(doc.Objects.FindId(id).GetGroupList())).Distinct());
            Assert.NotEqual(frame, added);
        Assert.All(placed.Moved, id => Assert.Equal([frame], doc.Objects.FindId(id).GetGroupList()));
    })
            select unit);
    }

    private static BoundingBox Bounds(RhinoDoc doc, Guid id) => doc.Objects.FindId(id).Geometry.GetBoundingBox(accurate: true);

    private static IO<Placed> Raised(RhinoDoc doc)
        => (from sheet in use(static () => NurbsSurface.CreateFromCorners(Point3d.Origin, new Point3d(4, 0, 0), new Point3d(4, 4, 0), new Point3d(0, 4, 0)))
            from box in use(static () => Mesh.CreateFromBox(new BoundingBox(6, 0, 0, 8, 2, 2), xCount: 1, yCount: 1, zCount: 1))
            from cloth in use(() => SubD.CreateFromMesh(box))
            from placed in Commits.Commit(doc, "Place objects", IO.lift(() =>
                new Placed(doc.Objects.AddSurface(sheet), doc.Objects.AddSubD(cloth), doc.Objects.AddSurface(sheet))), new Redraw.Silent())
            from shown in Grips.Show(doc, placed.All, new GripSet.ControlPoints())
            from grips in Grips.Read(doc, placed.All)
            let highest = placed.Moved.Map(id => grips.Filter(grip => grip.OwnerId == id).Last).Somes().Strict()
            from raised in Grips.Move(doc, highest, new Vector3d(0, 0, 3))
            select placed).Bracket().OnMainThread;
}
