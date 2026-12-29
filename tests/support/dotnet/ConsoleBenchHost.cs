namespace Rasm.Benchmarking;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class ConsoleBenchHost {
    private static int Main(string[] args) => new BenchHost.Headless().Run(typeof(ConsoleBenchHost).Assembly, args);
}
