using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class IgnoredArgumentTests : CodeFixVerifier<IgnoredArgumentRule, RhinoCodeFix, CSharpCodeFixTest<IgnoredArgumentRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheOverloadWithExplicitObserversAlwaysSelectsSerialReduction()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Threading;
        using Rhino.Geometry;

        internal static class Reductions {
            internal static bool RequestedWorker(Mesh mesh, CancellationToken token, IProgress<double> progress)
                => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: {|TRZ2036:true|});

            internal static bool RequestedSerial(Mesh mesh, CancellationToken token, IProgress<double> progress)
                => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: false);
        }
        """);

    [Fact]
    public Task ConcurrentSplitsNeedSeparateStorageForTheirCutEnds()
        => VerifyAnalyzerAsync("""
        using System.Threading.Tasks;
        using Rhino.Geometry;

        internal static class Cuts {
            internal static Task Together(Mesh first, Mesh second, Mesh[] cutters) {
                MeshSplitOptions options = new() { RequestOpenCutEnds = true };
                MeshSplitOptions alias = options;
                return Task.WhenAll(
                    Task.Run(() => first.Split(cutters, options)),
                    Task.Run(() => {|TRZ2036:second.Split(cutters, alias)|}));
            }

            internal static Task Independent(Mesh first, Mesh second, Mesh[] cutters)
                => Task.WhenAll(
                    Task.Run(() => first.Split(cutters, new MeshSplitOptions { RequestOpenCutEnds = true })),
                    Task.Run(() => second.Split(cutters, new MeshSplitOptions { RequestOpenCutEnds = true })));
        }
        """);

    [Fact]
    public Task AThreadedReductionIgnoresOnlyObserversPresentAtTheCall()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Threading;
        using Rhino.Geometry;

        internal static class Reductions {
            internal static void Reduce(Mesh mesh, CancellationToken token, IProgress<double> progress) {
                ReduceMeshParameters options = new() { DesiredPolygonCount = 500 };
                mesh.Reduce(options, threaded: true);
                ReduceMeshParameters alias = options;
                alias.CancelToken = token;
                mesh.Reduce(options, threaded: false);
                {|#0:mesh.Reduce(options, threaded: true)|};
                alias.CancelToken = CancellationToken.None;
                mesh.Reduce(options, threaded: true);
                options.ProgressReporter = progress;
                {|#1:mesh.Reduce(alias, threaded: true)|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Mesh.Reduce", "alias.CancelToken", "threaded: false"),
        Diagnostic().WithLocation(1).WithArguments("Mesh.Reduce", "options.ProgressReporter", "threaded: false"));

    [Fact]
    public Task TheSweeperMustUseLegacyModeWhenItReceivesTheRailParameters()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Rails {
            internal static Brep[] Sweep(Curve first, Curve second, Curve shape) {
                SweepTwoRail rails = new();
                _ = {|#0:rails.PerformSweep(first, second, shape, 0.0, 1.0)|};
                rails.UseLegacySweeper = true;
                return rails.PerformSweep(first, second, shape, 0.0, 1.0);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("SweepTwoRail.PerformSweep", "0.0", "UseLegacySweeper = true"));

    [Fact]
    public Task RequestingCutEndsAfterTheSplitCannotPopulateTheOutput()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Cuts {
            internal static int Late(Mesh mesh, Mesh[] cutters) {
                MeshSplitOptions options = new MeshSplitOptions();
                _ = mesh.Split(cutters, options);
                options.RequestOpenCutEnds = true;
                return {|#0:options.OpenCutEnds|}.Length;
            }

            internal static int Requested(Mesh mesh, Mesh[] cutters) {
                MeshSplitOptions options = new MeshSplitOptions();
                options.RequestOpenCutEnds = true;
                _ = mesh.Split(cutters, options);
                return options.OpenCutEnds.Length;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("new MeshSplitOptions()", "options.OpenCutEnds", "RequestOpenCutEnds = true"));

    [Fact]
    public Task ABooleanReportBelongsToTheOperationThatReceivedTheRequest()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Joins {
            internal static int Open(Mesh[] meshes) {
                MeshBooleanOptions reported = new() { RequestReport = true };
                MeshBooleanOptions silent = new();
                _ = Mesh.CreateBooleanUnion(meshes, reported, out _);
                _ = Mesh.CreateBooleanUnion(meshes, silent, out _);
                return reported.OpenResults.Length + {|TRZ2036:silent.OpenResults|}.Length;
            }

            internal static int Optional(Mesh[] meshes) {
                MeshBooleanOptions options = new();
                _ = Mesh.CreateBooleanUnion(meshes, options, out _);
                return options.OpenResults?.Length ?? 0;
            }
        }
        """);

    [Fact]
    public Task APointIntersectionHasNoOverlapIntervalOrSecondEndpoint()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;
        using Rhino.Geometry.Intersect;

        internal static class Intersections {
            internal static Interval Invalid(IntersectionEvent hit) {
                IntersectionEvent alias = hit;
                return hit.IsPoint ? {|TRZ2036:alias.OverlapA|} : hit.OverlapA;
            }

            internal static Point3d Endpoint(IntersectionEvent hit)
                => hit.IsOverlap ? hit.PointB2 : {|TRZ2036:hit.PointB2|};

            internal static Interval Unknown(IntersectionEvent hit, IntersectionEvent other)
                => other.IsPoint ? hit.OverlapB : default;
        }
        """);

    [Fact]
    public Task AnOrthogonalProjectionNeedsItsPlaneForOrientation()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Curves {
            internal static CurveOrientation Collapsed(Curve curve)
                => {|TRZ2036:Curve.ProjectToPlane(curve, Plane.WorldYZ)!.ClosedCurveOrientation()|};

            internal static CurveOrientation Oriented(Curve curve)
                => Curve.ProjectToPlane(curve, Plane.WorldYZ)!.ClosedCurveOrientation(Plane.WorldYZ);

            internal static CurveOrientation Planar(Curve curve)
                => Curve.ProjectToPlane(curve, Plane.WorldXY)!.ClosedCurveOrientation();
        }
        """);
}
