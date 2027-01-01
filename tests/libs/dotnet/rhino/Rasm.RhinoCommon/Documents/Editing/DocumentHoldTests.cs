using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.DocObjects;
using Xunit;
#if !WINDOWS
using AppKit;
using Rasm.RhinoCommon.Documents;
#endif

namespace Rasm.RhinoCommon.Tests.Documents.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentHoldTests(Fixtures fixtures) {
    [Fact]
    public async Task ACommittedPlacementReleasesItsGeometryAndOneUndoRemovesBothPoints() {
        const string Label = "Place endpoints";
        HoldScope scope = new() { Mode = new HoldMode.Committed(Label) };
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from line in Scopes.Owned(use(static () => new LineCurve(Point3d.Origin, new Point3d(3, 5, 7))))
            let begin = IO.lift(() => doc.Objects.AddPoint(line.Value.PointAtStart)).Map(id =>
                new DocumentHold(Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)), line.Release))
            from end in DocumentHold.Run(doc, scope, begin, IO.lift(() => doc.Objects.AddPoint(line.Value.PointAtEnd)))
            from committed in IO.lift(() => {
                Assert.True(line.Value.Disposed);
                Assert.Equal(Label, Assert.Single(doc.GetUndoRecords()).Description);
                Assert.Equal(new Point3d(3, 5, 7), Assert.IsType<PointObject>(doc.Objects.FindId(end)).PointGeometry.Location);
                Assert.Equal(Point3d.Origin, Assert.IsType<PointObject>(Assert.Single(doc.Objects.GetObjectList(ObjectType.Point), row => row.Id != end)).PointGeometry.Location);
            }).OnMainThread
            from back in UndoRecords.Move(doc, -1)
            from empty in IO.lift(() => Assert.Empty(doc.Objects.GetObjectList(ObjectType.Point))).OnMainThread
            select unit));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedAcquisitionUnwindsEveryEarlierChangeBeforeRestoringTheModifiedFlag() {
        Error rejected = Fault.Of(RhinoReason.Declined, nameof(DocumentHold.Sequence));
        Error release = Fault.Of(RhinoReason.Unwritable, nameof(DocumentHold.Release));
        (Fin<Unit> outcome, bool modified, int remaining) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from initial in IO.lift(() => SetModified(doc, modified: false))
            let live = new ObjectEnumeratorSettings()
            let placed = IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(id => new DocumentHold(
                Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)), IO.lift(() => {
                    Assert.Null(doc.Objects.FindId(id));
                    SetModified(doc, modified: true);
                }) >> IO.fail<Unit>(release)))
            let refused = IO.lift(() => Assert.Single(doc.Objects.GetObjectList(live))).Bind(_ => IO.fail<DocumentHold>(rejected))
            from attempt in DocumentHold.Run(doc, new HoldScope(), DocumentHold.Sequence(Seq(placed, refused), identity), unitIO).Try().Run().As()
            select (attempt, doc.Modified, doc.Objects.ObjectCount(live)));

        Assert.Equal(Seq(rejected, release), Assert.IsType<ManyErrors>(outcome.RequireFailure()).Errors);
        Assert.Equal(0, remaining);
        Assert.False(modified);
    }

    [Theory]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(false, true, false)]
    [InlineData(true, true, true)]
    [InlineData(false, false, true)]
    public async Task ARefusedPreviewRestoresSelectionAndPreservesTheModifiedFlagOnRequest(bool modified, bool preserve, bool expected) {
        HoldScope scope = new() { Mode = new HoldMode.Transient(preserve) };
        (Fin<Unit> outcome, bool after, Guid[] selected) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from prepared in IO.lift(() => SetModified(doc, modified))
            from result in DocumentHold.Run(doc, scope,
                Calls.Accepted(() => doc.Objects.Select(point)).Map(_ => new DocumentHold(Calls.Accepted(() => doc.Objects.UnselectAll() == 1))),
                IO.lift(() => {
                    Assert.Equal(point, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id);
                    SetModified(doc, !modified);
                }) >> IO.fail<Unit>(Errors.Closed)).Try().Run().As()
            select (result, doc.Modified, doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false).Select(static item => item.Id).ToArray()));

        Assert.Equal(Errors.Closed, outcome.RequireFailure());
        Assert.Equal(expected, after);
        Assert.Empty(selected);
    }

    private static void SetModified(RhinoDoc doc, bool modified) {
#if !WINDOWS
        if (modified && OperatingSystem.IsMacOS())
            Assert.Single(DocumentSource.AppKitDocument(doc).ToSeq()).UpdateChangeCount(NSDocumentChangeType.Done);
        else
#endif
            doc.Modified = modified;
        Assert.Equal(modified, doc.Modified);
    }
}
