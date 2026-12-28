using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SceneMotionTests {
    private const uint Wall = 1u;
    private static readonly SceneInstance s_wall = new(Guid.NewGuid(), 5u, Transform.Identity, Guid.NewGuid(), Layer: 0);
    private static readonly SceneMotion s_world = SceneMotion.Of(new SceneChanges { Instances = HashMap((Wall, Some(s_wall)), (2u, Some(s_wall))) });

    private static Transform Along(double distance) => Transform.Translation(distance, 0d, 0d);

    private static SceneChanges Dragged(double distance) => new() { Transforms = HashMap((Wall, Along(distance))) };

    [Fact]
    public void ADraggedInstanceMovesFromThePassLastDrawnAndSettlesInTheNext() {
        SceneMotion drawn = s_world.After(Dragged(1d)).Drawn;
        SceneMotion moving = drawn.After(Dragged(2d)).After(Dragged(5d));
        Assert.Equal(HashMap((Wall, new InstanceMotion(Along(5d), Some(Along(1d))))), moving.Motions);
        Assert.Equal(HashMap((Wall, new InstanceMotion(Along(5d), Some(Along(5d))))), moving.Drawn.Motions);
        Assert.True(moving.Drawn.Drawn.Motions.IsEmpty);
    }

    [Fact]
    public void OnlyWhatStoodThereLookingTheSameHasAPast() {
        Assert.True(s_world.Motions.IsEmpty);
        SceneMotion changed = s_world.After(new SceneChanges { Instances = HashMap((7u, Some(s_wall))), Materials = HashMap((Wall, 6u)) });
        Assert.Equal(HashMap((7u, new InstanceMotion(Transform.Identity, None)), (Wall, new InstanceMotion(Transform.Identity, None))), changed.Motions);
    }

    [Fact]
    public void RemovingAnInstanceAndPuttingItBackBeforeTheNextPassKeepsItsPast() {
        SceneMotion replaced = s_world
            .After(new SceneChanges { Instances = HashMap((Wall, Option<SceneInstance>.None)) })
            .After(new SceneChanges { Instances = HashMap((Wall, Some(s_wall with { Transform = Along(3d) }))) });
        Assert.Equal(HashMap((Wall, new InstanceMotion(Along(3d), Some(Transform.Identity)))), replaced.Motions);
    }
}
