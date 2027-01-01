using BenchmarkDotNet.Attributes;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Benchmarks.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class KeptRail : IDefined<ObjectDefinition> {
    private const int Strips = 16_384;

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x7e61b09d, 0xd2f8, 0x4a37, 0x85, 0xc4, 0x1b, 0x9e, 0x50, 0x6d, 0x23, 0xfa),
        static (Curve rail, double load) => Moment(rail.GetLength(), load)) { KeepsIterations = true };

    private static double Moment(double span, double load) {
        double strip = span / (2 * Strips);
        return Enumerable.Range(0, Strips).Sum(index => load * (span / 2d - (index + 0.5d) * strip) * strip);
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Components")]
public class KeptIterationsBenchmarks : ComponentBenchmark {
    private const double Tolerance = 1e-9;

    [Params(40, 160, 640, 2_560)]
    public int Panels { get; init; }

    [Benchmark]
    public SolutionReport EditOne() => Next();

    private protected override IO<Fixture> Configured() {
        Random random = new(733);
        ImmutableArray<(double Span, double Load)> panels = [.. Enumerable.Range(0, Panels).Select(_ =>
            (double.Lerp(3d, 12d, random.NextDouble()), double.Lerp(5d, 40d, random.NextDouble())))];
        int edited = Panels / 2;
        IO<Seq<Curve>> rails = toSeq(panels).MapM(static row => use(Curve () => new LineCurve(Point3d.Origin, new Point3d(row.Span, 0d, 0d))));
        return from primary in rails
               from alternate in rails
               let component = Hosting.Create<KeptRail, ModularComponent>().ThrowIfFail()
               from fixture in Registered(component, solve => {
                   Edit WithPanels(Seq<Curve> curves, ImmutableArray<(double Span, double Load)> rows) {
                       ImmutableArray<double> expected = [.. rows.Select(static row => row.Load * row.Span * row.Span * 0.125d)];
                       Tree<double> loads = Garden.TreeFromList(rows.Select(static row => row.Load));
                       return Changed(component, solve, token => Results(component, loads.Paths, expected, token),
                           (component.Parameters.Input(0), Garden.TreeFromList(curves)), (component.Parameters.Input(1), loads));
                   }

                   return (WithPanels(primary, panels), WithPanels(alternate, panels.SetItem(edited, panels[edited] with { Load = panels[edited].Load * 1.5d })));
               })
               select fixture;
    }

    private static Fin<Unit> Results(ModularComponent component, Paths paths, ImmutableArray<double> expected, CancellationToken cancellationToken)
        => component.Parameters.Output(0).Solved<double>(cancellationToken).Map(tree => {
            double[] moments = [.. tree.NonNullItems];
            DigestValidator.Require("Every panel answered with the moment of its own span and load", tree.Paths == paths
                && tree.LeafCount == expected.Length && moments.Length == expected.Length
                && moments.Zip(expected).All(static pair => double.Abs(pair.First - pair.Second) <= Tolerance * pair.Second));
            return unit;
        });
}
