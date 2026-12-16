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
            RenderEnvironment.Usage sky = RenderEnvironment.Usage.Background;
            RenderEnvironment.Usage mirror = RenderEnvironment.Usage.ReflectionAndRefraction;
            SceneBatch assigned = new() { Environments = HashMap((sky, Some(background)), (mirror, Some(reflection))) };
            SceneBatch cleared = new() { Environments = HashMap((sky, Option<uint>.None)) };
            SceneBatch relit = new() { Environments = HashMap((mirror, Some(replacement))) };
            HashMap<RenderEnvironment.Usage, Option<uint>> expected = HashMap((sky, Option<uint>.None), (mirror, Some(replacement)));

            Assert.Equal(expected, assigned.Combine(cleared).Combine(relit).Environments);
            Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)).Environments);
        });
}
