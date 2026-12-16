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
            RenderSettings.EnvironmentUsage sky = RenderSettings.EnvironmentUsage.Background;
            RenderSettings.EnvironmentUsage mirror = RenderSettings.EnvironmentUsage.Reflection;
            SceneEnvironment reflected = new(Guid.NewGuid(), reflection);
            SceneEnvironment replaced = reflected with { RenderHash = replacement };
            SceneBatch assigned = new() { Environments = HashMap((sky, Some(new SceneEnvironment(Guid.NewGuid(), background))), (mirror, Some(reflected))) };
            SceneBatch cleared = new() { Environments = HashMap((sky, Option<SceneEnvironment>.None)) };
            SceneBatch relit = new() { Environments = HashMap((mirror, Some(replaced))) };
            HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> expected = HashMap((sky, Option<SceneEnvironment>.None), (mirror, Some(replaced)));

            Assert.Equal(expected, assigned.Combine(cleared).Combine(relit).Environments);
            Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)).Environments);
        });
}
