using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Renderers;

namespace Rasm.RhinoCommon.Benchmarks.Render.Renderers;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum SceneEdit {
    MoveOne = 0,
    ReplaceAll = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class SceneChangesBenchmarks {
    private SceneChanges _pending = SceneChanges.None;
    private SceneChanges _changes = SceneChanges.None;
    private ulong _expected;

    [Params(256, 1_024, 4_096, 16_384)]
    public int Instances { get; init; }

    [ParamsAllValues]
    public SceneEdit Edit { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Random random = new(351);
        ImmutableArray<(uint Id, Transform Pose, uint Material)> rows = [.. Enumerable.Range(0, Instances).Select(index =>
            ((uint)index, Transform.Translation(Drawn(), Drawn(), Drawn()), (uint)random.Next(64)))];
        _pending = new SceneChanges {
            Transforms = toHashMap(rows.Select(static row => (row.Id, row.Pose))),
            Materials = toHashMap(rows.Select(static row => (row.Id, row.Material))),
        };
        _changes = Edit switch {
            SceneEdit.MoveOne => new SceneChanges { Transforms = toHashMap(Seq((rows[0].Id, Transform.Translation(Vector3d.XAxis) * rows[0].Pose))) },
            SceneEdit.ReplaceAll => new SceneChanges {
                Transforms = toHashMap(rows.Select(static row => (row.Id, Transform.Translation(Vector3d.XAxis) * row.Pose))),
                Materials = toHashMap(rows.Select(static row => (row.Id, row.Material + 1u))),
            },
        };
        _expected = Digest(Combine());

        double Drawn() => double.Lerp(-120d, 120d, random.NextDouble());
    }

    [Benchmark]
    public SceneChanges Combine() => _pending.Combine(_changes);

    private ulong Digest(SceneChanges merged) {
        DigestValidator.Require(nameof(Combine), merged.Transforms.Count == Instances && merged.Materials.Count == Instances
            && _pending.Transforms.ForAll(row => merged.Transforms[row.Key] == _changes.Transforms.Find(row.Key).IfNone(row.Value))
            && _pending.Materials.ForAll(row => merged.Materials[row.Key] == _changes.Materials.Find(row.Key).IfNone(row.Value)));
        Transform[] poses = [.. Enumerable.Range(0, Instances).Select(index => merged.Transforms[(uint)index])];
        uint[] materials = [.. Enumerable.Range(0, Instances).Select(index => merged.Materials[(uint)index])];
        ulong poseDigest = DigestValidator.HashSpan(poses);
        ulong materialDigest = DigestValidator.HashSpan(materials);
        return DigestValidator.HashSpan([poseDigest, materialDigest]);
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Combine), _expected, Digest(Combine()));
}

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
