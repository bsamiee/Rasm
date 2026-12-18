using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.Rhino;

public sealed class ArgumentContracts {
    internal (string Path, string Content) General { get; } = Read(typeof(RefusedArgumentRule), "Arguments.txt");

    internal (string Path, string Content) Rhino { get; } = Read(typeof(UncheckedKeyReadRule), "Arguments.Rhino.txt");

    private static (string Path, string Content) Read(Type rule, string name) {
        string path = Path.Join(MetadataReferences.RepositoryRoot, "products/developer/roslyn/taraz", rule.Assembly.GetName().Name, "buildTransitive", name);
        return (path, File.ReadAllText(path));
    }
}

public sealed class RefusedArgumentTests(ArgumentContracts contracts)
    : CodeFixVerifier<RefusedArgumentRule, RhinoCodeFix, CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix>, DefaultVerifier>, IClassFixture<ArgumentContracts> {
    [Fact]
    public Task ApplicationCurvatureStylesDoNotUseTheGeometryValues()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Rhino.ApplicationSettings;
                using Rhino.Geometry;

                internal static class Curvatures {
                    internal static void Compute(Mesh mesh, CurvatureAnalysisSettings.CurvatureStyle application) {
                        mesh.ComputeCurvatureApproximation({|TRZ3051:(int)application|}, out _);
                        mesh.ComputeCurvatureApproximation((int)CurvatureStyle.GaussianCurvature, out _);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ADetailObjectIdCannotAddressItsViewport()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using System;
                using Rhino.DocObjects;

                internal static class Layers {
                    internal static void Visibility(Layer layer, DetailViewObject detail) {
                        layer.SetPerViewportVisible(visible: true, viewportId: {|TRZ3051:detail.Id|});
                        _ = layer.PerViewportIsVisible({|TRZ3051:detail.Id|});
                        layer.SetPerViewportVisible(detail.Viewport.Id, true);
                        _ = layer.PerViewportIsVisible(Guid.Empty);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheFirstAndLastCurvatureKindsAreBothValid()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Rhino.Geometry;

                internal static class Curvatures {
                    internal static void Compute(Mesh mesh) {
                        mesh.ComputeCurvatureApproximation(perVertexCurvatures: out _, type: {|TRZ3051:0|});
                        mesh.ComputeCurvatureApproximation(1, out _);
                        mesh.ComputeCurvatureApproximation(4, out _);
                        mesh.ComputeCurvatureApproximation({|TRZ3051:4 + 1|}, out _);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportingOneInvalidBlendEndDoesNotImplicateTheOtherEnd()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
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
            ExpectedDiagnostics = {
                Diagnostic().WithLocation(0).WithArguments("Curve.CreateBlendCurve", "BlendContinuity.G3", "continuity0", "blends with G0, G1, or G2 alone"),
                Diagnostic().WithLocation(1).WithArguments("Curve.CreateBlendCurve", "BlendContinuity.G4", "continuity1", "blends with G0, G1, or G2 alone"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task NeitherDocumentNorArchiveBakesCanBeFoundAgainWithAnEmptyKey()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using System;
                using Grasshopper2.Bake;
                using Rhino;
                using Rhino.FileIO;

                internal static class Baking {
                    internal static BakeContext Live(RhinoDoc doc) => new("Frame", {|TRZ3051:Guid.Empty|}, doc);
                    internal static BakeContext Archive(File3dm file) => new("Frame", {|TRZ3051:new Guid()|}, file);
                    internal static BakeContext Named(Guid key, File3dm file) => new("Frame", key, file);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheSpreadDenominatorExcludesAnOpenIntervalAroundZero()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Angles {
                    internal static void Boundaries() {
                        const double limit = 1e-128;
                        _ = Angle.FromSpread(0, -limit);
                        _ = Angle.FromSpread(0, {|TRZ3051:-limit / 2|});
                        _ = Angle.FromSpread(diagonalQuadrance: {|TRZ3051:limit / 2|}, verticalQuadrance: 0);
                        _ = Angle.FromSpread(0, limit);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ASpreadAndASlopeHaveDifferentLowerBounds()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Angles {
                    internal static void Boundaries() {
                        _ = Angle.FromSpread({|TRZ3051:-2e-64|});
                        _ = Angle.FromSpread(-1e-64);
                        _ = Angle.FromSpread(1);
                        _ = Angle.FromSpread({|TRZ3051:1.0000000000000002|});
                        _ = Angle.FromSlope(rise: 1, run: {|TRZ3051:-0d|});
                        _ = Angle.FromSlope(1, 0);
                        _ = Angle.FromSlope(0);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AFormatBindsDecimalLimitsAndThresholdsByName()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Formats {
                    internal static NumberFormat Refused() => new(
                        false, false, false, false, false,
                        maximumDecimals: {|TRZ3051:3|}, minimumDecimals: 4, roundLastDecimal: false,
                        mantissaMinimumDecimals: 3, mantissaMaximumDecimals: {|TRZ3051:2|},
                        eNotationLowerLimit: {|TRZ3051:1|}, eNotationUpperLimit: {|TRZ3051:101|}, eNotationSuperscript: false);

                    internal static NumberFormat Boundary() => new(
                        false, false, false, false, false, 0, 16, false, 0, 10, -100, 100, false);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task BaseRenderParameterWritesUseTheVariantTypes()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Rhino.Render;

                internal abstract class Material : RenderMaterial {
                    internal bool Invalid(decimal amount) => base.SetParameter("amount", {|TRZ3051:amount|});
                    internal bool Numeric(double amount) => base.SetParameter("amount", amount);
                    internal bool Pooled(byte[] bytes) => base.SetParameter("bytes", bytes);

                    internal bool Arbitrary(RenderContent content, decimal amount) => content.SetParameter("amount", amount);

                    internal bool Slot(string slot, object variant) => base.SetChildSlotParameter(
                        slot, "amount", variant, ExtraRequirementsSetContexts.Program);

                    internal bool InvalidSlot(string slot) => base.SetChildSlotParameter(
                        slot, "amount", 0.5, ExtraRequirementsSetContexts.Program);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task DocumentClipboardMethodsCannotAccessAnInstanceClipboard()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Grasshopper2.Doc;

                internal static class Transfer {
                    internal static void Copy(DocumentMethods methods, PasteBehaviour behaviour) {
                        const ClipboardKind local = ClipboardKind.Instance;
                        methods.CopySelection({|TRZ3051:local|});
                        methods.PasteFromClipboard({|TRZ3051:ClipboardKind.Instance|}, behaviour);
                        methods.CopySelection(ClipboardKind.Local);
                        methods.PasteFromClipboard(ClipboardKind.Global, behaviour);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task SdkOperationsRequireArgumentsFromTheirOwners()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Grasshopper2.Undo;
                using Grasshopper2.Undo.Actions;
                using Rhino.Runtime.RhinoAccounts;

                internal static class Edits {
                    internal static void Record(History history, VerbNoun name, ObjectAction owned, Action other) {
                        history.Do(action: {|TRZ3051:owned|}, name: name);
                        history.Do(name, other);
                    }
                }

                internal static class Accounts {
                    internal static void Read(IRhinoAccountsManager manager, string client) {
                        manager.TryGetAuthTokens(client, {|TRZ3051:new SecretKey()|});
                        RhinoAccountsManager.TryGetAuthTokens(client, {|TRZ3051:new SecretKey()|});
                        manager.ExecuteProtectedCode(key => ReadWithKey(manager, client, key));
                    }

                    private static void ReadWithKey(IRhinoAccountsManager manager, string client, SecretKey key)
                        => manager.TryGetAuthTokens(client, key);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AResidualToleranceCanBeZeroButCannotBeNegative()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Rhino;
                using Rhino.Geometry;

                internal static class Systems {
                    private const double Gap = 1.0 / 1024;

                    internal static double[]? Solve(Matrix matrix, double[] rhs)
                        => matrix.BackSolve(b: rhs, zeroTolerance: {|TRZ3051:-Gap|});

                    internal static Point3d[]? Solve(Matrix matrix, Point3d[] rhs)
                        => matrix.BackSolvePoints({|TRZ3051:double.NaN|}, rhs);

                    internal static double[]? Exact(Matrix matrix, double[] rhs) => matrix.BackSolve(-0.0, rhs);

                    internal static Point3d[]? Approximate(Matrix matrix, Point3d[] rhs) => matrix.BackSolvePoints(Gap, rhs);

                    internal static Curve[] Join(RhinoDoc doc, Curve[] parts, bool fine)
                        => Curve.JoinCurves(parts, fine ? 0.01 : doc.ModelAbsoluteTolerance);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ASequenceWithAMissingMeshCannotReplaceSingleAppends()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using System.Collections.Generic;
                using System.Linq;
                using Rhino.Geometry;

                internal static class Joins {
                    internal static void Join(Mesh joined, Mesh first, Mesh last, IEnumerable<Mesh?> parts) {
                        joined.Append({|TRZ3051:new List<Mesh> { first, null!, last }|});
                        joined.Append({|TRZ3051:[first, default!, last]|});
                        joined.Append(new Mesh[] { first, last });
                        joined.Append(parts.OfType<Mesh>());
                        foreach (Mesh? part in parts) joined.Append(part);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheOverloadDeterminesWhetherNullIsAnEmptyInput()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using Rhino.Geometry;

                internal static class Joins {
                    internal static void Join(Mesh joined) {
                        joined.Append(default(Mesh));
                        joined.Append({|TRZ3051:default(Mesh[])|});
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task DiscardingTheResultCannotMakeANullModeClearAnOverride()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using System;
                using Rhino.Display;
                using Rhino.DocObjects;

                internal static class Overrides {
                    internal static bool Apply(ObjectAttributes target, Guid viewport, DisplayModeDescription mode) {
                        DisplayModeDescription selected = default!;
                        _ = target.SetDisplayModeOverride(rhinoViewportId: viewport, mode: {|TRZ3051:selected|});
                        selected = mode;
                        return target.SetDisplayModeOverride(selected, viewport);
                    }

                    internal static void Clear(ObjectAttributes target) {
                        target.SetDisplayModeOverride({|TRZ3051:null|});
                        target.RemoveDisplayModeOverride();
                    }

                    internal static bool Apply(ObjectAttributes? target, DisplayModeDescription mode)
                        => target?.SetDisplayModeOverride(mode) ?? false;
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheOverloadWithExplicitObserversAlwaysSelectsSerialReduction()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Rhino } },
            TestCode = """
                using System;
                using System.Threading;
                using Rhino.Geometry;

                internal static class Reductions {
                    internal static bool RequestedWorker(Mesh mesh, CancellationToken token, IProgress<double> progress)
                        => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: {|TRZ3051:true|});

                    internal static bool RequestedSerial(Mesh mesh, CancellationToken token, IProgress<double> progress)
                        => mesh.Reduce(500, true, 10, false, token, progress, out _, threaded: false);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
