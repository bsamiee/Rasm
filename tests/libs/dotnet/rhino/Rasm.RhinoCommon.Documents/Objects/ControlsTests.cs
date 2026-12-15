#if !WINDOWS
using System.Runtime.Versioning;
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
public sealed class ControlsTests(Fixtures fixtures) {

    // --- [ROLLBACK]

    [Fact]
    public async Task RefusedCageEditPreservesThePreviousUndoAndLeavesNoControlOrCaptive() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from before in Commits.Commit(doc, "Place capture targets",
                from captive in PlaceCaptive(doc)
                from dot in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.AddTextDot("Reference", Point3d.Origin))))
                select (captive, dot),
                Some<Redraw>(new Redraw.Silent()))
            from undo in IO.lift(() => toSeq(doc.GetUndoRecords()).Map(static record => record.SerialNumber).Strict())
            from fault in IO.liftVAsync(async environment =>
                (await Caged(doc, [before.Value.captive, before.Value.dot]).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from capture in Controls.Of(doc, before.Value.captive)
            from verified in IO.lift(() => {
                Assert.Equal(RhinoReason.Declined, fault.Reason);
                Assert.True(capture.IsNone);
                Assert.Equal(toHashSet(Seq(before.Value.captive, before.Value.dot)), toHashSet(doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static item => item.Id)));
                Assert.Equal(Assert.Single(before.Record.ToSeq()), Assert.Single(undo.Take(1)));
                Assert.Equal(undo, toSeq(doc.GetUndoRecords()).Map(static record => record.SerialNumber));
            })
            from undone in UndoRecords.Undo(doc)
            from vanished in IO.lift(() => Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject)))
            select unit));
    }

    [Fact]
    public async Task UndoAndRedoRemoveAndRestoreTheCageAndItsCaptureInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from placed in Commits.Commit(doc, "Place captive", PlaceCaptive(doc), Some<Redraw>(new Redraw.Silent()))
            let captive = placed.Value
            from edited in Caged(doc, [captive])
            from captured in Controls.Of(doc, captive)
            from verified in IO.lift(() => Assert.Equal(Some(edited.Value), captured))
            from undone in UndoRecords.Undo(doc)
            from detached in Controls.Of(doc, captive)
            from cleared in IO.lift(() => {
                Assert.NotNull(doc.Objects.FindId(captive));
                Assert.Null(doc.Objects.FindId(edited.Value.Control));
                Assert.True(detached.IsNone);
            })
            from redone in UndoRecords.Redo(doc)
            from recaptured in Controls.Of(doc, captive)
            from restored in IO.lift(() => Assert.Equal(Some(edited.Value), recaptured))
            select unit));
    }

    // --- [INPUTS]

    private static IO<Committed<CaptiveSet>> Caged(RhinoDoc doc, Seq<Guid> captives)
        => Commits.Commit(doc, "Edit cage",
            (from origin in use(static () => new Line(new Point3d(-2, 0, 0), new Point3d(2, 0, 0)).ToNurbsCurve())
             from target in use(static () => new Line(new Point3d(-2, 0, 1), new Point3d(2, 0, 1)).ToNurbsCurve())
             from control in use(() => new MorphControl(origin, target))
             from id in Controls.Set(doc, control, new ControlPlace.Control())
             from changed in Controls.Edit(doc, new CaptiveEdit(CaptiveChange.Capture, id, captives))
             from shown in Grips.Show(doc, new ObjectTarget.Ids([id]), GripSet.ControlPoints)
             select new CaptiveSet(id, changed)).Bracket(),
            Some<Redraw>(new Redraw.Silent()));

    private static IO<Guid> PlaceCaptive(RhinoDoc doc)
        => IO.lift(() => {
            using Brep brep = Brep.CreateFromBox(new BoundingBox(new Point3d(-1, -1, -1), new Point3d(1, 1, 1)));
            return Conversions.Required(Conversions.Present(doc.Objects.AddBrep(brep)));
        });
}
#endif
