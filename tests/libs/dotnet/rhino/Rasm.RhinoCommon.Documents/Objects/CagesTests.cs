#if !WINDOWS
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class CagesTests(Fixtures fixtures) {

    // --- [REFUSALS]

    [Fact]
    public Task AnUnknownCaptiveChangeIsRefusedBeforeLookingUpTheControl()
        => Gen.Int.Where(static value => !Enum.IsDefined((CaptiveChange)value)).SampleAsync(static async value => {
            CaptiveChange change = (CaptiveChange)value;
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
                Cages.Edit(doc, Guid.NewGuid(), [], change)), RhinoReason.Unsupported);
            Assert.Equal(change, Assert.IsType<CaptiveChange>(fault.Subject));
        });

    // --- [ROLLBACK]

    [Fact]
    public async Task ARefusedCaptureRemovesTheControlAndLeavesBothTargetsAndTheirUndoIntact() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(-1, -1, -1, 1, 1, 1)))
            from prior in Commits.Commit(doc, "Place capture targets", IO.lift(() =>
                (Solid: doc.Objects.AddBrep(solid), Dot: doc.Objects.AddTextDot("Reference", Point3d.Origin))), new Redraw.Silent())
            let objects = Seq(prior.Value.Solid, prior.Value.Dot)
            from origin in use(static () => new Line(new Point3d(-2, 0, 0), new Point3d(2, 0, 0)).ToNurbsCurve())
            from target in use(static () => new Line(new Point3d(-2, 0, 1), new Point3d(2, 0, 1)).ToNurbsCurve())
            from control in use(() => new MorphControl(origin, target))
            from attempt in Commits.Commit(doc, "Capture both",
                Cages.Set(doc, control, new CagePlace.Control()).Bind(id => Cages.Edit(doc, id, objects, CaptiveChange.Capture)), new Redraw.Silent()).Try().Run().As()
            from unchanged in IO.lift(() => {
                (CaptiveChange change, Guid _, Seq<Guid> targets) =
                    Assert.IsType<(CaptiveChange, Guid, Seq<Guid>)>(Expect.FailedReason(attempt, RhinoReason.Declined).Subject);
                Assert.Equal((CaptiveChange.Capture, objects), (change, targets));
                Assert.Equal(toHashSet(objects), toHashSet(doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static item => item.Id)));
            })
            from record in IO.lift(() => Assert.Equal(Assert.IsType<Recording.Own>(prior.Recording).SerialNumber, Assert.Single(doc.GetUndoRecords()).SerialNumber))
            from undone in Calls.Accepted(doc.Undo)
            from empty in IO.lift(() => Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject)))
            select unit));
    }
}
#endif
