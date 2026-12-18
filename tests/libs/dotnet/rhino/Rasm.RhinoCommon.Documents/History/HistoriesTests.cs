using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
#if !WINDOWS
using System.Runtime.Versioning;
#endif
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.History;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HistoriesTests {

    // --- [RECORDING]

    [Fact]
    public async Task AnInvalidSecondHistoryResultReleasesBothPairsBeforeRecordingOrPlacingTheFirst() {
        (Fin<Seq<Guid>>? outcome, Guid[]? remaining, bool released) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new Point(Point3d.Origin))
            from second in use(static () => new LineCurve(Point3d.Origin, Point3d.Origin))
            from attributes in use(static () => new ObjectAttributes())
            let definition = new HistoryDefinition<int>(1, HistoryKey.Int, _ => IO.pure(Seq(new GeometryPair(first, Some(attributes)), new GeometryPair(second, None))))
            from result in definition.Run(doc, new Construction(), 7).Try().Run().As()
            select (result, doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static obj => obj.Id).ToArray(), first.Disposed && second.Disposed && attributes.Disposed)));

        Fault<RhinoReason> failure = Expect.FailedReason(outcome, RhinoReason.Invalid);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(ObjectType.Curve, failure.Subject);
        Assert.Empty(remaining);
        Assert.True(released);
    }

    private sealed class Construction : Command {
        public override string EnglishName => nameof(Construction);

        protected override Result RunCommand(RhinoDoc doc, RunMode mode) => throw new InvalidOperationException();
    }

    // --- [REPLAY]

    [Fact]
    public async Task AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds() {
        Error failure = Error.New(nameof(AnInnerFailureCannotResumeHistoryBeforeTheOuterPauseEnds));
        (Fin<Unit> result, bool resumed) = await RhinoHost.RunAsync((
            from initial in Scopes.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, value: true)
            from paused in Histories.PauseReplay(
                from inner in Histories.PauseReplay(IO.fail<Unit>(failure)).Try().Run().As()
                from stillPaused in IO.lift(static () => Assert.False(HistorySettings.UpdateEnabled))
                from propagated in IO.lift(inner)
                select propagated).Try().Run().As()
            select (paused, HistorySettings.UpdateEnabled)).Bracket().OnMainThread);
        Assert.Same(failure, result.RequireFailure());
        Assert.True(resumed);
    }
}

#if !WINDOWS
[SupportedOSPlatform("macos")]
public sealed class BrokenHistoryTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TransformingAHistoryChildCountsOneBreakUntilTheCountIsConsumed() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (int observed, int consumed, int remaining) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleared in Histories.Broken(reset: true)
            from line in use(static () => new LineCurve(Point3d.Origin, new Point3d(4, 0, 0)))
            from curve in IO.lift(() => doc.Objects.AddCurve(line))
            from deselected in IO.lift(doc.Objects.UnselectAll)
            from selected in Calls.Accepted(() => doc.Objects.Select(curve))
            from recording in Scopes.Changed(static () => HistorySettings.RecordNextCommand, static next => HistorySettings.RecordNextCommand = next, value: true)
            let next = RhinoObject.NextRuntimeSerialNumber
            from extruded in Calls.Script(doc, "_-ExtrudeCrv 5")
            let child = Assert.Single(Assert.IsType<RhinoObject[]>(doc.Objects.AllObjectsSince(next - 1)), static row => row.HasHistoryRecord())
            from moved in Calls.Accepted(() => doc.Objects.Transform(child.Id, Transform.Translation(0, 0, 1), deleteOriginal: true) != Guid.Empty)
            from kept in Histories.Broken()
            from taken in Histories.Broken(reset: true)
            from left in Histories.Broken()
            from drag in Histories.ReportBroken(doc, drag: true)
            select (kept, taken, left)));
        Assert.Equal((1, 1, 0), (observed, consumed, remaining));
    }
}
#endif
