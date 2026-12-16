using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CommitsTests {

    // --- [RECORDS]

    [Fact]
    public async Task CommitGroupsItsWritesInOneNamedUndoRecord() {
        (Option<uint> record, Seq<(uint Serial, string Description)> undo) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from committed in Commits.Commit(doc, "Add layers", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("B")), []), new Redraw.Silent())
            select (committed.Record, toSeq(doc.GetUndoRecords()).Map(static entry => (entry.SerialNumber, entry.Description)).Strict())));
        uint serial = Assert.Single(record.ToSeq());
        Assert.Equal((serial, "Add layers"), Assert.Single(undo));
    }

    [Fact]
    public async Task UndoingTheRecordRemovesEveryWriteOfTheCommit()
        => Assert.Equal((true, 0), await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from committed in Commits.Commit(doc, "Add layers", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("B")), []), new Redraw.Silent())
            from reverted in IO.lift(doc.Undo)
            select (reverted, doc.Layers.Count(static layer => !layer.IsDeleted && layer.Name is "A" or "B")))));

    [Fact]
    public async Task CommitWithAnEmptyBodyLeavesNoRecord()
        => Assert.Equal((Option<uint>.None, 0), await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from committed in Commits.Commit(doc, "Nothing", IO.pure(unit), new Redraw.Silent())
            select (committed.Record, doc.GetUndoRecords().Length))));

    [Fact]
    public Task FailedCommitUndoesItsWritesKeepsTheBodyErrorAndLeavesNoRecord()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from refused in IO.lift(static () => new Fault<RhinoReason>(nameof(FailedCommitUndoesItsWritesKeepsTheBodyErrorAndLeavesNoRecord), None))
            from failure in IO.liftVAsync(async environment => (await Commits.Commit(doc, "Add layer", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> IO.fail<Layer>(refused), new Redraw.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Error>())
            from checkedState in IO.lift(() => {
                Assert.Same(refused, failure);
                Assert.Null(doc.Layers.FindName("A"));
                Assert.Empty(doc.GetUndoRecords());
                Assert.Empty(doc.GetRedoRecords());
                Assert.False(doc.Redo());
                (bool valid, string log) = RhinoHost.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));

    [Fact]
    public Task CancellationRollsBackTheOwnedUndoRecordAndRestoresRedraw()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
             from enabled in IO.lift(() => doc.Views.EnableRedraw(enable: true, redrawDocument: false, redrawLayers: false))
             from scope in use(() => EnvIO.New(token: source.Token))
             from failure in IO.liftAsync(() => Session.StartAsync(Commits.Commit(doc, "Canceled",
                 Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> RhinoHost.CancelBeforeResume(source),
                 new Redraw.Suppressed(Deferred: false, RepaintLayers: false)).Scoped(Some(scope))))
             from checkedState in IO.lift(() => {
                 Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
                 Assert.Null(doc.Layers.FindName("A"));
                 Assert.Equal(0u, doc.CurrentUndoRecordSerialNumber);
                 Assert.Empty(doc.GetUndoRecords());
                 Assert.Empty(doc.GetRedoRecords());
                 Assert.True(doc.Views.RedrawEnabled);
             })
             select unit).Bracket()));

    [Fact]
    public Task FailedCommitAfterACommittedOneKeepsTheEarlierRecordAndItsWrite()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from refused in IO.lift(static () => new Fault<RhinoReason>(nameof(FailedCommitAfterACommittedOneKeepsTheEarlierRecordAndItsWrite), None))
            from kept in Commits.Commit(doc, "Add A", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []), new Redraw.Silent())
            from failure in IO.liftVAsync(async environment => (await Commits.Commit(doc, "Refused", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("B")), []) >> IO.fail<Layer>(refused), new Redraw.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Error>())
            from checkedState in IO.lift(() => {
                Assert.Same(refused, failure);
                Assert.Equal(Assert.Single(kept.Record.ToSeq()), Assert.Single(doc.GetUndoRecords()).SerialNumber);
                Assert.Equal(kept.Value.Id, Assert.IsType<Layer>(doc.Layers.FindName("A")).Id);
                Assert.Null(doc.Layers.FindName("B"));
                Assert.Empty(doc.GetRedoRecords());
            })
            select unit));

    [Fact]
    public Task CommitInADocumentWithUndoRecordingOffFailsAsUnavailableBeforeWriting()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            from fault in IO.liftVAsync(async environment => (await Commits.Commit(doc, "Add layer", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []), new Redraw.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from verified in IO.lift(() => {
                Assert.Equal(RhinoReason.Unavailable, fault.Reason);
                Assert.Null(doc.Layers.FindName("A"));
            })
            select unit));

    [Fact]
    public Task UndoableRestoresThePriorValueAndRedoReappliesTheNewValue()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from state in atomIO(23)
            from committed in Commits.Commit(doc, "Change value", UndoRecords.Write(doc, "Test value", state.ValueIO, value => writeIO(state, value).Map(unit), 61), new Redraw.Silent())
            from after in state.ValueIO
            from undone in UndoRecords.Undo(doc)
            from prior in state.ValueIO
            from redone in UndoRecords.Redo(doc)
            from verified in IO.lift(() => {
                Assert.Single(committed.Record.ToSeq());
                Assert.Equal((61, 23, 61), (after, prior, state.Value));
            })
            select unit));

    // --- [REDRAW]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task SuppressedRedrawIsOffDuringTheBodyAndRestoredAfterItSucceeds(bool enabled)
        => Assert.Equal((false, enabled), await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from set in IO.lift(() => doc.Views.EnableRedraw(enabled, redrawDocument: false, redrawLayers: false))
            from during in Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), IO.lift(() => doc.Views.RedrawEnabled))
            select (during, doc.Views.RedrawEnabled))));

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task SuppressedRedrawIsRestoredAfterTheBodyFails(bool enabled)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from refused in IO.lift(static () => new Fault<RhinoReason>(nameof(SuppressedRedrawIsRestoredAfterTheBodyFails), None))
            from set in IO.lift(() => doc.Views.EnableRedraw(enabled, redrawDocument: false, redrawLayers: false))
            from failure in IO.liftVAsync(async environment => (await Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), IO.fail<Unit>(refused)).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from restored in IO.lift(() => {
                Assert.Same(refused, failure);
                Assert.Equal(enabled, doc.Views.RedrawEnabled);
            })
            select unit));
}
