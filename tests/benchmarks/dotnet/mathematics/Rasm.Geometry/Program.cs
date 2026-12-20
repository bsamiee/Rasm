using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) => BenchmarkEntry.RunConsoleAsync(typeof(Program).Assembly, args, BenchHost.Headless);
}
