using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Hosting;

namespace Rasm.UI.Benchmarks.Hosting;

using NodaTime;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HostRegime {
    SameCulture = 0,
    ChangedCulture = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Hosting")]
public class HostBenchmarks {
    private const int Rows = 400;
    private Mount? _mount;
    private Host? _host;
    private ulong _expected;

    [ParamsAllValues]
    public HostRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _mount = MountFixtures.Mounted(Rows, TextCorpus.MixedBidi);
        _host = MountFixtures.Host(Rows, Regime switch {
            HostRegime.SameCulture => MountFixtures.Persian,
            HostRegime.ChangedCulture => MountFixtures.English,
        });
        _expected = MountFixtures.Digest(nameof(Rehost), Rehost());
    }

    [Benchmark]
    public Mount Rehost() => ProceduralFixtures.Required(_mount).Rehost(ProceduralFixtures.Required(_host), MountFixtures.Spacious, Duration.Zero);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Rehost), _expected, MountFixtures.Digest(nameof(Rehost), Rehost()));
}
