using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;

namespace Rasm.UI.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Mount")]
public class MountBenchmarks {
    private Host? _host;
    private View? _view;
    private ulong _expected;

    [Params(40, 400)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public TextCorpus Script { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_host, _view) = (MountFixtures.Host(Rows, MountFixtures.Culture(Script)), MountFixtures.List(Rows, Script));
        _expected = MountFixtures.Digest(nameof(Create), Create());
    }

    [Benchmark]
    public Mount Create() => Mount.Create(ProceduralFixtures.Required(_host), StyleSheet.Base, ProceduralFixtures.Required(_view), MountFixtures.Shaping).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Create), _expected, MountFixtures.Digest(nameof(Create), Create()));
}
