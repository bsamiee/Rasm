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
    private sealed record LoadCase(IO<SolutionReport> Solve, ImmutableArray<BayForces> Expected);
    private sealed record SolveCase(ModularComponent Component, LoadCase Primary, LoadCase Alternate);

    private const double AlternateLoadFactor = 1.5d;

    private RhinoBenchHost.Scope? _scope;
    private SolveCase? _case;
    private (LoadCase Load, SolutionReport Report)? _last;

    [Params(128, 512, 2_048, 8_192)]
    public int Items { get; init; }

    [Params(1, 16)]
    public int Branches { get; init; }

    [ParamsAllValues]
    public SolveDispatch Dispatch { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _last = null;
        (_case, _scope) = RhinoBenchHost.OpenSession(Cancellation,
            from document in GrasshopperHost.Loaded >> GrasshopperHost.Inert
            from fixture in IO.lift(() => Configured(document)).OnMainThread
            select fixture,
            (fixture, token) => _ = RhinoBenchHost.Run(
                from primary in fixture.Primary.Solve
                from checkedPrimary in Validated(fixture.Component, fixture.Primary, primary)
                from alternate in fixture.Alternate.Solve
                from checkedAlternate in Validated(fixture.Component, fixture.Alternate, alternate)
                select unit, token));
    }

    private SolveCase Configured(Document document) {
        ImmutableArray<StructuralBay> bays = new DeterministicLcg(419u).Generate(Items, static (rng, _) => {
            (double span, DeterministicLcg next) = rng.NextRange(3d, 12d);
            (double depth, DeterministicLcg afterDepth) = next.NextRange(0.3d, 1.2d);
            (double load, DeterministicLcg after) = afterDepth.NextRange(5d, 40d);
            return (new StructuralBay(span, depth, load), after);
        }).Items;
        ModularComponent component = Dispatch switch {
            SolveDispatch.PerItem => new ModularHost<PerItemBay>(),
            SolveDispatch.WholeTree => new ModularHost<WholeTreeBay>(),
        };
        DigestValidator.Require("Grasshopper accepted the benchmark component", document.Objects.Add(component));
        component.Parameters.Input(0).PersistentDataWeak = TreeOf(bays, static bay => bay.Span);
        component.Parameters.Input(1).PersistentDataWeak = TreeOf(bays, static bay => bay.Depth);
        IParameter loadInput = component.Parameters.Input(2);
        IO<SolutionReport> solve = Solutions.Solve(document, SolutionMode.Headless);

        LoadCase WithLoads(ImmutableArray<StructuralBay> rows) {
            Tree<double> loads = TreeOf(rows, static bay => bay.Load);
            return new(IO.lift(() => {
                loadInput.PersistentDataWeak = loads;
                loadInput.Expire();
                component.Expire();
            }).OnMainThread >> solve, [.. rows.Select(BayForces.Of)]);
        }

        return new(component, WithLoads(bays), WithLoads([.. bays.Select(static bay => bay with { Load = bay.Load * AlternateLoadFactor })]));
    }

    [Benchmark]
    public SolutionReport Solve() {
        SolveCase fixture = DigestValidator.Required(_case);
        LoadCase load = ReferenceEquals(_last?.Load, fixture.Primary) ? fixture.Alternate : fixture.Primary;
        SolutionReport report = DigestValidator.Required(_scope).Run(load.Solve);
        _last = (load, report);
        return report;
    }

    [GlobalCleanup]
    public void Verify()
        => RhinoBenchHost.CloseSession(ref _scope,
            from last in IO.lift(() => _last ?? throw new InvalidOperationException("Grasshopper produced no measured solution."))
            from duration in Validated(DigestValidator.Required(_case).Component, last.Load, last.Report)
            from written in IO.lift(() => Console.WriteLine(string.Create(CultureInfo.InvariantCulture,
                $"Grasshopper last solve ({Dispatch}, {Items} items, {Branches} branches): {duration.TotalMilliseconds:F3} ms component, {last.Report.Age.TotalMilliseconds - duration.TotalMilliseconds:F3} ms remaining")))
            select unit);

    private IO<TimeSpan> Validated(ModularComponent component, LoadCase load, SolutionReport report)
        => IO.lift(environment => {
            _ = report.Valid.ThrowIfFail();
            SolutionData data = DigestValidator.Required(component.State.Data);
            DigestValidator.Require("Component output belongs to the reported solution", data.Id == report.Id);
            (string Name, Func<BayForces, double> Read)[] ports = [
                (nameof(BayForces.Moment), static row => row.Moment),
                (nameof(BayForces.Shear), static row => row.Shear),
                (nameof(BayForces.Deflection), static row => row.Deflection),
            ];
            DigestValidator.Require("The solve returned the structural result ports", component.Parameters.OutputCount == ports.Length);
            toSeq(ports.Index()).Iter(port => {
                Tree<double> tree = GrasshopperHost.Output<double>(component.Parameters.Output(port.Index), environment.Token).ThrowIfFail();
                DigestValidator.Require($"{port.Item.Name} retained the input branch shape", tree.PathCount == Branches
                    && tree.AllTwigs.All(twig => twig.LeafCount == Items / Branches));
                DigestValidator.Require($"{port.Item.Name} matched the current load", tree.NonNullItems.SequenceEqual(load.Expected.Select(port.Item.Read)));
            });
            return data.Duration;
        }).OnMainThread;

    private Tree<double> TreeOf(ImmutableArray<StructuralBay> bays, Func<StructuralBay, double> select)
        => Garden.TreeFromArrays(bays.Select(select).Chunk(bays.Length / Branches).ToArray());
}
