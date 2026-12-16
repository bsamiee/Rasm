using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SweepRegime {
    Pipe = 0,
    Rails = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SweepCase(string Name, int Sections, SweepRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class SweepBenchmarks {
    private const double Span = 40d;
    private const double Width = 12d;
    private Seq<Curve> _owned = [];
    private IO<Shapes<Brep>>? _sweep;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public SweepCase Case { get; init; } = Cases().First();

    public static IEnumerable<SweepCase> Cases()
        => from sections in Seq(4, 32)
           from regime in toSeq(Enum.GetValues<SweepRegime>())
           select new SweepCase(string.Create(CultureInfo.InvariantCulture, $"{JsonNamingPolicy.KebabCaseLower.ConvertName(regime.ToString())}-{sections}"), sections, regime);

    [GlobalSetup]
    public void Prepare() {
        (_owned, _sweep) = Case.Regime switch {
            SweepRegime.Pipe => Handrail(Case.Sections),
            SweepRegime.Rails => Canopy(Case.Sections),
        };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Run()));
    }

    [Benchmark]
    public Shapes<Brep> Run() => RhinoBenchHost.Run(ProceduralFixtures.Required(_sweep));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Run()));
        } finally {
            _owned.Iter(static curve => curve.Dispose());
        }
    }

    private static (Seq<Curve> Owned, IO<Shapes<Brep>> Sweep) Handrail(int stations) {
        Seq<Curve> rail = Seq(1.5d).Map(static turns => Curve.CreateInterpolatedCurve(
            from step in Enumerable.Range(0, 25)
            let spin = double.SinCos(step * double.Tau * turns / 24d)
            select new Point3d(3d * spin.Cos, 3d * spin.Sin, step * 4.2d / 24d + 0.9d), degree: 3)).Strict();
        return (rail, new Pipe(new Law.Function(static t => 0.025d + 0.005d * double.Sin(t * double.Tau * 4d))) { Spacing = new Spacing.Count(stations) }
            .Run(ModelingFixtures.Tolerances, rail[0]));
    }

    private static (Seq<Curve> Owned, IO<Shapes<Brep>> Sweep) Canopy(int sections) {
        Curve first = new LineCurve(Point3d.Origin, new Point3d(Span, 0d, 0d));
        Curve second = new LineCurve(new Point3d(0d, Width, 0d), new Point3d(Span, Width, 0d));
        Seq<Curve> arches = toSeq(Range(0, sections)).Map(index => (Curve)new Arc(
            new Point3d(index * Span / (sections - 1), 0d, 0d),
            new Point3d(index * Span / (sections - 1), Width * 0.5d, 3d + double.Sin(index * double.Pi / (sections - 1))),
            new Point3d(index * Span / (sections - 1), Width, 0d)).ToNurbsCurve()).Strict();
        return (arches.Add(first).Add(second), new Sweep.OnRails(first, second).Run(ModelingFixtures.Tolerances, arches));
    }

    private static ulong Digest(Shapes<Brep> swept) {
        DigestValidator.Require("sweep-valid", !swept.Values.IsEmpty && swept.Values.ForAll(static brep => brep.IsValid));
        double area = swept.Values.Sum(static brep => brep.GetArea());
        return DigestValidator.HashSpan([swept.Values.Count, ModelingFixtures.Faces(swept.Values), area]);
    }
}
