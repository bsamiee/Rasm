using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render.PostEffects;
using Rhino.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PipelinePositionTests {
    private const float HostGamma = 2.2f;

    private static readonly Guid s_effect = Guid.NewGuid();

    private static readonly EffectChain s_stack = EffectChain.Validated(Seq(EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display)
        .Map(static stage => EffectCatalog.Standard.Kinds.First(kind => kind.Stage == stage).First).Strict()).ThrowIfFail();

    [Fact]
    public void WhatTheHostRunsAroundAStackDecidesItsStagesTheSignalItMeetsAndTheGammaStillToCome() {
        Transfer linear = new Transfer.Linear();

        Assert.Equal<(Seq<EffectStage> Stages, bool DisplayReferred, Transfer Signal, Option<float> Pending)>([
            ([EffectStage.SceneLight], false, linear, Some(HostGamma)),
            ([EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display], false, linear, Some(HostGamma)),
            ([EffectStage.Display], true, Transfer.Gamma.Of(HostGamma).ThrowIfFail(), None),
            ([EffectStage.Display], true, linear, None),
        ], Seq(
            Placed(PostEffectType.Early, PostEffectUuids.ToneMapper_Filmic, s_effect, PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.Gamma),
            Placed(PostEffectType.Early, PostEffectUuids.ToneMapper_Clamp, s_effect, PostEffectUuids.ToneMapper_Clamp, PostEffectUuids.Gamma),
            Placed(PostEffectType.Late, PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.Gamma, s_effect),
            Placed(PostEffectType.Late, PostEffectUuids.ToneMapper_Filmic, PostEffectUuids.ToneMapper_Filmic, s_effect)));
    }

    private static (Seq<EffectStage> Stages, bool DisplayReferred, Transfer Signal, Option<float> Pending) Placed(PostEffectType stage, Guid toneMapper, params Seq<Guid> order) {
        PipelinePosition position = PipelinePosition.Of(stage, s_effect, order, HostGamma, toneMapper).ThrowIfFail();
        EffectContext entered = position.Entered(new EffectContext(PixelExtent.Validated(4, 4).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb)).ThrowIfFail();
        return (position.Sliced(s_stack).ThrowIfFail().Effects.Map(static held => held.Kind.Stage).Strict(), entered.DisplayReferred, entered.Signal, position.Pending);
    }

    [Fact]
    public void AnInvalidHostGammaIsRefused()
        => Expect.FailedReason(PipelinePosition.Of(PostEffectType.Early, s_effect, [s_effect, PostEffectUuids.Gamma], -1f, None), RhinoReason.OutOfRange);
}
