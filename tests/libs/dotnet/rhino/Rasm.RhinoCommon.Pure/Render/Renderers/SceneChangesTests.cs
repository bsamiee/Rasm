using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Geometry;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SceneChangesTests {
    private static readonly SceneInstance s_wall = new(Guid.NewGuid(), 5u, Transform.Identity, Guid.NewGuid(), Layer: 3);

    [Fact]
    public void RegroupingPendingUpdatesKeepsTheLatestValuesAndAClearedBackground() {
        SceneEnvironment reflected = new(Guid.NewGuid(), 11u);
        SceneEnvironment replaced = reflected with { RenderHash = 29u };
        SceneSkylight dim = new(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 0.25d);
        SceneSkylight bright = dim with { ShadowIntensity = 0.75d };
        SceneChanges assigned = new() {
            Environments = HashMap(
                (RenderSettings.EnvironmentUsage.Background, Some(new SceneEnvironment(Guid.NewGuid(), 7u))),
                (RenderSettings.EnvironmentUsage.Reflection, Some(reflected))),
            Skylight = dim,
        };
        SceneChanges cleared = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None)) };
        SceneChanges relit = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Reflection, Some(replaced))), Skylight = bright };
        SceneChanges expected = new() {
            Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None),
                (RenderSettings.EnvironmentUsage.Reflection, Some(replaced))),
            Skylight = bright,
        };
        Assert.Equal(expected, assigned.Combine(cleared).Combine(relit));
        Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)));
        Assert.Equal(assigned, assigned.Combine(SceneChanges.None));
    }

    [Fact]
    public void ADropTakenTogetherWithItsDragLeavesNoDragToApplyTwice() {
        SceneChanges dragged = new() { Transforms = HashMap((1u, Transform.Translation(4d, 0d, 0d))), Materials = HashMap((1u, 9u)) };
        SceneChanges dropped = new() { Instances = HashMap((1u, Some(s_wall))) };
        SceneChanges taken = dragged.Combine(dropped);
        Assert.True(taken.Transforms.IsEmpty);
        Assert.True(taken.Materials.IsEmpty);
        Assert.Equal(dragged.Transforms, dropped.Combine(dragged).Transforms);
    }

    [Theory]
    [InlineData(-1d, false)]
    [InlineData(1d, true)]
    [InlineData(3d, false)]
    public void ADepthLeavesWhatStandsBeyondIt(double height, bool removed) {
        SceneClip clip = new(Plane.WorldXY, Some(2d), new ClipParticipation.Everything());
        Assert.Equal(removed, clip.Removes(new Point3d(0d, 0d, height)));
        Assert.Equal(height > 0d, (clip with { Depth = None }).Removes(new Point3d(0d, 0d, height)));
    }

    [Fact]
    public void ListsDecideByObjectOrLayerWhatAPlaneClips() {
        SceneInstance other = s_wall with { ObjectId = Guid.NewGuid(), Layer = 8 };
        SceneClip byObject = new(Plane.WorldXY, None, new ClipParticipation.Only(toHashSet(Seq(s_wall.ObjectId)), HashSet<int>()));
        SceneClip sparing = byObject with { Participation = new ClipParticipation.Except(HashSet<Guid>(), toHashSet(Seq(s_wall.Layer))) };
        Assert.Equal((true, false), (byObject.Clips(s_wall), byObject.Clips(other)));
        Assert.Equal((false, true), (sparing.Clips(s_wall), sparing.Clips(other)));
    }
}
