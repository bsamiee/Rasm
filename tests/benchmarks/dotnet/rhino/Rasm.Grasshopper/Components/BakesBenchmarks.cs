using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Data;
using Grasshopper2.Parameters.Special;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Components;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Benchmarks.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BakesRegime {
    Replace = 0,
    Add = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BakesCase(string Name, int Items, BakesRegime Regime) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Components")]
public class BakesBenchmarks : IDisposable {
    private static readonly Guid s_process = new(0x5241534d, 0x0042, 0x0041, 0x4b, 0x45, 0, 0, 0, 0, 0, 1);
    private Tree<Point3d>? _anchors;
    private File3dm? _baked;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public BakesCase Case { get; init; } = Cases().First();

    public static IEnumerable<BakesCase> Cases()
        => from items in Seq(1_000, 100_000)
        from regime in Seq((Name: "replace", Value: BakesRegime.Replace), (Name: "add", Value: BakesRegime.Add))
        select new BakesCase(string.Create(CultureInfo.InvariantCulture, $"{regime.Name}-{items}"), items, regime.Value);

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        int columns = (int)double.Sqrt(Case.Items);
        _anchors = Garden.TreeFromList(new DeterministicLcg(361u).Generate(Case.Items, (rng, index) => {
            (double inset, DeterministicLcg next) = rng.NextRange(-0.02d, 0.02d);
            return (new Point3d(index % columns * 1.5d, inset, index / columns * 3.6d), next);
        }).Items);
        _baked = new File3dm();
        _ = Reconciled(_baked);
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Reconcile()));
    }

    [Benchmark]
    public Seq<Guid> Reconcile()
        => Case.Regime switch {
            BakesRegime.Replace => Reconciled(ProceduralFixtures.Required(_baked)),
            BakesRegime.Add => Added(),
        };

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Reconcile()));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _baked?.Dispose();
        _baked = null;
    }

    private Seq<Guid> Reconciled(File3dm target)
        => RhinoBenchHost.Run(Bakes.Reconcile(target, "Facade Anchors", s_process, ProceduralFixtures.Required(_anchors), StashOverwriteMode.Overwrite));

    private Seq<Guid> Added() {
        using File3dm target = new();
        return Reconciled(target);
    }

    private ulong Digest(Seq<Guid> written) {
        File3dm baked = ProceduralFixtures.Required(_baked);
        Seq<Point3d> located = toSeq(baked.Objects).Choose(static held => Optional(held.Geometry as Point).Map(static point => point.Location)).Strict();
        DigestValidator.Require(Case.Name, written.Count == Case.Items && baked.Objects.Count == Case.Items && located.Count == Case.Items);
        return DigestValidator.HashSpan([.. located.OrderBy(static point => point.Z).ThenBy(static point => point.X)]);
    }
}
