using Rasm.Benchmarks.Harness;

namespace Rasm.Metal.Benchmarks;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Program {
    public static Task<int> Main(string[] args) =>
        BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchProfile.MetalInProcess, CancellationToken.None);
}
