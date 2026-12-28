using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NamedStatesTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CancellingDuringASecondNamedSaveRestoresTheFirstAndSkipsTheRemainingSaves() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        const string first = "Steel";
        const string second = "Glass";
        const string third = "Timber";

        await RhinoHost.RunAsync((
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from scope in use(() => EnvIO.New(token: source.Token))
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from replacement in IO.lift(() => doc.Objects.AddPoint(new Point3d(2d, 3d, 5d)))
            from seeded in Calls.Accepted(() => doc.NamedSelections.Save(first, [original]))
            from reached in atomIO(Seq<string>())
            from attempt in Commits.Write(doc, Seq(first, second, third).IterM(name =>
                from read in reached.SwapIO(names => names.Add(name))
                from canceled in when(name is second, IO.lift(source.Cancel)).As()
                from saved in new SelectionState(name) { Members = Selection.OfObjects([replacement]) }.Save(doc)
                select saved)).Scoped(Some(scope)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.True(attempt.RequireFailure().Is(Errors.Cancelled));
                Assert.Equal(Seq(first, second), reached.Value);
                Assert.Equal(first, Assert.Single(doc.NamedSelections.Names));
            })
            from selected in Calls.Accepted(() => doc.NamedSelections.Select(first) > 0)
            from restored in IO.lift(() => Assert.Equal(original, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id))
            select unit).Bracket().OnMainThread);
    }
}
