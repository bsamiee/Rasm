using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectNeedsTests {
    private static readonly LensFlare s_dark = LensFlare.Default with { Source = new FlareSource.Sun(), Hotspot = None, Starburst = None, Bar = None, Ring = None, Ghosts = None };

    public static TheoryData<IEffect> Idle => new() {
        new SceneExposure(),
        s_dark,
        new Fog.Depth { Density = 0f },
        new EdgeDetect { Lines = new EdgeLines { Width = None } },
        new MapDisplacement(MapReading.Gradient) { Source = Some("missing.png") },
        new CornerPin(),
    };

    [Theory]
    [MemberData(nameof(Idle), DisableDiscoveryEnumeration = true)]
    public void AnEffectThatChangesNothingLeavesThePictureAsItIsAndAsksForNothing(IEffect state) {
        Picture input = new Picture.Frame();
        EffectChain chain = EffectSamples.Chain(state);

        Assert.Same(input, chain.Graph(input, EffectSamples.Context(), EffectFiles.Create()).Run().Root);
        Assert.Equal(EffectNeeds.None, chain.Needs);
    }

    [Fact]
    public void OneLitPartOfAFlareAsksForTheDepthThatHidesTheSunAndRefusesASceneWithoutLights() {
        EffectChain chain = EffectSamples.Chain(s_dark with { Hotspot = Some(-2f) });

        Assert.Equal<PlaneRole>([PlaneRole.Depth], chain.Needs.Guides);
        Assert.Equal(s_dark.Source, Expect.FailedReason(
            chain.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void OnlyActiveRaysRequestTheirSourceAndDestinationMattes() {
        Guid light = Guid.NewGuid();
        Guid owner = Guid.NewGuid();
        Effect rays = EffectSamples.Entry(LightRays.Default with {
            Source = new FlareSource.Light(light) { Occlusion = false },
            From = new CoverageSource.Objects([owner]),
        }) with { Where = new CoverageSource.Subject() };
        Effect suppressed = EffectSamples.Entry(GeometryOutline.Default) with { Mix = 0f };

        Assert.Equal(new EffectNeeds { Lights = [light], Owners = [owner], Guides = [PlaneRole.ObjectId], Subject = true },
            EffectChain.Validated([suppressed, rays]).ThrowIfFail().Needs);
    }
}
