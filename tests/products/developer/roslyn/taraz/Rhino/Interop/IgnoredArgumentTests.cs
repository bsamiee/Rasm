using Taraz.Rhino.Interop;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class IgnoredArgumentTests : RhinoRuleTest<IgnoredArgumentRule> {

    // --- [MESHES]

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
                    Task.Run(() => {|TRH0402:second.Split(cutters, alias)|}));
            }

            internal static Task Independent(Mesh first, Mesh second, Mesh[] cutters)
                => Task.WhenAll(
                    Task.Run(() => first.Split(cutters, new MeshSplitOptions { RequestOpenCutEnds = true })),
                    Task.Run(() => second.Split(cutters, new MeshSplitOptions { RequestOpenCutEnds = true })));
        }
        """);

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
                return reported.OpenResults.Length + {|TRH0402:silent.OpenResults|}.Length;
            }

            internal static int Optional(Mesh[] meshes) {
                MeshBooleanOptions options = new();
                _ = Mesh.CreateBooleanUnion(meshes, options, out _);
                return options.OpenResults?.Length ?? 0;
            }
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

    // --- [CURVES]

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
    public Task APointIntersectionHasNoOverlapIntervalOrSecondEndpoint()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;
        using Rhino.Geometry.Intersect;

        internal static class Intersections {
            internal static Interval Invalid(IntersectionEvent hit) {
                IntersectionEvent alias = hit;
                return hit.IsPoint ? {|TRH0402:alias.OverlapA|} : hit.OverlapA;
            }

            internal static Point3d Endpoint(IntersectionEvent hit)
                => hit.IsOverlap ? hit.PointB2 : {|TRH0402:hit.PointB2|};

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
                => {|TRH0402:Curve.ProjectToPlane(curve, Plane.WorldYZ)!.ClosedCurveOrientation()|};

            internal static CurveOrientation Oriented(Curve curve)
                => Curve.ProjectToPlane(curve, Plane.WorldYZ)!.ClosedCurveOrientation(Plane.WorldYZ);

            internal static CurveOrientation Planar(Curve curve)
                => Curve.ProjectToPlane(curve, Plane.WorldXY)!.ClosedCurveOrientation();
        }
        """);

    [Fact]
    public Task FieldTypesAreIndependentOfVariantConversions()
        => VerifySourceAsync("""
            using Rhino.Render.Fields;
            using Rhino.Display;

            internal static class Values {
                internal static T Read<T>(Field field) => field.GetValue<T>();
                internal static void Read(Field field) {
                    _ = {|TRH0402:field.GetValue<decimal>()|};
                    _ = {|TRH0402:field.GetValue<int?>()|};
                    _ = {|TRH0402:field.GetValue<System.Drawing.Color>()|};
                    _ = {|TRH0402:field.GetValue<object>()|};
                    _ = field.GetValue<Color4f>();
                    _ = field.GetValue<byte[]>();
                    _ = field.GetValue<string>();
                }
            }
            """);

    [Fact]
    public Task AnOutputCanUseTheInputIdentifierButNeedsItsOwnWriteChannel()
        => VerifySourceAsync("""
            using Rhino.Render.PostEffects;
            using System;

            internal static class Effect {
                internal static void Process(PostEffectPipeline pipeline, Guid id, bool write) {
                    var input = pipeline.GetChannelForRead(id);
                    var output = pipeline.GetChannelForWrite(id);
                    var pixels = input.CPU();
                    {|TRH0402:pixels|}.SetValue(0, 0, 1f);
                    using var gpu = input.GPU();
                    gpu.CopyTo({|TRH0402:pixels|});
                    {|TRH0402:gpu|}.Close();
                    {|TRH0402:input|}.Commit();
                    var selected = write ? output : input;
                    selected.Commit();
                    using var clone = pixels.Clone();
                    clone.SetValue(0, 0, 1f);
                    gpu.CopyTo(output.CPU());
                    output.Commit();
                }
            }
            """);

    [Fact]
    public Task BorrowedMetalReferencesRemainUnderPipelineControl()
        => VerifySourceAsync("""
            using Metal;
            using ObjCRuntime;
            using Rhino.Display;

            internal static class Drawing {
                internal static void Draw(DisplayPipeline pipeline, nint retained, IMTLCommandEncoder created) {
                    _ = Runtime.GetINativeObject<IMTLDevice>(pipeline.GetMetalDevice(), owns: {|TRH0402:true|});
                    _ = Runtime.GetNSObject<Foundation.NSObject>(pipeline.GetMetalDevice(), owns: {|TRH0402:true|});
                    _ = Runtime.GetNSObject(pipeline.GetMetalDevice(), owns: {|TRH0402:true|});
                    _ = Runtime.GetNSObject<Foundation.NSObject>(pipeline.GetMetalDevice(), owns: false);
                    var current = Runtime.GetINativeObject<IMTLRenderCommandEncoder>(pipeline.GetMetalRenderCommandEncoder(), owns: false);
                    {|TRH0402:current|}!.EndEncoding();
                    _ = Runtime.GetINativeObject<IMTLCommandQueue>(retained, owns: true);
                    created.EndEncoding();
                }
            }
            """);

    [Fact]
    public Task OnlyTheContentUnderConstructionMustDelayChildAttachment()
        => VerifySourceAsync("""
            using Rhino.Render;
            using System;

            internal abstract class Material : RenderMaterial {
                protected Material(RenderContent sibling, RenderContent child) {
                    {|TRH0402:SetChild(child, "opacity")|};
                    sibling.SetChild(child, "opacity");
                    Action later = () => SetChild(child, "opacity");
                }
            }
            """);
}
