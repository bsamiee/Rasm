using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Benchmarks.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class KeptRail : IDefined<ObjectDefinition> {
    private const int Strips = 16_384;

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x7e61b09d, 0xd2f8, 0x4a37, 0x85, 0xc4, 0x1b, 0x9e, 0x50, 0x6d, 0x23, 0xfa),
        static (Curve rail, double load) => Moment(rail.GetLength(), load)) { KeepsIterations = true };

    private static double Moment(double span, double load) {
        double strip = span / (2 * Strips);
        return Enumerable.Range(0, Strips).Sum(index => load * ((span / 2d) - ((index + 0.5d) * strip)) * strip);
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Components")]
public class KeptIterationsBenchmarks {
    private sealed record Edit(IO<SolutionReport> Solve, ImmutableArray<double> Moments);
    private sealed record EditCase(ModularComponent Component, Edit Primary, Edit Alternate);

    private const double Tolerance = 1e-9;

    private RhinoBenchHost.Scope? _scope;
    private EditCase? _case;
    private (Edit Edit, SolutionReport Report)? _last;

    [Params(40, 160, 640, 2_560)]
    public int Panels { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _last = null;
        (_case, _scope) = RhinoBenchHost.OpenSession(
            GrasshopperHost.Loaded >> GrasshopperHost.Inert.Bind(document => IO.lift(() => Configured(document)).OnMainThread),
            (fixture, token) => _ = RhinoBenchHost.Run(
                from primary in fixture.Primary.Solve
                from checkedPrimary in Validated(fixture.Component, fixture.Primary, primary)
                from alternate in fixture.Alternate.Solve
                from checkedAlternate in Validated(fixture.Component, fixture.Alternate, alternate)
                select unit, token),
            Cancellation);
    }

    private EditCase Configured(Document document) {
        ImmutableArray<(double Span, double Load)> panels = new DeterministicLcg(733u).Generate(Panels, static (rng, _) => {
            (double span, DeterministicLcg next) = rng.NextRange(3d, 12d);
            (double load, DeterministicLcg after) = next.NextRange(5d, 40d);
            return ((span, load), after);
        }).Items;
        ModularComponent component = Hosting.Create<KeptRail, ModularComponent>().ThrowIfFail();
        DigestValidator.Require("Grasshopper accepted the benchmark component", document.Objects.Add(component));
        IO<SolutionReport> solve = DocumentSolutions.Solve(document, SolutionMode.Headless);

        Edit WithPanels(ImmutableArray<(double Span, double Load)> rows) {
            Tree<Curve> rails = Garden.TreeFromList(rows.Select(static Curve (row) => new LineCurve(Point3d.Origin, new Point3d(row.Span, 0d, 0d))));
            Tree<double> loads = Garden.TreeFromList(rows.Select(static row => row.Load));
            return new(IO.lift(() => {
                Seq<(int Index, ITree Tree)>((0, rails), (1, loads)).Iter(input => {
                    IParameter parameter = component.Parameters.Input(input.Index);
                    parameter.PersistentDataWeak = input.Tree;
                    parameter.Expire();
                });
                component.Expire();
            }).OnMainThread >> solve, [.. rows.Select(static row => row.Load * row.Span * row.Span * 0.125d)]);
        }

        int edited = Panels / 2;
        return new(component, WithPanels(panels), WithPanels(panels.SetItem(edited, panels[edited] with { Load = panels[edited].Load * 1.5d })));
    }

    [Benchmark]
    public SolutionReport EditOne() {
        EditCase fixture = DigestValidator.Required(_case);
        Edit edit = ReferenceEquals(_last?.Edit, fixture.Primary) ? fixture.Alternate : fixture.Primary;
        SolutionReport report = DigestValidator.Required(_scope).Run(edit.Solve);
        _last = (edit, report);
        return report;
    }

    [GlobalCleanup]
    public void Verify()
        => RhinoBenchHost.CloseSession(ref _scope,
            from last in IO.lift(() => _last ?? throw new InvalidOperationException("Grasshopper produced no measured solution."))
            from verified in Validated(DigestValidator.Required(_case).Component, last.Edit, last.Report)
            select unit);

    private static IO<Unit> Validated(ModularComponent component, Edit edit, SolutionReport report)
        => (IO.lift(() => report.Valid.Map(static _ => unit)) >> IO.lift(environment => {
            DigestValidator.Require("Component output belongs to the reported solution", DigestValidator.Required(component.State.Data).Id == report.Id);
            double[] moments = [.. component.Parameters.Output(0).Solved<double>(environment.Token).ThrowIfFail().NonNullItems];
            DigestValidator.Require("Every panel answered with the moment of its own span and load", moments.Length == edit.Moments.Length
                && moments.Zip(edit.Moments).All(static pair => double.Abs(pair.First - pair.Second) <= Tolerance * pair.Second));
            return unit;
        })).OnMainThread;
}
