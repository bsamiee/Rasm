using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Benchmarks.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SolveDispatch {
    PerItem = 0,
    WholeTree = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StructuralBay(double Span, double Depth, double Load);

internal sealed record BayForces(double Moment, double Shear, double Deflection) {
    public static BayForces Of(StructuralBay bay)
        => new(
            bay.Load * bay.Span * bay.Span * 0.125d,
            bay.Load * bay.Span * 0.5d,
            5d * bay.Load * bay.Span * bay.Span * bay.Span * bay.Span / (384d * bay.Depth * bay.Depth * bay.Depth));
}

internal sealed class PerItemBay : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x4c19a2e7, 0x8f34, 0x4b12, 0x9e, 0x71, 0x3a, 0x62, 0xd4, 0x05, 0x8b, 0xc3),
        static (StructuralBay bay) => BayForces.Of(bay));
}

internal sealed class WholeTreeBay : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x9b54e1d8, 0x2c63, 0x4a89, 0x81, 0x4f, 0x5d, 0x90, 0x73, 0x1e, 0x6a, 0x24),
        static (Seq<Iteration<StructuralBay>> bays) => bays.Map(static row => BayForces.Of(row.Input)).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Components")]
public class ComponentSolveBenchmarks {
    private const int Branches = 16;
    private const double AlternateLoadFactor = 1.5d;

    private EnvIO? _scope;
    private Document? _document;
    private ModularComponent? _component;
    private IParameter? _loadInput;
    private Tree<double>? _primaryLoads;
    private Tree<double>? _alternateLoads;
    private ImmutableArray<BayForces> _primaryExpected;
    private ImmutableArray<BayForces> _alternateExpected;
    private ulong _primaryDigest;
    private ulong _alternateDigest;
    private bool _useAlternate;

    [Params(8, 32, 128, 512)]
    public int ItemsPerBranch { get; init; }

    [ParamsAllValues]
    public SolveDispatch Dispatch { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        int total = Branches * ItemsPerBranch;
        ImmutableArray<StructuralBay> primaryBays = new DeterministicLcg(419u).Generate(total, static (rng, _) => {
            (double span, DeterministicLcg next) = rng.NextRange(3d, 12d);
            (double depth, DeterministicLcg afterDepth) = next.NextRange(0.3d, 1.2d);
            (double load, DeterministicLcg after) = afterDepth.NextRange(5d, 40d);
            return (new StructuralBay(span, depth, load), after);
        }).Items;
        Tree<double> spans = TreeOf(primaryBays, ItemsPerBranch, static bay => bay.Span);
        Tree<double> depths = TreeOf(primaryBays, ItemsPerBranch, static bay => bay.Depth);
        _primaryLoads = TreeOf(primaryBays, ItemsPerBranch, static bay => bay.Load);
        _alternateLoads = TreeOf(primaryBays, ItemsPerBranch, static bay => bay.Load * AlternateLoadFactor);
        _primaryExpected = [.. primaryBays.Select(BayForces.Of)];
        _alternateExpected = [.. primaryBays.Select(static bay => BayForces.Of(bay with { Load = bay.Load * AlternateLoadFactor }))];
        _primaryDigest = ExpectedDigest(_primaryExpected);
        _alternateDigest = ExpectedDigest(_alternateExpected);
        DigestValidator.Require(nameof(Solve), _primaryDigest != _alternateDigest);

        ((_document, _component, _loadInput), _scope) = RhinoBenchHost.OpenSession(
            GrasshopperHost.Inert.Bind(document => IO.lift(() => {
                ModularComponent component = Dispatch switch {
                    SolveDispatch.PerItem => new ModularHost<PerItemBay>(),
                    SolveDispatch.WholeTree => new ModularHost<WholeTreeBay>(),
                };
                DigestValidator.Require(nameof(Solve), document.Objects.Add(component)
                    && component.Parameters.InputCount is 3
                    && component.Parameters.OutputCount is 3);
                component.Parameters.Input(0).PersistentDataWeak = spans;
                component.Parameters.Input(1).PersistentDataWeak = depths;
                IParameter loadInput = component.Parameters.Input(2);
                loadInput.PersistentDataWeak = _primaryLoads;
                return (document, component, loadInput);
            }).OnMainThread));
        try {
            _useAlternate = false;
            ValidateRun(Solve(), _primaryExpected, _primaryDigest);
            ValidateRun(Solve(), _alternateExpected, _alternateDigest);
        } catch {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
            throw;
        }
    }

