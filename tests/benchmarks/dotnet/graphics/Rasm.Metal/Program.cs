using Rasm.Benchmarking;

namespace Rasm.Metal.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static async Task<int> Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        using MetalGpuDiagnoser diagnosis = new(TimeProvider.System);
        return await BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchHost.Metal).ConfigureAwait(false);
    }
}
