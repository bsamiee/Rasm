using Rasm.Benchmarking;

namespace Rasm.Metal.Benchmarks;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public static class Program {
    public static int Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        return BenchmarkEntry.Run(typeof(Program).Assembly, args, BenchHost.Metal);
    }
}
