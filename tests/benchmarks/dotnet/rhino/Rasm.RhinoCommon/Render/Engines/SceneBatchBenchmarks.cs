using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Engines;

namespace Rasm.RhinoCommon.Benchmarks.Render.Engines;

public enum SceneEdit { MoveOne, ReplaceAll }

[BenchmarkCategory("Render")]
public class SceneBatchBenchmarks {
    private SceneBatch _pending = SceneBatch.Unchanged;
    private SceneBatch _changes = SceneBatch.Unchanged;

    [Params(256, 1_024, 4_096, 16_384)]
    public int Instances { get; init; }

    [ParamsAllValues]
    public SceneEdit Edit { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ImmutableArray<(uint Id, Transform Pose, uint Material)> rows = new DeterministicLcg(351u).Generate(Instances, static (rng, index) => {
            (Point3d origin, DeterministicLcg next) = rng.NextPoint(120d);
            (int material, DeterministicLcg after) = next.NextInt(0, 64);
            return (((uint)index, Transform.Translation(origin.X, origin.Y, origin.Z), (uint)material), after);
        }).Items;
        _pending = new SceneBatch {
            Transforms = toHashMap(rows.Select(static row => (row.Id, row.Pose))),
            Materials = toHashMap(rows.Select(static row => (row.Id, row.Material))),
        };
        _changes = Edit switch {
            SceneEdit.MoveOne => new SceneBatch { Transforms = toHashMap(Seq((rows[0].Id, Transform.Translation(Vector3d.XAxis) * rows[0].Pose))) },
            SceneEdit.ReplaceAll => new SceneBatch {
                Transforms = toHashMap(rows.Select(static row => (row.Id, Transform.Translation(Vector3d.XAxis) * row.Pose))),
                Materials = toHashMap(rows.Select(static row => (row.Id, row.Material + 1u))),
            },
        };
        Verify();
    }

    [Benchmark]
    public SceneBatch Combine() => _pending.Combine(_changes);

    [GlobalCleanup]
    public void Verify() {
        SceneBatch merged = Combine();
        DigestValidator.Require(nameof(Combine), merged.Transforms.Count == Instances && merged.Materials.Count == Instances
            && _pending.Transforms.ForAll(row => merged.Transforms[row.Key] == _changes.Transforms.Find(row.Key).IfNone(row.Value))
            && _pending.Materials.ForAll(row => merged.Materials[row.Key] == _changes.Materials.Find(row.Key).IfNone(row.Value)));
    }
}
