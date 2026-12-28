using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record HeldFrame(NodaTime.Duration From) : IEffect<HeldFrame> {
    public static HeldFrame Default { get; } = new(NodaTime.Duration.Zero);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => context.At(From).Map(static held => Some<EffectResult>(held.Input));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShotTests {
    private static readonly Seq<Picture> s_frames = [.. Range(0, 48).Map(static _ => new Picture.Frame())];

    private static readonly EffectContext s_second = EffectSamples.Context() with {
        Time = NodaTime.Duration.FromSeconds(1d),
        Shot = new Shot(24d, static frame => (UInt128)frame, static (frame, _) => (s_frames[frame], EffectSamples.Context())),
    };

    private static Effect Held => EffectKind.Of<HeldFrame>("held-frame", EffectStage.SceneLight, EffectFamily.Film).First;

    [Fact]
    public void AnotherFrameArrivesWithTheEffectsBeforeItAsTheyStandAtItsOwnTime() {
        Effect brightening = EffectSamples.Entry(new SceneExposure(1f)) with {
            Motions = [new Motion(Property.Of(static (SceneExposure state) => state.Stops).Key, new MotionCurve.Keys([
                new MotionKey(NodaTime.Duration.FromSeconds(0.5d), 3d, Easing.Linear), new MotionKey(NodaTime.Duration.FromSeconds(1d), 5d, Easing.Linear),
            ]))],
        };
        Effect<HeldFrame> held = Assert.IsType<Effect<HeldFrame>>(Held);

        EffectGraph graph = EffectChain.Validated([brightening, held with { State = new HeldFrame(NodaTime.Duration.FromSeconds(0.5d)) }]).ThrowIfFail()
            .Graph(s_frames[24], s_second, EffectFiles.Create()).Run();

        Picture shown = graph.Root is Picture.Retained retained ? retained.Input : graph.Root;
        Picture.Point graded = Assert.IsType<Picture.Point>(shown);
        Assert.Same(s_frames[12], graded.Input);
        Assert.Equal(8f, Assert.IsType<ColorTransform.Affine>(graded.Transform).Matrix.M11, 1e-4f);
    }

    [Fact]
    public void ADelayWithoutAClipShowsTheFramesOfTheShotBeforeTheOneDrawnTheNewestFirst() {
        MapDisplacement slitScan = new(MapReading.Delay) { Span = NodaTime.Duration.FromMilliseconds(125) };

        EffectResult moved = EffectSamples.Chain(slitScan).Graph(s_frames[24], s_second, EffectFiles.Create()).Run().Steps[0].Result;

        Assert.Equal([s_frames[23], s_frames[22], s_frames[21]], Assert.IsType<EffectResult.Movement>(moved).Warp.Earlier);
    }

    [Fact]
    public void APictureOutsideAShotIsEveryFrameOfOne() {
        Picture still = new Picture.Frame();

        Assert.Same(still, EffectChain.Validated([Held]).ThrowIfFail().Graph(still, EffectSamples.Context(), EffectFiles.Create()).Run().Steps[0].Result switch {
            EffectResult.Replacement { Pass: var pass } => pass,
            _ => null,
        });
    }
}
