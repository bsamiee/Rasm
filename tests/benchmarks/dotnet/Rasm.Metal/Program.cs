using Rasm.Benchmarking;

namespace Rasm.Metal.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        return BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchProfile.MetalInProcess, CancellationToken.None);
    }
}
