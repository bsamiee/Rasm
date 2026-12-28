using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Renderers;

namespace Rasm.RhinoCommon.Benchmarks.Render.Renderers;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class SceneMotionBenchmarks {
    private SceneMotion _drawn = SceneMotion.Of(SceneChanges.None);
    private SceneChanges _dragged = SceneChanges.None;

    [Params(4_096, 40_000)]
    public int Instances { get; init; }

    [GlobalSetup]
    public void Prepare() {
        SceneInstance block = new(Guid.NewGuid(), 1u, Transform.Identity, Guid.NewGuid(), Layer: 0);
        _drawn = SceneMotion.Of(new SceneChanges {
            Instances = toHashMap(Enumerable.Range(0, Instances).Select(index => ((uint)index, Some(block with { Transform = Transform.Translation(index, 0d, 0d) })))),
        });
        _dragged = new SceneChanges { Transforms = HashMap((0u, Transform.Translation(0d, 1d, 0d))) };
        Verify();
    }

    [Benchmark]
    public HashMap<uint, InstanceMotion> Dragged() => _drawn.After(_dragged).Motions;

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require(nameof(Dragged), Dragged() == HashMap((0u, new InstanceMotion(Transform.Translation(0d, 1d, 0d), Some(Transform.Translation(0d, 0d, 0d))))));
}
