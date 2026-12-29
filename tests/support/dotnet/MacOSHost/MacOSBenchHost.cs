namespace Rasm.Benchmarking;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class MacOSBenchHost {
    private static int Main(string[] args) {
        SynchronizationContext.SetSynchronizationContext(syncContext: null);
        return new BenchHost.Metal(TimeProvider.System, TimeSpan.FromSeconds(8)).Run(typeof(MacOSBenchHost).Assembly, args);
    }
}
