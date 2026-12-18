using Rasm.Benchmarking;

namespace Rasm.Metal.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        return BenchmarkEntry.RunConsoleAsync(typeof(Program).Assembly, args, BenchHost.Metal);
    }
}
