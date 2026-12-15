using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Persistence;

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
        => from objects in Seq(100, 10_000)
           from regime in Enum.GetValues<ArchivesRegime>()
           select new ArchivesCase(string.Create(CultureInfo.InvariantCulture, $"{objects}-{JsonNamingPolicy.KebabCaseLower.ConvertName(regime.ToString())}"), objects, regime);

    [GlobalSetup]
    public void Prepare() {
        _building = PersistenceFixtures.Built(Case.Objects, seed: 341u);
        LanguageExt.HashSet<Guid> broken = PersistenceFixtures.Broken(_building, Case.Regime);
        ArchiveGraph graph = Graph();
        DigestValidator.Require(Case.Name, graph.Components.VertexCount >= Case.Objects
            && graph.Coverage.Find(RelationKind.OnLayer).IfNone(0) >= Case.Objects
            && graph.Dangling.Count == broken.Count && graph.Dangling.ForAll(static link => link.Kind == RelationKind.UsesMaterial)
            && toHashSet(graph.Dangling.Select(static link => link.Source)) == broken);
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
