using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StackDefinitionTests {
    [Fact]
    public async Task AModelStoringNoStackRendersUntouchedWhileAnEditBeginsFromTheCatalogsOpeningChain() {
        StackDefinition definition = new(EffectCatalog.Standard);
        EffectChain running = await definition.Restored(None).RunAsync(TestContext.Current.CancellationToken);

        Assert.False(definition.Runs(running));
        Assert.True(definition.Runs(definition.Start));
        Assert.Equal(EffectCatalog.Standard.Initial, definition.Start);
    }
}
