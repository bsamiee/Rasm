using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Events", "macOS", CpuCounterDiagnoser.ProcessCounters)]
public class EventsBenchmarks {
    private const int Objects = 10_000;
    private readonly Atom<int> _raised = Atom(0);
    private EnvIO? _scope;

    [GlobalSetup]
    public void Prepare() {
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run((RhinoBenchHost.Native >> HostEvent.Of(_raised).PerTurn.Within(static _ => IO.pure(unit), Delivery.Started)).OnMainThread.Scoped(Optional(_scope)));
    }

    [Benchmark(OperationsPerInvoke = Objects)]
    public int Import() => RhinoBenchHost.OnMainThread(() => Range(0, Objects).Fold(0, (_, _) => _raised.Swap(static count => count + 1)));

    [GlobalCleanup]
    public void Release() => _ = RhinoBenchHost.OnMainThread(() => _scope?.Dispose());
}
