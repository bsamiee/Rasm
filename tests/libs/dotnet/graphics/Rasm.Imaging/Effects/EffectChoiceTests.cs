using System.Linq.Expressions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectChoiceTests {

    // --- [SETTINGS]

    [Fact]
    public void PreviewsSweepTheMainSettingOrElseTheMixAndLeaveTheRestAlone() {
        Effect<SceneExposure> light = EffectSamples.Entry(new SceneExposure(7f)) with { Mix = 0.375f, Where = Coverage.Shadows, Blend = BlendingMode.Screen };
        Effect<CornerPin> pin = EffectSamples.Entry(CornerPin.Default) with { Mix = 0.25f };

        Assert.Equal<Effect>(
            [light with { State = new SceneExposure(-4f) }, light with { State = new SceneExposure(0f) }, light with { State = new SceneExposure(4f) }], light.Of.Around(light, 3));
        Assert.Equal<Effect>([pin with { Mix = 0f }, pin with { Mix = 0.5f }, pin with { Mix = 1f }], pin.Of.Around(pin, 3));
    }

    [Fact]
    public void BlurPreviewsSpanSharpToTheUsualLargestRadiusAndKeepTheRadiusCoverage() {
        Effect<Defocus> blur = EffectSamples.Entry<Defocus>(new Defocus.Uniform {
            Radius = new Varying<ShortSideLength>(ShortSideLength.Create(0.0125f)) { Follows = Some(Coverage.Far), Least = 0.5f },
        });

        Seq<Varying<ShortSideLength>> previews = blur.Of.Around(blur, 3).Map(static sample => Assert.IsType<Effect<Defocus>>(sample).State.Radius).Strict();

        Expect.Close([0f, 0.025f, 0.05f], [.. previews.Map(static radius => (float)radius.Value)], 1e-6f);
        Assert.All(previews, static radius => Assert.Equal((Some(Coverage.Far), 0.5f), (radius.Follows, radius.Least)));
    }

    [Fact]
    public void PosterizeEditsReachEveryLevelCountItsPassAccepts() {
        Property<Posterize, int> levels = Property.Of(static (Posterize state) => state.Levels);

        Assert.Equal(257, levels.Written(Posterize.Default, 257).ThrowIfFail().Levels);
        _ = Expect.FailedReason(levels.Written(Posterize.Default, 1), EditingReason.Range);
    }

    [Fact]
    public void ASettingForAnotherKindCannotEditACompatibleNumericField() {
        Property<Effect, float> stops = Effect.Setting(static (SceneExposure effect) => effect.Stops);
        Effect field = EffectSamples.Entry(new PrimaryGrade(White: 1f));

        Assert.True(stops.Read(field).IsNone);
        Assert.Equal(field.Kind.Key, Assert.IsType<string>(Expect.FailedReason(stops.Written(field, 0.5f), ImagingReason.Mismatch).Subject));
    }

    // --- [COVERAGE]

    [Fact]
    public void AMissingSecondGuideRefusesTheWholeMaskAndNamesTheMissingPlane() {
        Picture input = new Picture.Frame();
        Coverage area = new(new CoverageSource.Subject(), CoverageSource.Distance.Default);
        EffectContext context = EffectSamples.Context() with { Subject = Some(input) };

        Assert.Equal(PlaneRole.Depth, Expect.FailedReason(area.Plane(input, context), ImagingReason.Missing).Subject);
    }

    // --- [LATTICES]

    [Fact]
    public void EveryDisplayEncodingALatticeBakeWritesCanBeReadBackIncludingBothRangesOfPqAndHlg() {
        ImmutableHashSet<Transfer> read = [.. Offered(static (LutInput.Encoded state) => state.Transfer, LutInput.Encoded.Default)];
        ImmutableHashSet<Transfer> written = [.. Offered(static (EffectLut table) => table.Transfer, new EffectLut())];
        ImmutableHashSet<Transfer> displayed = [.. new[] { DynamicRange.Standard, DynamicRange.High }
            .SelectMany(static range => new Transfer[] { Transfer.Pq.Of(range).ThrowIfFail(), Transfer.Hlg.Of(range).ThrowIfFail() })];

        Assert.Subset(written, displayed);
        Assert.Subset(read, written);
    }

    [Fact]
    public void AShapedLatticeMayBeSavedAsACubeButNeverAsAOneDimensionalCurve() {
        Seq<LutFormat> formats = Offered(static (EffectLut table) => table.Format, new EffectLut());

        Assert.Contains(LutFormat.Cube, formats);
        Assert.DoesNotContain(LutFormat.Spi1d, formats);
        Assert.DoesNotContain(LutFormat.SpiMatrix, formats);
    }

    private static Seq<T> Offered<TState, T>(Expression<Func<TState, T>> member, TState state) where TState : notnull where T : notnull
        => Assert.IsType<Domain<T>.Offered>(Property.Of(member).Domain(state)).Items;

    [Fact]
    public void LatticeEditingStopsAtTheLastCubeThatFitsTheSuppliedCanvas() {
        Property<EffectLut, int> size = Property.Of(static (EffectLut table) => table.Size);
        EffectLut table = new EffectLut().BoundedBy(PixelExtent.Validated(65_536, 65_536).ThrowIfFail());

        Assert.Equal((1625, 2), (size.Written(table, 1625).ThrowIfFail().Size, size.Written(table, 2).ThrowIfFail().Size));
        _ = Expect.FailedReason(size.Written(table, 1626), EditingReason.Range);
        _ = Expect.FailedReason(size.Written(table, 1), EditingReason.Range);
    }
}
