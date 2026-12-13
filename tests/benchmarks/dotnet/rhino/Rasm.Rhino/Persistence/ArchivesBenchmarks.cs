using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Rhino.Persistence;

namespace Rasm.Rhino.Benchmarks.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ArchivesCase(string Name, int Objects, ArchivesRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Persistence")]
public class ArchivesBenchmarks {
    private Building? _building;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ArchivesCase Case { get; init; } = Cases().First();

    public static IEnumerable<ArchivesCase> Cases()
        => from objects in new[] { 100, 10_000 }
        from regime in new[] { ArchivesRegime.Resolved, ArchivesRegime.Dangling }
        select new ArchivesCase($"{objects}-{regime.ToString().ToLowerInvariant()}", objects, regime);

    [GlobalSetup]
    public void Prepare() {
        _building = PersistenceFixtures.Built(Case.Objects, seed: 341u);
        int broken = PersistenceFixtures.Broken(_building, Case.Regime);
        ArchiveGraph graph = Graph();
        DigestValidator.RequireEqual(Case.Name, broken, graph.Dangling.Count);
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, PersistenceFixtures.Digest(graph));
    }

    [Benchmark]
    public ArchiveGraph Graph() => RhinoBenchHost.Run(Archives.Graph(ProceduralFixtures.Required(_building).Archive));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, PersistenceFixtures.Digest(Graph()));
        } finally {
            _building?.Archive.Dispose();
        }
    }
}
