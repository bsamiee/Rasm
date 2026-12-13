using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.UI.Benchmarks;

using NodaTime;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Mount")]
public class ViewBenchmarks {
    private const int Rows = 400;
    private Mount? _mount;
    private View? _view;
    private ulong _expected;

    [Params(1, 100)]
    public int Changed { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_mount, _view) = (MountFixtures.Mounted(Rows, TextCorpus.MixedBidi), MountFixtures.List(Rows, TextCorpus.MixedBidi, Changed));
        _expected = MountFixtures.Digest(nameof(Show), Show());
    }

    [Benchmark]
    public Mount Show() => ProceduralFixtures.Required(_mount).Show(ProceduralFixtures.Required(_view), Duration.Zero).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Show), _expected, MountFixtures.Digest(nameof(Show), Show()));
}
