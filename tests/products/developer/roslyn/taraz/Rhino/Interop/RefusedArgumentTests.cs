using Taraz.CSharp.Interop;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RefusedArgumentTests : RhinoRuleTest<RefusedArgumentRule> {

    // --- [RANGES]

    [Fact]
    public Task TheFirstAndLastCurvatureKindsAreBothValid()
        => VerifySourceAsync("""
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
    public Task TheSpreadDenominatorExcludesAnOpenIntervalAroundZero()
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
    public Task AResidualToleranceCanBeZeroButCannotBeNegative()
        => VerifySourceAsync("""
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

    // --- [VALUES]

    [Fact]
    public Task ReportingOneInvalidBlendEndDoesNotImplicateTheOtherEnd()
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
    public Task DocumentClipboardMethodsCannotAccessAnInstanceClipboard()
        => VerifySourceAsync("""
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
    public Task TheOverloadWithExplicitObserversAlwaysSelectsSerialReduction()
        => VerifySourceAsync("""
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

    // --- [ORIGINS]

    [Fact]
    public Task ApplicationCurvatureStylesDoNotUseTheGeometryValues()
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
    public Task BaseRenderParameterWritesUseTheVariantTypes()
        => VerifySourceAsync("""
            using Rhino.Render;

            internal abstract class Material : RenderMaterial {
                internal bool Invalid(decimal amount) => base.SetParameter("amount", {|TNET0207:amount|});
                internal bool Numeric(double amount) => base.SetParameter("amount", amount);
                internal bool Pooled(byte[] bytes) => base.SetParameter("bytes", bytes);

                internal bool Arbitrary(RenderContent content, decimal amount) => content.SetParameter("amount", amount);
            }
            """);

    [Fact]
    public Task SdkOperationsRequireArgumentsFromTheirOwners()
        => VerifySourceAsync("""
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

    // --- [NULLS]

    [Fact]
    public Task ASequenceWithAMissingMeshCannotReplaceSingleAppends()
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
        => VerifySourceAsync("""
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
    public Task ASerialBelongsToOneDomainEvenWhenCopied()
        => VerifySourceAsync("""
            using Rhino;
            using Rhino.Input;
            using Rhino.Display;
            using Rhino.DocObjects;
            using Rhino.Commands;

            internal static class SerialNumbers {
                internal static void Use(CommandLineEventArgs args, RhinoDoc doc, UndoRedoEventArgs record, RhinoObject obj, bool choose,
                    ObjRef reference, DocumentEventArgs document, CustomUndoEventArgs edit) {
                    var serial = args.ScriptSerialNumber;
                    RhinoApp.RunScript({|TNET0207:reference.RuntimeSerialNumber|}, "_Line", false);
                    RhinoApp.PostCancelEvent({|TNET0207:edit.UndoSerialNumber|});
                    RhinoApp.PostEnterEvent({|TNET0207:serial|}, false);
                    RhinoApp.PostCancelEvent(document.DocumentSerialNumber);
                    _ = RhinoObject.FromRuntimeSerialNumber({|TNET0207:document.DocumentSerialNumber|});
                    RhinoApp.RunScript({|TNET0207:serial|}, "_Line", false);
                    _ = RhinoDoc.FromRuntimeSerialNumber({|TNET0207:choose ? serial : obj.RuntimeSerialNumber|});
                    _ = RhinoView.FromRuntimeSerialNumber({|TNET0207:doc.CurrentUndoRecordSerialNumber|});
                    _ = RhinoObject.FromRuntimeSerialNumber({|TNET0207:record.DocumentSerialNumber|});
                    _ = doc.Objects.Find({|TNET0207:doc.RuntimeSerialNumber|});
                    doc.EndUndoRecord({|TNET0207:serial|});
                    doc.EndUndoRecord(record.UndoSerialNumber);
                    _ = RhinoDoc.FromRuntimeSerialNumber(choose ? serial : doc.RuntimeSerialNumber);
                    _ = doc.Objects.Find(obj.RuntimeSerialNumber);
                    RhinoApp.RunScript(0, "_Line", false);
                }
            }
            """);

    [Fact]
    public Task DomainLimitsPreserveSentinelsAndInclusiveBounds()
        => VerifySourceAsync("""
            using Grasshopper2.Components;
            using Grasshopper2.Parameters;
            using Rhino.Geometry;
            using Rhino.Input.Custom;
            using Rhino.Render;

            internal static class Bounds {
                internal static void Apply(ComponentParameters ports, IParameter port, Grasshopper2.Undo.ActionList undo,
                    GetObject pick, BrepFace face, RenderWindow.Channel pixels) {
                    ports.AddOutput(port, {|TNET0207:-1|}, undo);
                    ports.AddInput(port, ports.InputCount, undo);
                    ports.RemoveInput({|TNET0207:-1|}, undo);
                    _ = ports.Output({|TNET0207:-1|});
                    _ = ports.Requirement(0);
                    pick.GetMultiple(3, {|TNET0207:2|});
                    pick.GetMultiple(3, 3);
                    pick.GetMultiple(3, 0);
                    pick.GetMultiple(3, -1);
                    face.MaterialChannelIndex = {|TNET0207:-1|};
                    face.MaterialChannelIndex = 0;
                    face.MaterialChannelIndex = 65535;
                    face.MaterialChannelIndex = {|TNET0207:65536|};
                    pixels.SetValue(0, {|TNET0207:-1|}, 0f);
                    pixels.SetValue(0, 0, 0f);
                }
            }
            """);

    [Fact]
    public Task VariantPayloadsAreClassifiedAfterNumericConversion()
        => VerifySourceAsync("""
            using Rhino.Render;
            using Rhino.FileIO;

            internal abstract class Custom : RenderMaterial {
                public override bool SetParameter(string name, object value) => true;
                internal void Write(File3dmRenderContent file, decimal amount, object unknown) {
                    RenderContent content = this;
                    content.SetParameter("a", amount);
                    base.SetParameter("b", {|TNET0207:amount|});
                    file.SetParameter("a", {|TNET0207:amount|});
                    file.SetParameter("a", (double)amount);
                    short small = 3;
                    int integer = 3;
                    file.SetParameter("a", (int)small);
                    file.SetParameter("a", {|TNET0207:(short)integer|});
                    object boxed = (short)integer;
                    file.SetParameter("a", {|TNET0207:boxed|});
                    file.SetParameter("a", unknown);
                    file.SetParameter("a", null);
                    file.SetChild(null, {|TNET0207:""|});
                    content.SetChild({|TNET0207:null|}, {|TNET0207:""|});
                }
            }
            """);
}
