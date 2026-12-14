using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Events", "macOS", CpuCounterDiagnoser.ProcessCounters)]
public class EventsBenchmarks {
    private const int Objects = 10_000;
    private readonly Atom<int> _raised = Atom(0);
    private EnvIO? _scope;

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run((Grasshopper2BenchPlugIn.BindNativeSession()
            >> Subscriptions.Changed(_raised).Coalesced(static count => count % Objects, static count => count).Attach(static _ => IO.pure(unit))).OnUiThread().Scoped(_scope));
    }

    [Benchmark(OperationsPerInvoke = Objects)]
    public int Import() => RhinoBenchHost.OnUiThread(() => Range(0, Objects).Fold(0, (_, _) => _raised.Swap(static count => count + 1)));

    [GlobalCleanup]
    public void Release() => _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
}
