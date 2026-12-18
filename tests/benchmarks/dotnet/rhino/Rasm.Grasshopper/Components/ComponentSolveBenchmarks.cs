using System.Globalization;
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
    private const double AlternateLoadFactor = 1.5d;

    private RhinoBenchHost.Scope? _scope;
    private Document? _document;
    private ModularComponent? _component;
    private IParameter? _loadInput;
    private Tree<double>? _primaryLoads;
    private Tree<double>? _alternateLoads;
    private SolutionReport? _report;
    private ulong _primaryDigest;
    private ulong _alternateDigest;
    private bool _useAlternate;

    [Params(128, 512, 2_048, 8_192)]
    public int Items { get; init; }

    [Params(1, 16)]
    public int Branches { get; init; }

    [ParamsAllValues]
    public SolveDispatch Dispatch { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(Cancellation, Grasshopper2BenchPlugIn.Loaded >> GrasshopperHost.Inert, (document, cancellation) => {
            ImmutableArray<StructuralBay> primaryBays = new DeterministicLcg(419u).Generate(Items, static (rng, _) => {
                (double span, DeterministicLcg next) = rng.NextRange(3d, 12d);
                (double depth, DeterministicLcg afterDepth) = next.NextRange(0.3d, 1.2d);
                (double load, DeterministicLcg after) = afterDepth.NextRange(5d, 40d);
                return (new StructuralBay(span, depth, load), after);
            }).Items;
            Tree<double> spans = TreeOf(primaryBays, static bay => bay.Span);
            Tree<double> depths = TreeOf(primaryBays, static bay => bay.Depth);
            _primaryLoads = TreeOf(primaryBays, static bay => bay.Load);
            _alternateLoads = TreeOf(primaryBays, static bay => bay.Load * AlternateLoadFactor);
            _primaryDigest = ExpectedDigest([.. primaryBays.Select(BayForces.Of)]);
            _alternateDigest = ExpectedDigest([.. primaryBays.Select(static bay => BayForces.Of(bay with { Load = bay.Load * AlternateLoadFactor }))]);
            DigestValidator.Require(nameof(Solve), _primaryDigest != _alternateDigest);

            (_document, _component, _loadInput) = RhinoBenchHost.Run(IO.lift(() => {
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
            }).OnMainThread, cancellation);
            _useAlternate = false;
            _ = ValidateRun(Solve(cancellation), cancellation);
            _ = ValidateRun(Solve(cancellation), cancellation);
        }).Scope;

    [Benchmark]
    public SolutionReport Solve() => Solve(DigestValidator.Required(_scope).Token);

    private SolutionReport Solve(CancellationToken cancellation) {
        Document document = DigestValidator.Required(_document);
        ModularComponent component = DigestValidator.Required(_component);
        IParameter loadInput = DigestValidator.Required(_loadInput);
        Tree<double> loads = _useAlternate ? DigestValidator.Required(_alternateLoads) : DigestValidator.Required(_primaryLoads);
        SolutionReport report = RhinoBenchHost.Run(
            IO.lift(() => {
                loadInput.PersistentDataWeak = loads;
                loadInput.Expire();
                component.Expire();
            }).OnMainThread
            >> Solutions.Solve(document, SolutionMode.Headless), cancellation);
        _useAlternate = !_useAlternate;
        return _report = report;
    }

    [GlobalCleanup]
    public void Verify()
        => RhinoBenchHost.CloseSession(ref _scope, IO.lift(environment => {
            SolutionReport report = DigestValidator.Required(_report);
            double component = ValidateRun(report, environment.Token).TotalMilliseconds;
            double elapsed = report.Age.TotalMilliseconds;
            Console.WriteLine(string.Create(CultureInfo.InvariantCulture,
                $"Grasshopper last solve ({Dispatch}, {Items} items, {Branches} branches): {component:F3} ms component, {elapsed - component:F3} ms remaining"));
            return unit;
        }));

    private TimeSpan ValidateRun(SolutionReport report, CancellationToken token) {
        _ = report.Valid.ThrowIfFail();
        ModularComponent component = DigestValidator.Required(_component);
        (SolutionData data, Tree<double>[] outputs) = RhinoBenchHost.Run(IO.lift(() => (
            DigestValidator.Required(component.State.Data),
            Enumerable.Range(0, component.Parameters.OutputCount)
                .Select(index => GrasshopperHost.Output<double>(component.Parameters.Output(index), token).ThrowIfFail()).ToArray())).OnMainThread, token);
        DigestValidator.Require(nameof(Solve), data.Id == report.Id);
        DigestValidator.Require(nameof(Solve), outputs.All(tree => tree.PathCount == Branches && tree.AllTwigs.All(twig => twig.LeafCount == Items / Branches)));
        DigestValidator.RequireEqual(nameof(Solve), _useAlternate ? _primaryDigest : _alternateDigest,
            DigestValidator.HashSpan([.. outputs.SelectMany(static tree => tree.AllItems)]));
        return data.Duration;
    }

    private Tree<double> TreeOf(ImmutableArray<StructuralBay> bays, Func<StructuralBay, double> select)
        => Garden.TreeFromArrays(bays.Select(select).Chunk(bays.Length / Branches).ToArray());

    private static ulong ExpectedDigest(ImmutableArray<BayForces> values)
        => DigestValidator.RequireNonZeroDigest(nameof(Solve), DigestValidator.HashSpan([
            .. values.Select(static row => row.Moment),
            .. values.Select(static row => row.Shear),
            .. values.Select(static row => row.Deflection),
        ]));
}
