using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.PostEffects;
using Rhino.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PipelinePositionTests {
    private const float HostGamma = 2.2f;

    private static readonly Seq<EffectStage> s_stages = [EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display];

    [Fact]
    public void AnEarlyStackAheadOfAnHdrToneMapperKeepsSceneLightAndLeavesTheGammaForTheHost() {
        Guid effect = Guid.NewGuid();
        PipelinePosition position = PipelinePosition.Of(PostEffectType.Early, effect, [effect, PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.Gamma],
            HostGamma, PostEffectUuids.ToneMapper_Filmic).ThrowIfFail();
        EffectContext entered = position.Entered(Context()).ThrowIfFail();

        Assert.False(position.Forms);
        Assert.True(position.Applied.IsNone);
        Assert.Equal(Some(HostGamma), position.Pending);
        Assert.Equal<EffectStage>([EffectStage.SceneLight], position.Sliced(Stack()).ThrowIfFail().Effects.Map(static held => held.Kind.Stage));
        Assert.False(entered.Formed);
    }

    [Fact]
    public void AnEarlyStackAheadOfTheClampingToneMapperFormsTheWholeStack() {
        Guid effect = Guid.NewGuid();
        EffectChain stack = Stack();
        PipelinePosition position = PipelinePosition.Of(PostEffectType.Early, effect, [effect, PostEffectUuids.ToneMapper_Clamp, PostEffectUuids.Gamma],
            HostGamma, PostEffectUuids.ToneMapper_Clamp).ThrowIfFail();

        Assert.True(position.Forms);
        Assert.True(position.Pending.IsSome);
        Assert.Same(stack, position.Sliced(stack).ThrowIfFail());
    }

    [Fact]
    public void ALateStackAfterTheHostGammaSeesEncodedDisplaySignalAndRunsOnlyDisplayEffects() {
        Guid effect = Guid.NewGuid();
        PipelinePosition position = PipelinePosition.Of(PostEffectType.Late, effect, [PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.Gamma, effect],
            HostGamma, PostEffectUuids.ToneMapper_Filmic).ThrowIfFail();
        EffectContext entered = position.Entered(Context()).ThrowIfFail();

        Assert.True(position.Pending.IsNone);
        Assert.Equal<EffectStage>([EffectStage.Display], position.Sliced(Stack()).ThrowIfFail().Effects.Map(static held => held.Kind.Stage));
        Assert.True(entered.DisplayReferred);
        Assert.Equal(HostGamma, Assert.IsType<Transfer.Gamma>(entered.Signal).Exponent);
    }

    [Fact]
    public void AGammaValueWithoutTheGammaEffectInThePipelineEncodesNothing() {
        Guid effect = Guid.NewGuid();
        PipelinePosition position = PipelinePosition.Of(PostEffectType.Late, effect, [PostEffectUuids.ToneMapper_Filmic, effect],
            HostGamma, PostEffectUuids.ToneMapper_Filmic).ThrowIfFail();

        Assert.True(position.Applied.IsNone && position.Pending.IsNone);
        Assert.True(position.Entered(Context()).ThrowIfFail().DisplayReferred);
        Assert.IsType<Transfer.Linear>(position.Entered(Context()).ThrowIfFail().Signal);
    }

    [Fact]
    public void AnInvalidHostGammaIsRefused() {
        Guid effect = Guid.NewGuid();

        Expect.FailedReason(PipelinePosition.Of(PostEffectType.Early, effect, [effect, PostEffectUuids.Gamma], -1f, None), RhinoReason.OutOfRange);
    }

    private static EffectContext Context() => new(PixelExtent.Validated(4, 4).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);

    private static EffectChain Stack()
        => EffectChain.Validated(s_stages.Choose(static stage => EffectCatalog.Standard.Kinds
                .Find(kind => kind.Stage == stage && kind.Mixes)
                .Map(static kind => kind.First with { Id = Guid.NewGuid() }))
            .Strict()).ThrowIfFail();
}
