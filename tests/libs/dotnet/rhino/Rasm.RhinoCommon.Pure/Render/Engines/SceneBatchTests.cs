using CsCheck;
using Rasm.RhinoCommon.Render.Engines;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Engines;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SceneBatchTests {
    [Fact]
    public void ClearingTheBackgroundSurvivesRegroupingPendingUpdatesWithoutClearingReflections()
        => Gen.UInt.Select(Gen.UInt, Gen.UInt).Sample(static (background, reflection, replacement) => {
            const RenderSettings.EnvironmentUsage Sky = RenderSettings.EnvironmentUsage.Background;
            const RenderSettings.EnvironmentUsage Mirror = RenderSettings.EnvironmentUsage.Reflection;
            SceneEnvironment reflected = new(Guid.NewGuid(), reflection);
            SceneEnvironment replaced = reflected with { RenderHash = replacement };
            SceneBatch assigned = new() { Environments = HashMap((Sky, Some(new SceneEnvironment(Guid.NewGuid(), background))), (Mirror, Some(reflected))) };
            SceneBatch cleared = new() { Environments = HashMap((Sky, Option<SceneEnvironment>.None)) };
            SceneBatch relit = new() { Environments = HashMap((Mirror, Some(replaced))) };
            HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> expected = HashMap((Sky, Option<SceneEnvironment>.None), (Mirror, Some(replaced)));

            Assert.Equal(expected, assigned.Combine(cleared).Combine(relit).Environments);
            Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)).Environments);
        });
}
