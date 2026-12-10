using Rasm.Benchmarks.Harness;

namespace Rasm.Core.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) =>
        BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchProfile.Headless, CancellationToken.None);
}
