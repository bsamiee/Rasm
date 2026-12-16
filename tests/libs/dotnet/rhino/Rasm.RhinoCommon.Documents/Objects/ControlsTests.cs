#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ControlsTests(Fixtures fixtures) {
    [Fact]
    public async Task RefusingTheSecondCaptiveRollsBackTheFirstAndLeavesTheEarlierUndoIntact() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-1, -1, -1, 1, 1, 1)))
            from prior in Commits.Commit(doc, "Place capture targets", IO.lift(() =>
                (Solid: doc.Objects.AddBrep(solid), Dot: doc.Objects.AddTextDot("Reference", Point3d.Origin))), new Redraw.Silent())
            let objects = Seq(prior.Value.Solid, prior.Value.Dot)
            from control in Cage
            from attempt in Commits.Commit(doc, "Capture both",
                from id in Controls.Set(doc, control, new ControlPlace.Control())
                from changed in Controls.Edit(doc, new CaptiveEdit(CaptiveChange.Capture, id, objects))
                select changed, new Redraw.Silent()).Try().Run().As()
            from captured in Controls.Of(doc, prior.Value.Solid)
            from unchanged in IO.lift(() => {
                Expect.FailedReason(attempt, RhinoReason.Declined);
                Assert.True(captured.IsNone);
                Assert.Equal(toHashSet(objects), toHashSet(doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static item => item.Id)));
            })
            from record in IO.lift(() => Assert.Equal(Assert.Single(prior.Record.ToSeq()), Assert.Single(doc.GetUndoRecords()).SerialNumber))
            from undone in Products.Accepted(doc.Undo)
            from empty in IO.lift(() => Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject)))
            select unit));
    }

    [Fact]
    public async Task UndoAndRedoRemoveAndRestoreTheCageAndItsCaptureInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-1, -1, -1, 1, 1, 1)))
            let captive = doc.Objects.AddBrep(solid)
            from control in Cage
            from edited in Commits.Commit(doc, "Edit cage",
                from id in Controls.Set(doc, control, new ControlPlace.Control())
                from changed in Controls.Edit(doc, new CaptiveEdit(CaptiveChange.Capture, id, [captive]))
                from shown in Grips.Show(doc, new ObjectTarget.Ids([id]), GripSet.ControlPoints)
                select id, new Redraw.Silent())
            from enabled in IO.lift(() => Assert.True(doc.Objects.FindId(edited.Value).GripsOn))
            from undone in Products.Accepted(doc.Undo)
            from cleared in IO.lift(() => {
                Assert.NotNull(doc.Objects.FindId(captive));
                Assert.Null(doc.Objects.FindId(edited.Value));
            })
            from redone in Products.Accepted(doc.Redo)
            from recaptured in Controls.Of(doc, captive)
            from restored in IO.lift(() => {
                Assert.NotNull(doc.Objects.FindId(edited.Value));
                Assert.Equal(Some(new CaptiveSet(edited.Value, [captive])), recaptured);
            })
            select unit));
    }

    private static IO<MorphControl> Cage =>
        from origin in use(static () => new Line(new Point3d(-2, 0, 0), new Point3d(2, 0, 0)).ToNurbsCurve())
        from target in use(static () => new Line(new Point3d(-2, 0, 1), new Point3d(2, 0, 1)).ToNurbsCurve())
        from control in use(() => new MorphControl(origin, target))
        select control;
}
#endif
