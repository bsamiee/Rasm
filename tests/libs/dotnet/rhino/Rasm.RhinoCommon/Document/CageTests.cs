#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Objects;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Document;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class CageTests(Fixtures fixtures) {

    // --- [ROLLBACK]

    [Fact]
    public async Task RefusedCageEditPreservesThePreviousUndoAndLeavesNoControlOrCaptive() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(NativeHost.With(
            from before in Commits.Commit(doc, "Place capture targets", new RedrawPolicy.Silent(),
                from captive in PlaceCaptive(doc)
                from dot in IO.lift(Conversions.Required(Conversions.Present(doc.Objects.AddTextDot("Reference", Point3d.Origin))))
                select (captive, dot))
            from undo in IO.lift(() => toSeq(doc.GetUndoRecords()).Map(static record => record.SerialNumber).Strict())
            from fault in IO.liftVAsync(async environment => (await Definition.Edit(doc, [], [before.Value.captive, before.Value.dot]).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from capture in CageCapture.Of(doc, before.Value.captive)
            from verified in IO.lift(() => {
                Assert.Equal(RhinoReason.Declined, fault.Reason);
                Assert.True(capture.IsNone);
                Assert.Equal(toHashSet(Seq(before.Value.captive, before.Value.dot)), toHashSet(doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static item => item.Id)));
                Assert.Equal(Assert.Single(before.Record.ToSeq()), Assert.Single(undo.Take(1)));
                Assert.Equal(undo, toSeq(doc.GetUndoRecords()).Map(static record => record.SerialNumber));
            })
            from undone in Commits.Undo(doc)
            from vanished in IO.lift(() => Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject)))
            select unit));
    }

    [Fact]
    public async Task UndoAndRedoRemoveAndRestoreTheCageAndItsCaptureInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(NativeHost.With(
            from placed in Commits.Commit(doc, "Place captive", new RedrawPolicy.Silent(), PlaceCaptive(doc))
            let captive = placed.Value
            from edited in Definition.Edit(doc, [], [captive])
            from captured in CageCapture.Of(doc, captive)
            from verified in IO.lift(() => Assert.Equal(Some(edited.Value), captured))
            from undone in Commits.Undo(doc)
            from detached in CageCapture.Of(doc, captive)
            from cleared in IO.lift(() => {
                Assert.NotNull(doc.Objects.FindId(captive));
                Assert.Null(doc.Objects.FindId(edited.Value.Control));
                Assert.True(detached.IsNone);
            })
            from redone in Commits.Redo(doc)
            from recaptured in CageCapture.Of(doc, captive)
            from restored in IO.lift(() => Assert.Equal(Some(edited.Value), recaptured))
            select unit));
    }

    // --- [INPUTS]

    private static CageDefinition Definition => CageDirection.Validated(order: 2, pointCount: 2)
        .Bind(static direction => CageDefinition.Validated(toSeq(new BoundingBox(new Point3d(-2, -2, -2), new Point3d(2, 2, 2)).GetCorners()), direction, direction, direction)).ThrowIfFail();

    private static IO<Guid> PlaceCaptive(RhinoDoc doc)
        => IO.lift(() => {
            using Brep brep = Brep.CreateFromBox(new BoundingBox(new Point3d(-1, -1, -1), new Point3d(1, 1, 1)));
            return Conversions.Required(Conversions.Present(doc.Objects.AddBrep(brep)));
        });
}
#endif
