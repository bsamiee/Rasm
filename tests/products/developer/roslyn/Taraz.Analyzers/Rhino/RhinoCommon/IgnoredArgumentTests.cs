extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IgnoredArgumentTests : CSharpAnalyzerVerifier<IgnoredArgumentRule> {
    [Fact]
    public Task ReportsAnObserverDroppedByAThreadedReductionAndRailParametersWithTheCurrentSweeper()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Threading;
        using Rhino.Geometry;

        internal static class Dropped {
            internal static bool Initialized(Mesh mesh, CancellationToken token)
                => {|#0:mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: true)|};

            internal static bool Assigned(Mesh mesh, IProgress<double> progress) {
                ReduceMeshParameters parameters = new() { DesiredPolygonCount = 500 };
                parameters.ProgressReporter = progress;
                return {|#1:mesh.Reduce(parameters, true)|};
            }

            internal static bool Passed(Mesh mesh, CancellationToken token, IProgress<double> progress)
                => {|#2:mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: true)|};

            internal static Brep[] Swept(Curve rail, Curve other, Curve shape)
                => {|#3:new SweepTwoRail().PerformSweep(rail, other, shape, 0.0, 1.0)|};

            internal static Point3d[] Ends() {
                MeshSplitOptions options = new MeshSplitOptions();
                return {|#4:options.OpenCutEnds|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Mesh.Reduce", "CancelToken", "threaded: false"),
        Diagnostic().WithLocation(1).WithArguments("Mesh.Reduce", "parameters.ProgressReporter", "threaded: false"),
        Diagnostic().WithLocation(2).WithArguments("Mesh.Reduce", "token", "threaded: false"),
        Diagnostic().WithLocation(3).WithArguments("SweepTwoRail.PerformSweep", "0.0", "UseLegacySweeper = true"),
        Diagnostic().WithLocation(4).WithArguments("new MeshSplitOptions()", "options.OpenCutEnds", "RequestOpenCutEnds = true"));

    [Fact]
    public Task KeepsASerialReductionNoObserverTheLegacySweeperOrASweeperPassedIn()
        => VerifyAnalyzerAsync("""
        using System.Threading;
        using Rhino.Geometry;

        internal static class Kept {
            internal static bool Serial(Mesh mesh, CancellationToken token)
                => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: false);

            internal static bool Unobserved(Mesh mesh)
                => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500 }, threaded: true);

            internal static bool NoToken(Mesh mesh)
                => mesh.Reduce(500, true, 10, false, CancellationToken.None, null, out _, threaded: true);

            internal static Brep[] Legacy(Curve rail, Curve other, Curve shape)
                => new SweepTwoRail { UseLegacySweeper = true }.PerformSweep(rail, other, shape, 0.0, 1.0);

            internal static Brep[] Given(SweepTwoRail sweep, Curve rail, Curve other, Curve shape)
                => sweep.PerformSweep(rail, other, shape, 0.0, 1.0);

            internal static Brep[] Plain(Curve rail, Curve other, Curve shape)
                => new SweepTwoRail().PerformSweep(rail, other, shape);

            internal static Point3d[] Requested() {
                MeshSplitOptions options = new MeshSplitOptions { RequestOpenCutEnds = true };
                return options.OpenCutEnds;
            }
        }
        """);
}
