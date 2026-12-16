using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Engines;

namespace Rasm.RhinoCommon.Benchmarks.Render.Engines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class SceneBatchBenchmarks {
    private SceneBatch _pending = SceneBatch.Unchanged;
    private SceneBatch _updates = SceneBatch.Unchanged;

    [Params(128, 16_384)]
    public int Instances { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _pending = Frame(0);
        _updates = Frame(Instances / 2);
        Verify();
    }

    [Benchmark]
    public SceneBatch Combine() => _pending.Combine(_updates);

    [GlobalCleanup]
    public void Verify() {
        SceneBatch merged = Combine();
        DigestValidator.Require(nameof(Combine), merged.Transforms.Count == Instances + Instances / 2
            && merged.Materials.Count == merged.Transforms.Count
            && _updates.Transforms.ForAll(pair => merged.Transforms[pair.Key] == pair.Value)
            && _updates.Materials.ForAll(pair => merged.Materials[pair.Key] == pair.Value));
    }

    private SceneBatch Frame(int first)
        => new() {
            Transforms = toHashMap(Range(first, Instances).Select(index => ((uint)index, Transform.Translation(index % 64, index / 64, first * 0.01)))),
            Materials = toHashMap(Range(first, Instances).Select(index => ((uint)index, (uint)((index + first / 64) % 19)))),
        };
}
