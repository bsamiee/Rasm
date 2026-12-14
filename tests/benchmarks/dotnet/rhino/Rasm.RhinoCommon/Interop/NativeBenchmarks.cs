using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Benchmarks.Interop;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Interop", "macOS")]
[SupportedOSPlatform("macos")]
public class NativeBenchmarks {
    private EnvIO? _scope;
    private IO<Seq<Unit>>? _calls;

    [Params(1, 1_000)]
    public int Events { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run((Grasshopper2BenchPlugIn.BindNativeSession()
            >> NamedCallbacks.Register(nameof(NativeBenchmarks), static _ => IO.pure(unit))).OnUiThread().Scoped(_scope));
        _calls = toSeq(Range(0, Events)).TraverseM(static _ => NamedCallbacks.Execute(nameof(NativeBenchmarks), NamedCallbacks.Handled)).As().OnUiThread();
        DigestValidator.RequireEqual(nameof(Dispatch), Events, Dispatch());
    }

    [Benchmark]
    public int Dispatch() => RhinoBenchHost.Run(ProceduralFixtures.Required(_calls)).Count;

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Dispatch), Events, Dispatch());
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
        }
    }
}
