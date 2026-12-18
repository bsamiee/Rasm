using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class ArgumentContracts {
    public ArgumentContracts() {
        string path = Path.Join(MetadataReferences.RepositoryRoot, "products/developer/roslyn",
            typeof(RefusedArgumentRule).Assembly.GetName().Name, "buildTransitive/Arguments.Rhino.txt");
        Source = (path, File.ReadAllText(path));
    }

    internal (string Path, string Content) Source { get; }
}

public sealed class RefusedArgumentTests(ArgumentContracts contracts) : CodeFixVerifier<RefusedArgumentRule, RhinoCodeFix, CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix>, DefaultVerifier>, IClassFixture<ArgumentContracts> {
    [Fact]
    public Task ApplicationCurvatureStylesDoNotUseTheGeometryValues()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Rhino.ApplicationSettings;
                using Rhino.Geometry;

                internal static class Curvatures {
                    internal static void Compute(Mesh mesh, CurvatureAnalysisSettings.CurvatureStyle application) {
                        mesh.ComputeCurvatureApproximation({|TRZ2045:(int)application|}, out _);
                        mesh.ComputeCurvatureApproximation((int)CurvatureStyle.GaussianCurvature, out _);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ADetailObjectIdCannotAddressItsViewport()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using System;
                using Rhino.DocObjects;

                internal static class Layers {
                    internal static void Visibility(Layer layer, DetailViewObject detail) {
                        layer.SetPerViewportVisible(visible: true, viewportId: {|TRZ2045:detail.Id|});
                        _ = layer.PerViewportIsVisible({|TRZ2045:detail.Id|});
                        layer.SetPerViewportVisible(detail.Viewport.Id, true);
                        _ = layer.PerViewportIsVisible(Guid.Empty);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheFirstAndLastCurvatureKindsAreBothValid()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Rhino.Geometry;

                internal static class Curvatures {
                    internal static void Compute(Mesh mesh) {
                        mesh.ComputeCurvatureApproximation(perVertexCurvatures: out _, type: {|TRZ2045:0|});
                        mesh.ComputeCurvatureApproximation(1, out _);
                        mesh.ComputeCurvatureApproximation(4, out _);
                        mesh.ComputeCurvatureApproximation({|TRZ2045:4 + 1|}, out _);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportingOneInvalidBlendEndDoesNotImplicateTheOtherEnd()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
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
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using System;
                using Grasshopper2.Bake;
                using Rhino;
                using Rhino.FileIO;

                internal static class Baking {
                    internal static BakeContext Live(RhinoDoc doc) => new("Frame", {|TRZ2045:Guid.Empty|}, doc);
                    internal static BakeContext Archive(File3dm file) => new("Frame", {|TRZ2045:new Guid()|}, file);
                    internal static BakeContext Named(Guid key, File3dm file) => new("Frame", key, file);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheSpreadDenominatorExcludesAnOpenIntervalAroundZero()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Angles {
                    internal static void Boundaries() {
                        const double limit = 1e-128;
                        _ = Angle.FromSpread(0, -limit);
                        _ = Angle.FromSpread(0, {|TRZ2045:-limit / 2|});
                        _ = Angle.FromSpread(diagonalQuadrance: {|TRZ2045:limit / 2|}, verticalQuadrance: 0);
                        _ = Angle.FromSpread(0, limit);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ASpreadAndASlopeHaveDifferentLowerBounds()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Angles {
                    internal static void Boundaries() {
                        _ = Angle.FromSpread({|TRZ2045:-2e-64|});
                        _ = Angle.FromSpread(-1e-64);
                        _ = Angle.FromSpread(1);
                        _ = Angle.FromSpread({|TRZ2045:1.0000000000000002|});
                        _ = Angle.FromSlope(rise: 1, run: {|TRZ2045:-0d|});
                        _ = Angle.FromSlope(1, 0);
                        _ = Angle.FromSlope(0);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AFormatBindsDecimalLimitsAndThresholdsByName()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Grasshopper2.Types.Numeric;

                internal static class Formats {
                    internal static NumberFormat Refused() => new(
                        false, false, false, false, false,
                        maximumDecimals: {|TRZ2045:3|}, minimumDecimals: 4, roundLastDecimal: false,
                        mantissaMinimumDecimals: 3, mantissaMaximumDecimals: {|TRZ2045:2|},
                        eNotationLowerLimit: {|TRZ2045:1|}, eNotationUpperLimit: {|TRZ2045:101|}, eNotationSuperscript: false);

                    internal static NumberFormat Boundary() => new(
                        false, false, false, false, false, 0, 16, false, 0, 10, -100, 100, false);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task BaseRenderParameterWritesUseTheVariantTypes()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Rhino.Render;

                internal abstract class Material : RenderMaterial {
                    internal bool Invalid(decimal amount) => base.SetParameter("amount", {|TRZ2045:amount|});
                    internal bool Numeric(double amount) => base.SetParameter("amount", amount);
                    internal bool Pooled(byte[] bytes) => base.SetParameter("bytes", bytes);

                    internal bool Arbitrary(RenderContent content, decimal amount) => content.SetParameter("amount", amount);

                    internal bool Slot(string slot, object variant) => base.SetChildSlotParameter(
                        slot, "amount", variant, ExtraRequirementsSetContexts.Program);

                    internal bool InvalidSlot(string slot) => base.SetChildSlotParameter(
                        slot, "amount", {|TRZ2045:0.5|}, ExtraRequirementsSetContexts.Program);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task DocumentClipboardMethodsCannotAccessAnInstanceClipboard()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Grasshopper2.Doc;

                internal static class Transfer {
                    internal static void Copy(DocumentMethods methods, PasteBehaviour behaviour) {
                        const ClipboardKind local = ClipboardKind.Instance;
                        methods.CopySelection({|TRZ2045:local|});
                        methods.PasteFromClipboard({|TRZ2045:ClipboardKind.Instance|}, behaviour);
                        methods.CopySelection(ClipboardKind.Local);
                        methods.PasteFromClipboard(ClipboardKind.Global, behaviour);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task SdkOperationsRequireArgumentsFromTheirOwners()
        => new CSharpCodeFixTest<RefusedArgumentRule, RhinoCodeFix> {
            TestState = { AdditionalFiles = { contracts.Source } },
            TestCode = """
                using Grasshopper2.Undo;
                using Grasshopper2.Undo.Actions;
                using Rhino.Runtime.RhinoAccounts;

                internal static class Edits {
                    internal static void Record(History history, VerbNoun name, ObjectAction owned, Action other) {
                        history.Do(action: {|TRZ2045:owned|}, name: name);
                        history.Do(name, other);
                    }
                }

                internal static class Accounts {
                    internal static void Read(IRhinoAccountsManager manager, string client) {
                        manager.TryGetAuthTokens(client, {|TRZ2045:new SecretKey()|});
                        RhinoAccountsManager.TryGetAuthTokens(client, {|TRZ2045:new SecretKey()|});
                        manager.ExecuteProtectedCode(key => ReadWithKey(manager, client, key));
                    }

                    private static void ReadWithKey(IRhinoAccountsManager manager, string client, SecretKey key)
                        => manager.TryGetAuthTokens(client, key);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
