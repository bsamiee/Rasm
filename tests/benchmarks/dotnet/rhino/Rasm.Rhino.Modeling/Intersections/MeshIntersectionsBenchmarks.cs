using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Rhino.Modeling.Intersections;

namespace Rasm.Rhino.Modeling.Benchmarks.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshIntersectionsRegime {
    Within = 0,
    Between = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshIntersectionsCase(string Name, int Divisions, MeshIntersectionsRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class MeshIntersectionsBenchmarks {
    private Mesh? _terrain;
    private Mesh? _slab;
    private Sets<Mesh>? _sets;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public MeshIntersectionsCase Case { get; init; } = Cases().First();

    public static IEnumerable<MeshIntersectionsCase> Cases() =>
        from divisions in new[] { 40, 100 }
        from regime in new[] { MeshIntersectionsRegime.Within, MeshIntersectionsRegime.Between }
        select new MeshIntersectionsCase($"grid{divisions}-{regime.ToString().ToLowerInvariant()}", divisions, regime);

    [GlobalSetup]
    public void Prepare() {
        (Mesh terrain, Mesh slab) = ModelingFixtures.Grids(Case.Divisions, gap: 0.25d, seed: 314u);
        (_terrain, _slab) = (terrain, slab);
        _sets = Case.Regime switch {
            MeshIntersectionsRegime.Within => new Sets<Mesh>.Within([terrain, slab]),
            MeshIntersectionsRegime.Between => new Sets<Mesh>.Between([terrain], [slab]),
        };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(MeshMesh()));
    }

    [Benchmark]
    public MeshCrossings MeshMesh() =>
        RhinoBenchHost.Run(MeshIntersections.MeshMesh(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_sets), overlaps: false, overlapMesh: false, progress: None));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(MeshMesh()));
        } finally {
            _terrain?.Dispose();
            _slab?.Dispose();
        }
    }

    private static ulong Digest(MeshCrossings crossings) {
        DigestValidator.Require("mesh-crossings", !crossings.Polylines.IsEmpty && crossings.OverlapMesh.IsNone);
        return DigestValidator.HashSpan<double>([crossings.Polylines.Count, .. crossings.Polylines.Map(static polyline => polyline.Length)]);
    }
}
