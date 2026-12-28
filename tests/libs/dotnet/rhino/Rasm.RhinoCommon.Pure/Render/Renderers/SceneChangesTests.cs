using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Geometry;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SceneChangesTests {
    private const uint Wall = 1u;
    private const uint Door = 2u;
    private static readonly SceneInstance s_wall = new(Guid.NewGuid(), 5u, Transform.Identity, Guid.NewGuid(), Layer: 3);
    private static readonly SceneMotion s_world = SceneMotion.Of(new SceneChanges { Instances = HashMap((Wall, Some(s_wall)), (Door, Some(s_wall))) });

    private static Transform Along(double distance) => Transform.Translation(distance, 0d, 0d);

    private static SceneChanges Dragged(double distance) => new() { Transforms = HashMap((Wall, Along(distance))) };

    // --- [COMBINING]

    [Fact]
    public void ChangesTakenTogetherKeepTheLatestValuesAndAClearedBackgroundHoweverTheyAreGrouped() {
        SceneEnvironment sky = new(Guid.NewGuid(), 11u);
        SceneChanges assigned = new() {
            Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Some(sky)), (RenderSettings.EnvironmentUsage.Reflection, Some(sky))),
            Skylight = new SceneSkylight(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 0.25d),
        };
        SceneChanges cleared = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None)) };
        SceneChanges relit = new() {
            Environments = HashMap((RenderSettings.EnvironmentUsage.Reflection, Some(sky with { RenderHash = 29u }))),
            Skylight = new SceneSkylight(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 0.75d),
        };
        SceneChanges expected = relit with { Environments = cleared.Environments + relit.Environments };

        Assert.Equal(expected, assigned.Combine(cleared).Combine(relit));
        Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)));
    }

    [Fact]
    public void ADropTakenTogetherWithItsDragLeavesNoDragToApplyTwice() {
        SceneChanges dragged = Dragged(4d) with { Materials = HashMap((Wall, 9u)) };
        SceneChanges dropped = new() { Instances = HashMap((Wall, Some(s_wall))) };

        Assert.Equal(dropped, dragged.Combine(dropped));
        Assert.Equal(dragged.Transforms, dropped.Combine(dragged).Transforms);
    }

    // --- [CLIPPING]

    [Fact]
    public void AClippingPlaneRemovesTheSideItsNormalPointsToAsFarAsItsDepth() {
        SceneClip clip = new(Plane.WorldXY, Some(2d), new ClipParticipation.Everything());

        Assert.Equal([false, true, false], Removed(clip));
        Assert.Equal([false, true, true], Removed(clip with { Depth = None }));

        static Seq<bool> Removed(SceneClip clip) => Seq(-1d, 1d, 3d).Map(height => clip.Removes(new Point3d(0d, 0d, height)));
    }

    [Fact]
    public void ListsDecideByObjectOrLayerWhatAPlaneClips() {
        SceneInstance other = s_wall with { ObjectId = Guid.NewGuid(), Layer = 8 };
        SceneClip byObject = new(Plane.WorldXY, None, new ClipParticipation.Only(toHashSet(Seq(s_wall.ObjectId)), HashSet<int>()));
        SceneClip sparing = byObject with { Participation = new ClipParticipation.Except(HashSet<Guid>(), toHashSet(Seq(s_wall.Layer))) };

        Assert.Equal((true, false), (byObject.Clips(s_wall), byObject.Clips(other)));
        Assert.Equal((false, true), (sparing.Clips(s_wall), sparing.Clips(other)));
    }

    // --- [MOTION]

    [Fact]
    public void ADraggedInstanceMovesFromThePassLastDrawnAndSettlesInTheNext() {
        SceneMotion moving = s_world.After(Dragged(1d)).Drawn.After(Dragged(2d)).After(Dragged(5d));

        Assert.Equal(HashMap((Wall, new InstanceMotion(Along(5d), Some(Along(1d))))), moving.Motions);
        Assert.Equal(HashMap((Wall, new InstanceMotion(Along(5d), Some(Along(5d))))), moving.Drawn.Motions);
        Assert.True(moving.Drawn.Drawn.Motions.IsEmpty);
    }

    [Fact]
    public void OnlyWhatStoodThereLookingTheSameHasAPastEvenWhenRhinoRemovedItAndPutItBack() {
        SceneMotion changed = s_world
            .After(new SceneChanges { Instances = HashMap((Door, Option<SceneInstance>.None), (7u, Some(s_wall))), Materials = HashMap((Wall, 6u)) })
            .After(new SceneChanges { Instances = HashMap((Door, Some(s_wall with { Transform = Along(3d) }))) });

        Assert.True(s_world.Motions.IsEmpty);
        Assert.Equal(HashMap(
            (Wall, new InstanceMotion(Transform.Identity, None)),
            (Door, new InstanceMotion(Along(3d), Some(Transform.Identity))),
            (7u, new InstanceMotion(Transform.Identity, None))), changed.Motions);
    }
}