    [Benchmark]
    public SolutionReport Solve() {
        Document document = DigestValidator.Required(_document);
        ModularComponent component = DigestValidator.Required(_component);
        IParameter loadInput = DigestValidator.Required(_loadInput);
        Tree<double> loads = _useAlternate ? DigestValidator.Required(_alternateLoads) : DigestValidator.Required(_primaryLoads);
        _useAlternate = !_useAlternate;
        return RhinoBenchHost.Run(
            IO.lift(() => {
                loadInput.PersistentDataWeak = loads;
                loadInput.Expire();
                component.Expire();
            }).OnMainThread
            >> Solutions.Solve(document, SolutionMode.Headless));
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            (ImmutableArray<BayForces> expected, ulong digest) = _useAlternate
                ? (_primaryExpected, _primaryDigest)
                : (_alternateExpected, _alternateDigest);
            ValidateCurrent(expected, digest);
            (ImmutableArray<BayForces> nextExpected, ulong nextDigest) = _useAlternate
                ? (_alternateExpected, _alternateDigest)
                : (_primaryExpected, _primaryDigest);
            ValidateRun(Solve(), nextExpected, nextDigest);
        } finally {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
        }
    }

    private void ValidateRun(SolutionReport report, ImmutableArray<BayForces> expected, ulong digest) {
        _ = report.Valid.ThrowIfFail();
        ValidateCurrent(expected, digest);
    }

    private void ValidateCurrent(ImmutableArray<BayForces> expected, ulong digest) {
        ModularComponent component = DigestValidator.Required(_component);
        (Tree<double> moments, Tree<double> shears, Tree<double> deflections) = RhinoBenchHost.OnMainThread(() => (
            Output(component, 0),
            Output(component, 1),
            Output(component, 2)));
        int total = Branches * ItemsPerBranch;
        DigestValidator.Require(nameof(Solve),
            moments.PathCount == Branches && shears.PathCount == Branches && deflections.PathCount == Branches
            && moments.ItemCount == total && shears.ItemCount == total && deflections.ItemCount == total);
        double[] momentValues = [.. moments.AllItems];
        double[] shearValues = [.. shears.AllItems];
        double[] deflectionValues = [.. deflections.AllItems];
        DigestValidator.Require(nameof(Solve), Enumerable.Range(0, total).All(index =>
            Close(momentValues[index], expected[index].Moment)
            && Close(shearValues[index], expected[index].Shear)
            && Close(deflectionValues[index], expected[index].Deflection)));
        ulong actual = DigestValidator.HashSpan<double>([.. momentValues, .. shearValues, .. deflectionValues]);
        DigestValidator.RequireEqual(nameof(Solve), digest, actual);
    }

    private static Tree<double> TreeOf(ImmutableArray<StructuralBay> bays, int itemsPerBranch, Func<StructuralBay, double> select)
        => Garden.TreeFromArrays(Enumerable.Range(0, Branches)
            .Select(branch => Enumerable.Range(0, itemsPerBranch).Select(item => select(bays[branch * itemsPerBranch + item])).ToArray())
            .ToArray());

    private static Tree<double> Output(ModularComponent component, int index)
        => component.Parameters.Output(index).State.Data.Tree()?.TryConvert<double>(CancellationToken.None)
            ?? throw new InvalidDataException("The solved component produced no numeric output tree.");

    private static ulong ExpectedDigest(ImmutableArray<BayForces> values)
        => DigestValidator.RequireNonZeroDigest(nameof(Solve), DigestValidator.HashSpan<double>([
            .. values.Select(static row => row.Moment),
            .. values.Select(static row => row.Shear),
            .. values.Select(static row => row.Deflection),
        ]));

    private static bool Close(double actual, double expected) => double.IsFinite(actual) && double.Abs(actual - expected) <= 1e-12d * double.Max(1d, double.Abs(expected));
}
