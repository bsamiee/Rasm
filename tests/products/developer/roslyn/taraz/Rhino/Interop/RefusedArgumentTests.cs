using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.Interop;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RefusedArgumentTests : CodeFixVerifier<RefusedArgumentRule, RhinoCodeFix, CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix>, DefaultVerifier> {
    private static readonly (string Path, string Content) s_arguments = MetadataReferences.Table(typeof(RhinoCodeFix).Assembly, "Arguments.Rhino.txt");

    [Fact]
    public Task ApplicationCurvatureStylesDoNotUseTheGeometryValues()
        => VerifyAsync("""
            using Rhino.ApplicationSettings;
            using Rhino.Geometry;

            internal static class Curvatures {
                internal static void Compute(Mesh mesh, CurvatureAnalysisSettings.CurvatureStyle application) {
                    mesh.ComputeCurvatureApproximation({|TNET0207:(int)application|}, out _);
                    mesh.ComputeCurvatureApproximation((int)CurvatureStyle.GaussianCurvature, out _);
                }
            }
            """);

    [Fact]
    public Task ADetailObjectIdCannotAddressItsViewport()
        => VerifyAsync("""
            using System;
            using Rhino.DocObjects;

            internal static class Layers {
                internal static void Visibility(Layer layer, DetailViewObject detail) {
                    layer.SetPerViewportVisible(visible: true, viewportId: {|TNET0207:detail.Id|});
                    _ = layer.PerViewportIsVisible({|TNET0207:detail.Id|});
                    layer.SetPerViewportVisible(detail.Viewport.Id, true);
                    _ = layer.PerViewportIsVisible(Guid.Empty);
                }
            }
            """);

    [Fact]
    public Task TheFirstAndLastCurvatureKindsAreBothValid()
        => VerifyAsync("""
            using Rhino.Geometry;

            internal static class Curvatures {
                internal static void Compute(Mesh mesh) {
                    mesh.ComputeCurvatureApproximation(perVertexCurvatures: out _, type: {|TNET0207:0|});
                    mesh.ComputeCurvatureApproximation(1, out _);
                    mesh.ComputeCurvatureApproximation(4, out _);
                    mesh.ComputeCurvatureApproximation({|TNET0207:4 + 1|}, out _);
                }
            }
            """);

    [Fact]
    public Task ReportingOneInvalidBlendEndDoesNotImplicateTheOtherEnd()
        => VerifyAsync("""
            using Rhino.Geometry;

            internal static class Blends {
                internal static Curve Start(Curve start, Curve end)
                    => Curve.CreateBlendCurve(
                        curve1: end, t1: 0, reverse1: true, continuity1: BlendContinuity.Curvature,
                        curve0: start, t0: 1, reverse0: false, continuity0: {|#0:BlendContinuity.G3|});

                internal static Curve End(Curve start, Curve end)
                    => Curve.CreateBlendCurve(start, 1, false, BlendContinuity.Curvature, end, 0, true, {|#1:BlendContinuity.G4|});
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("Curve.CreateBlendCurve", "BlendContinuity.G3", "continuity0", "blends with G0, G1, or G2 alone"),
            Diagnostic().WithLocation(1).WithArguments("Curve.CreateBlendCurve", "BlendContinuity.G4", "continuity1", "blends with G0, G1, or G2 alone"));

    [Fact]
    public Task NeitherDocumentNorArchiveBakesCanBeFoundAgainWithAnEmptyKey()
        => VerifyAsync("""
            using System;
            using Grasshopper2.Bake;
            using Rhino;
            using Rhino.FileIO;

            internal static class Baking {
                internal static BakeContext Live(RhinoDoc doc) => new("Frame", {|TNET0207:Guid.Empty|}, doc);
                internal static BakeContext Archive(File3dm file) => new("Frame", {|TNET0207:new Guid()|}, file);
                internal static BakeContext Named(Guid key, File3dm file) => new("Frame", key, file);
            }
            """);

    [Fact]
    public Task TheSpreadDenominatorExcludesAnOpenIntervalAroundZero()
        => VerifyAsync("""
            using Grasshopper2.Types.Numeric;

            internal static class Angles {
                internal static void Boundaries() {
                    const double limit = 1e-128;
                    _ = Angle.FromSpread(0, -limit);
                    _ = Angle.FromSpread(0, {|TNET0207:-limit / 2|});
                    _ = Angle.FromSpread(diagonalQuadrance: {|TNET0207:limit / 2|}, verticalQuadrance: 0);
                    _ = Angle.FromSpread(0, limit);
                }
            }
            """);

    [Fact]
    public Task ASpreadAndASlopeHaveDifferentLowerBounds()
        => VerifyAsync("""
            using Grasshopper2.Types.Numeric;

            internal static class Angles {
                internal static void Boundaries() {
                    _ = Angle.FromSpread({|TNET0207:-2e-64|});
                    _ = Angle.FromSpread(-1e-64);
                    _ = Angle.FromSpread(1);
                    _ = Angle.FromSpread({|TNET0207:1.0000000000000002|});
                    _ = Angle.FromSlope(rise: 1, run: {|TNET0207:-0d|});
                    _ = Angle.FromSlope(1, 0);
                    _ = Angle.FromSlope(0);
                }
            }
            """);

    [Fact]
    public Task AFormatBindsDecimalLimitsAndThresholdsByName()
        => VerifyAsync("""
            using Grasshopper2.Types.Numeric;

            internal static class Formats {
                internal static NumberFormat Refused() => new(
                    false, false, false, false, false,
                    maximumDecimals: {|TNET0207:3|}, minimumDecimals: 4, roundLastDecimal: false,
                    mantissaMinimumDecimals: 3, mantissaMaximumDecimals: {|TNET0207:2|},
                    eNotationLowerLimit: {|TNET0207:1|}, eNotationUpperLimit: {|TNET0207:101|}, eNotationSuperscript: false);

                internal static NumberFormat Boundary() => new(
                    false, false, false, false, false, 0, 16, false, 0, 10, -100, 100, false);
            }
            """);

    [Fact]
    public Task BaseRenderParameterWritesUseTheVariantTypes()
        => VerifyAsync("""
            using Rhino.Render;

            internal abstract class Material : RenderMaterial {
                internal bool Invalid(decimal amount) => base.SetParameter("amount", {|TNET0207:amount|});
                internal bool Numeric(double amount) => base.SetParameter("amount", amount);
                internal bool Pooled(byte[] bytes) => base.SetParameter("bytes", bytes);

                internal bool Arbitrary(RenderContent content, decimal amount) => content.SetParameter("amount", amount);
            }
            """);

    [Fact]
    public Task DocumentClipboardMethodsCannotAccessAnInstanceClipboard()
        => VerifyAsync("""
            using Grasshopper2.Doc;

            internal static class Transfer {
                internal static void Copy(DocumentMethods methods, PasteBehaviour behaviour) {
                    const ClipboardKind local = ClipboardKind.Instance;
                    methods.CopySelection({|TNET0207:local|});
                    methods.PasteFromClipboard({|TNET0207:ClipboardKind.Instance|}, behaviour);
                    methods.CopySelection(ClipboardKind.Local);
                    methods.PasteFromClipboard(ClipboardKind.Global, behaviour);
                }
            }
            """);

    [Fact]
    public Task SdkOperationsRequireArgumentsFromTheirOwners()
        => VerifyAsync("""
            using Grasshopper2.Undo;
            using Grasshopper2.Undo.Actions;
            using Rhino.Runtime.RhinoAccounts;

            internal static class Edits {
                internal static void Record(History history, VerbNoun name, ObjectAction owned, Action other) {
                    history.Do(action: {|TNET0207:owned|}, name: name);
                    history.Do(name, other);
                }
            }

            internal static class Accounts {
                internal static void Read(IRhinoAccountsManager manager, string client) {
                    manager.TryGetAuthTokens(client, {|TNET0207:new SecretKey()|});
                    RhinoAccountsManager.TryGetAuthTokens(client, {|TNET0207:new SecretKey()|});
                    manager.ExecuteProtectedCode(key => ReadWithKey(manager, client, key));
                }

                private static void ReadWithKey(IRhinoAccountsManager manager, string client, SecretKey key)
                    => manager.TryGetAuthTokens(client, key);
            }
            """);

    [Fact]
    public Task AResidualToleranceCanBeZeroButCannotBeNegative()
        => VerifyAsync("""
            using Rhino.Geometry;

            internal static class Systems {
                private const double Gap = 1.0 / 1024;

                internal static double[]? Solve(Matrix matrix, double[] rhs)
                    => matrix.BackSolve(b: rhs, zeroTolerance: {|TNET0207:-Gap|});

                internal static Point3d[]? Solve(Matrix matrix, Point3d[] rhs)
                    => matrix.BackSolvePoints({|TNET0207:double.NaN|}, rhs);

                internal static double[]? Exact(Matrix matrix, double[] rhs) => matrix.BackSolve(-0.0, rhs);

                internal static Point3d[]? Approximate(Matrix matrix, Point3d[] rhs) => matrix.BackSolvePoints(Gap, rhs);
            }
            """);

    [Fact]
    public Task ASequenceWithAMissingMeshCannotReplaceSingleAppends()
        => VerifyAsync("""
            using System.Collections.Generic;
            using System.Linq;
            using Rhino.Geometry;

            internal static class Joins {
                internal static void Join(Mesh joined, Mesh first, Mesh last, IEnumerable<Mesh?> parts) {
                    joined.Append({|TNET0207:new List<Mesh> { first, null!, last }|});
                    joined.Append({|TNET0207:[first, default!, last]|});
                    joined.Append(new Mesh[] { first, last });
                    joined.Append(parts.OfType<Mesh>());
                    foreach (Mesh? part in parts) joined.Append(part);
                }
            }
            """);

    [Fact]
    public Task TheOverloadDeterminesWhetherNullIsAnEmptyInput()
        => VerifyAsync("""
            using Rhino.Geometry;

            internal static class Joins {
                internal static void Join(Mesh joined) {
                    joined.Append(default(Mesh));
                    joined.Append({|TNET0207:default(Mesh[])|});
                }
            }
            """);

    [Fact]
    public Task DiscardingTheResultCannotMakeANullModeClearAnOverride()
        => VerifyAsync("""
            using System;
            using Rhino.Display;
            using Rhino.DocObjects;

            internal static class Overrides {
                internal static bool Apply(ObjectAttributes target, Guid viewport, DisplayModeDescription mode) {
                    DisplayModeDescription selected = default!;
                    _ = target.SetDisplayModeOverride(rhinoViewportId: viewport, mode: {|TNET0207:selected|});
                    selected = mode;
                    return target.SetDisplayModeOverride(selected, viewport);
                }

                internal static void Clear(ObjectAttributes target) {
                    target.SetDisplayModeOverride({|TNET0207:null|});
                    target.RemoveDisplayModeOverride();
                }

                internal static bool Apply(ObjectAttributes? target, DisplayModeDescription mode)
                    => target?.SetDisplayModeOverride(mode) ?? false;
            }
            """);

    [Fact]
    public Task TheOverloadWithExplicitObserversAlwaysSelectsSerialReduction()
        => VerifyAsync("""
            using System;
            using System.Threading;
            using Rhino.Geometry;

            internal static class Reductions {
                internal static bool RequestedWorker(Mesh mesh, CancellationToken token, IProgress<double> progress)
                    => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: {|TNET0207:true|});

                internal static bool RequestedSerial(Mesh mesh, CancellationToken token, IProgress<double> progress)
                    => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: false);
            }
            """);

    private static Task VerifyAsync(string source, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> test = new() {
            TestState = { AdditionalFiles = { s_arguments } },
            TestCode = source,
        };
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
