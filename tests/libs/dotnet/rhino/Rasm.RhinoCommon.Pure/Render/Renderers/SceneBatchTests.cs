using Rasm.RhinoCommon.Render.Renderers;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SceneBatchTests {
    [Fact]
    public void RegroupingPendingUpdatesKeepsTheLatestValuesAndAClearedBackground() {
        SceneEnvironment reflected = new(Guid.NewGuid(), 11u);
        SceneEnvironment replaced = reflected with { RenderHash = 29u };
        SceneSkylight dim = new(Enabled: true, UsesCustomEnvironment: false, ShadowIntensity: 0.25d);
        SceneSkylight bright = dim with { ShadowIntensity = 0.75d };
        SceneBatch assigned = new() {
            Environments = HashMap(
                (RenderSettings.EnvironmentUsage.Background, Some(new SceneEnvironment(Guid.NewGuid(), 7u))),
                (RenderSettings.EnvironmentUsage.Reflection, Some(reflected))),
            Skylight = dim,
        };
        SceneBatch cleared = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None)) };
        SceneBatch relit = new() { Environments = HashMap((RenderSettings.EnvironmentUsage.Reflection, Some(replaced))), Skylight = bright };
        SceneBatch expected = new() {
            Environments = HashMap((RenderSettings.EnvironmentUsage.Background, Option<SceneEnvironment>.None),
                (RenderSettings.EnvironmentUsage.Reflection, Some(replaced))),
            Skylight = bright,
        };
        Assert.Equal(expected, assigned.Combine(cleared).Combine(relit));
        Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)));
        Assert.Equal(assigned, assigned.Combine(SceneBatch.Unchanged));
    }
}
