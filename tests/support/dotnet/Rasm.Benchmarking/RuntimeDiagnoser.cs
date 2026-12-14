using System.Runtime;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RuntimeDiagnoser() : CaseDiagnoser(nameof(RuntimeDiagnoser)) {
    public static RuntimeDiagnoser Default { get; } = new();

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(RuntimeHandler), serializedConfig: null);
}

public sealed class RuntimeHandler : IterationHandler<(TimeSpan Paused, TimeSpan Compiling, long Compilations)> {
    protected override Fin<(TimeSpan, TimeSpan, long)> Mark()
        => (GC.GetTotalPauseDuration(), JitInfo.GetCompilationTime(), JitInfo.GetCompiledMethodCount());

    private protected override ValueTask<CaseReading> ClosedAsync(
        Seq<((TimeSpan Paused, TimeSpan Compiling, long Compilations) Start, (TimeSpan Paused, TimeSpan Compiling, long Compilations) Stop, long Operations)> windows,
        CancellationToken cancellationToken)
        => ValueTask.FromResult(new CaseReading()
            .Sampled("gc_pause_ns", windows.Map(static window => (window.Stop.Paused - window.Start.Paused).TotalNanoseconds / window.Operations))
            .Sampled("jit_ns", windows.Map(static window => (window.Stop.Compiling - window.Start.Compiling).TotalNanoseconds / window.Operations))
            .Sampled("jit_methods", windows.Map(static window => (double)(window.Stop.Compilations - window.Start.Compilations) / window.Operations)));
}
