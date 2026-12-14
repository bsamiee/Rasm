using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SweepDefinitionRegime {
    Pipe = 0,
    Rails = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SweepDefinitionCase(string Name, int Sections, SweepDefinitionRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class SweepDefinitionBenchmarks {
    private const double Span = 40d;
    private const double Width = 12d;
    private Seq<Curve> _owned = [];
    private IO<Seq<Brep>>? _sweep;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public SweepDefinitionCase Case { get; init; } = Cases().First();

    public static IEnumerable<SweepDefinitionCase> Cases()
        => from sections in Seq(4, 32)
           from regime in toSeq(Enum.GetValues<SweepDefinitionRegime>())
           select new SweepDefinitionCase(string.Create(CultureInfo.InvariantCulture, $"{JsonNamingPolicy.KebabCaseLower.ConvertName(regime.ToString())}-{sections}"), sections, regime);

    [GlobalSetup]
    public void Prepare() {
        (_owned, _sweep) = Case.Regime switch {
            SweepDefinitionRegime.Pipe => Handrail(Case.Sections),
            SweepDefinitionRegime.Rails => Canopy(Case.Sections),
        };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(ToBreps()));
    }

    [Benchmark]
    public Seq<Brep> ToBreps() => RhinoBenchHost.Run(ProceduralFixtures.Required(_sweep));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(ToBreps()));
        } finally {
            _owned.Iter(static curve => curve.Dispose());
        }
    }

    private static (Seq<Curve> Owned, IO<Seq<Brep>> Sweep) Handrail(int stations) {
        Curve rail = Curve.CreateInterpolatedCurve(
            from step in Enumerable.Range(0, 25)
            let spin = double.SinCos(step * double.Tau * 1.5d / 24d)
            select new Point3d(3d * spin.Cos, 3d * spin.Sin, (step * 4.2d / 24d) + 0.9d), degree: 3);
        return (Seq(rail), new Pipe(rail, new Law.Function(static t => 0.025d + (0.005d * double.Sin(t * double.Tau * 4d))), new Spacing.Count(stations)).ToBreps(ModelingFixtures.Tolerances));
    }

    private static (Seq<Curve> Owned, IO<Seq<Brep>> Sweep) Canopy(int sections) {
        Curve first = new LineCurve(Point3d.Origin, new Point3d(Span, 0d, 0d));
        Curve second = new LineCurve(new Point3d(0d, Width, 0d), new Point3d(Span, Width, 0d));
        Seq<Curve> arches = toSeq(Range(0, sections)).Map(index => (Curve)new Arc(
            new Point3d(index * Span / (sections - 1), 0d, 0d),
            new Point3d(index * Span / (sections - 1), Width * 0.5d, 3d + double.Sin(index * double.Pi / (sections - 1))),
            new Point3d(index * Span / (sections - 1), Width, 0d)).ToNurbsCurve()).Strict();
        return (arches.Add(first).Add(second), new SweepDefinition.Rails(first, second, arches).ToBreps(ModelingFixtures.Tolerances));
    }

    private static ulong Digest(Seq<Brep> swept) {
        DigestValidator.Require("sweep-valid", !swept.IsEmpty && swept.ForAll(static brep => brep.IsValid));
        double area = swept.Sum(static brep => brep.GetArea());
        return DigestValidator.HashSpan([swept.Count, ModelingFixtures.Faces(swept), area]);
    }
}
