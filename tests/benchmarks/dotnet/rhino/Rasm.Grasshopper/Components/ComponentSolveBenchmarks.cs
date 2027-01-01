using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Benchmarks.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum SolveDispatch {
    PerItem = 0,
    WholeTree = 1,
}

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

public abstract class ComponentBenchmark : RhinoBenchmark {
    private protected sealed record Edit(IO<SolutionReport> Solve, Func<CancellationToken, Fin<Unit>> Results);
    private protected sealed record Fixture(ModularComponent Component, Edit Primary, Edit Alternate);

    private Fixture? _case;
    private (Edit Edit, SolutionReport Report)? _last;

    [GlobalSetup]
    public void Prepare() {
        _last = null;
        _case = Open(
            GrasshopperHost.Loaded.Bind(_ => Configured()),
            static (fixture, token) => _ = Run(
                from primary in fixture.Primary.Solve
                from checkedPrimary in Validated(fixture.Component, fixture.Primary, primary)
                from alternate in fixture.Alternate.Solve
                from checkedAlternate in Validated(fixture.Component, fixture.Alternate, alternate)
                select unit, token));
    }

    private protected abstract IO<Fixture> Configured();

    private protected static IO<Fixture> Registered(ModularComponent component, Func<IO<SolutionReport>, (Edit Primary, Edit Alternate)> edits)
        => GrasshopperHost.Inert.Map(document => {
            DigestValidator.Require("Grasshopper accepted the benchmark component", document.Objects.Add(component));
            (Edit primary, Edit alternate) = edits(document.Solve(SolutionMode.Headless));
            return new Fixture(component, primary, alternate);
        }).OnMainThread;

    private protected static Edit Changed(ModularComponent component, IO<SolutionReport> solve, Func<CancellationToken, Fin<Unit>> results,
        params (IParameter Input, ITree Data)[] assignments)
        => new(IO.lift(() => {
            System.Array.ForEach(assignments, static row => {
                row.Input.PersistentDataWeak = row.Data;
                row.Input.Expire();
            });
            component.Expire();
        }).OnMainThread >> solve, results);

    private protected SolutionReport Next() {
        Fixture fixture = DigestValidator.Required(_case);
        Edit edit = ReferenceEquals(_last?.Edit, fixture.Primary) ? fixture.Alternate : fixture.Primary;
        SolutionReport report = RunScoped(edit.Solve);
        _last = (edit, report);
        return report;
    }

    private static IO<Unit> Validated(ModularComponent component, Edit edit, SolutionReport report)
        => IO.lift(environment => report.Valid().Bind(solution => {
            DigestValidator.Require("Component output belongs to the reported solution", DigestValidator.Required(component.State.Data).Id == solution.Id);
            return edit.Results(environment.Token);
        })).OnMainThread;

    [GlobalCleanup]
    public void Verify()
        => CloseSession(
            from last in IO.lift(() => _last ?? throw new InvalidOperationException("Grasshopper produced no measured solution."))
            from verified in Validated(DigestValidator.Required(_case).Component, last.Edit, last.Report)
            select unit);
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Components")]
public class ComponentSolveBenchmarks : ComponentBenchmark {
    private const double AlternateLoadFactor = 1.5d;

    [Params(128, 512, 2_048, 8_192)]
    public int Items { get; init; }

    [Params(1, 16)]
    public int Branches { get; init; }

    [ParamsAllValues]
    public SolveDispatch Dispatch { get; init; }

    [Benchmark]
    public SolutionReport Solve() => Next();

    private protected override IO<Fixture> Configured() {
        Random random = new(419);
        ImmutableArray<StructuralBay> bays = [.. Enumerable.Range(0, Items).Select(_ => new StructuralBay(
            double.Lerp(3d, 12d, random.NextDouble()), double.Lerp(0.3d, 1.2d, random.NextDouble()), double.Lerp(5d, 40d, random.NextDouble())))];
        Fin<ModularComponent> created = Dispatch switch {
            SolveDispatch.PerItem => Hosting.Create<PerItemBay, ModularComponent>(),
            SolveDispatch.WholeTree => Hosting.Create<WholeTreeBay, ModularComponent>(),
        };
        return IO.lift(created).Bind(component => Registered(component, solve => {
            component.Parameters.Input(0).PersistentDataWeak = TreeOf(bays, static bay => bay.Span);
            component.Parameters.Input(1).PersistentDataWeak = TreeOf(bays, static bay => bay.Depth);
            IParameter loadInput = component.Parameters.Input(2);
            return (WithLoads(bays), WithLoads([.. bays.Select(static bay => bay with { Load = bay.Load * AlternateLoadFactor })]));

            Edit WithLoads(ImmutableArray<StructuralBay> rows) {
                Tree<double> loads = TreeOf(rows, static bay => bay.Load);
                ImmutableArray<BayForces> expected = [.. rows.Select(BayForces.Of)];
                return Changed(component, solve, token => Results(component, loads.Paths, expected, token), (loadInput, loads));
            }
        }));
    }

    private Tree<double> TreeOf(ImmutableArray<StructuralBay> bays, Func<StructuralBay, double> select)
        => Garden.TreeFromArrays(bays.Select(select).Chunk(bays.Length / Branches).ToArray());

    private Fin<Unit> Results(ModularComponent component, Paths paths, ImmutableArray<BayForces> expected, CancellationToken cancellationToken) {
        (string Name, Func<BayForces, double> Read)[] ports = [
            (nameof(BayForces.Moment), static row => row.Moment),
            (nameof(BayForces.Shear), static row => row.Shear),
            (nameof(BayForces.Deflection), static row => row.Deflection),
        ];
        DigestValidator.Require("The solve returned the structural result ports", component.Parameters.OutputCount == ports.Length);
        return toSeq(ports.Index()).Traverse(port => component.Parameters.Output(port.Index).Solved<double>(cancellationToken).Map(tree => {
            DigestValidator.Require($"{port.Item.Name} retained the input branch shape", tree.Paths == paths && tree.PathCount == Branches
                && tree.AllTwigs.All(twig => twig.LeafCount == Items / Branches));
            DigestValidator.Require($"{port.Item.Name} matched the current load", tree.NonNullItems.SequenceEqual(expected.Select(port.Item.Read)));
            return unit;
        })).As().Map(static _ => unit);
    }
}
