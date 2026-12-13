using System.Globalization;
using BenchmarkDotNet.Attributes;
using Grasshopper2.Doc;
using Rasm.Benchmarking;
using Rasm.Grasshopper.Doc;

namespace Rasm.Grasshopper.Benchmarks.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Doc", CpuCounterDiagnoser.ProcessCounters)]
public class SolutionsBenchmarks {
    private Ladder? _ladder;

    [Params(102, 1_002)]
    public int Components { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _ladder = RhinoBenchHost.Run(DocFixtures.Built(Components));
        _ = Solved(Run());
    }

    [Benchmark]
    public Solution Run() {
        Ladder ladder = ProceduralFixtures.Required(_ladder);
        ladder.Document.Objects.ExpireAll();
        return RhinoBenchHost.Run(Solutions.Run(ladder.Document, SolutionMode.Headless));
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Solved(Run());
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _ladder?.Document.Close());
        }
    }

    private Unit Solved(Solution solution) {
        double sum = ProceduralFixtures.Required(_ladder).Sum;
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"solve-{Components}-computed"), solution.ComputableCount >= Components);
        DigestValidator.Require(string.Create(CultureInfo.InvariantCulture, $"solve-{Components}-sum"), double.Abs(DocFixtures.Expected(Components) - sum) <= double.Abs(sum) * 1e-10d);
        return unit;
    }
}
