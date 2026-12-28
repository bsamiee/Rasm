using Rasm.Benchmarking;

namespace Rasm.Diagnostics.Benchmarks;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public static class Program {
    public static int Main(string[] args) => BenchmarkEntry.Run(typeof(Program).Assembly, args, BenchHost.Headless);
}
