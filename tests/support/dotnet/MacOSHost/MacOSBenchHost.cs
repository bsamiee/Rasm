namespace Rasm.Benchmarking;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class MacOSBenchHost {
    private static int Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        return BenchmarkEntry.Run(typeof(MacOSBenchHost).Assembly, args, new BenchHost.Metal(TimeProvider.System));
    }
}
