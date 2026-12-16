using Rasm.Benchmarking;

namespace Rasm.Imaging.Benchmarks;

public static class Program {
    public static Task<int> Main(string[] args) => BenchmarkEntry.RunAsync(typeof(Program).Assembly, args, BenchHost.Headless);
}
