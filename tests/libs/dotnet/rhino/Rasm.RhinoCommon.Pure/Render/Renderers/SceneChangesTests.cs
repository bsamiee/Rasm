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
        SceneSkylight dim = new(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 0.25d);
        SceneChanges assigned = new() {
            Environments = HashMap(
                (RenderSettings.EnvironmentUsage.Background, Some(new SceneEnvironment(Guid.NewGuid(), 7u))), (RenderSettings.EnvironmentUsage.Reflection, Some(reflected))),
            Skylight = dim,
        };
        SceneChanges cleared = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None)) };
        SceneChanges relit = new() {
            Environments = HashMap((RenderSettings.EnvironmentUsage.Reflection, Some(reflected with { RenderHash = 29u }))), Skylight = dim with { ShadowIntensity = 0.75d },
        };
        SceneChanges expected = new() {
            Environments = HashMap(
                (RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None), (RenderSettings.EnvironmentUsage.Reflection, Some(reflected with { RenderHash = 29u }))),
            Skylight = dim with { ShadowIntensity = 0.75d },
        };

        Assert.Equal(expected, assigned.Combine(cleared).Combine(relit));
        Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)));
        Assert.Equal(assigned, assigned.Combine(SceneChanges.None));
    }

    [Fact]
    public void ADropTakenTogetherWithItsDragLeavesNoDragToApplyTwice() {
        SceneChanges dragged = new() { Transforms = HashMap((1u, Transform.Translation(4d, 0d, 0d))), Materials = HashMap((1u, 9u)) };
        SceneChanges dropped = new() { Instances = HashMap((1u, Some(s_wall))) };

        Assert.Equal(dropped, dragged.Combine(dropped));
        Assert.Equal(dragged.Transforms, dropped.Combine(dragged).Transforms);
    }

    [Fact]
    public void AClippingPlaneRemovesWhatItsNormalPointsToAsFarAsItsDepthAndSparesWhatItsListsNameOrLeaveOut() {
        SceneInstance other = s_wall with { ObjectId = Guid.NewGuid(), Layer = 8 };
        SceneClip only = new(Plane.WorldXY, Some(2d), new ClipParticipation.Only(toHashSet(Seq(s_wall.ObjectId)), HashSet<int>()));
        SceneClip except = only with { Depth = None, Participation = new ClipParticipation.Except(HashSet<Guid>(), toHashSet(Seq(s_wall.Layer))) };

        Assert.Equal([false, true, false], Removed(only));
        Assert.Equal([false, true, true], Removed(except));
        Assert.Equal((true, false), (only.Clips(s_wall), only.Clips(other)));
        Assert.Equal((false, true), (except.Clips(s_wall), except.Clips(other)));

        static Seq<bool> Removed(SceneClip clip) => Seq(-1d, 1d, 3d).Map(height => clip.Removes(new Point3d(0d, 0d, height)));
    }
}
