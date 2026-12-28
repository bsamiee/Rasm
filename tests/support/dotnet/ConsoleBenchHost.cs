namespace Rasm.Benchmarking;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class ConsoleBenchHost {
    private static int Main(string[] args) => BenchmarkEntry.Run(typeof(ConsoleBenchHost).Assembly, args, new BenchHost.Headless());
}
