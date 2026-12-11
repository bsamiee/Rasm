using Rasm.Benchmarking;

namespace Rasm.Libraries.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) =>
        BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchProfile.Headless, CancellationToken.None);
}
