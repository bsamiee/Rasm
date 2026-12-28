using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Video;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CodecStreamTests {
    private const double Rate = 24d;

    private static EffectContext At(int frame, PixelExtent? size = null, Func<int, UInt128>? key = null) {
        EffectContext context = new(size ?? PixelExtent.Validated(1280, 720).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb) { Time = NodaTime.Duration.FromSeconds(frame / Rate) };
        return context with { Shot = new Shot(Rate, key ?? (static number => (UInt128)number), (_, asked) => ((Picture)new Picture.Frame(), context with { Extent = asked.IfNone(context.Extent) })) };
    }

    private static Option<CodedFrame> Coded(EffectContext context, CodecStream? stream = null)
        => EffectSamples.Chain(stream ?? CodecStream.Default).Graph(new Picture.Frame(), context, EffectFiles.Create()).Run().Steps.Head
            .Map(static step => Found(Assert.IsType<EffectResult.Replacement>(step.Result).Pass));

    private static CodedFrame Found(Picture picture)
        => picture switch {
            Picture.Generated { Field: CodedFrame coded } => coded,
            Picture.InputPass pass => Found(pass.Input),
            _ => throw new InvalidOperationException($"{picture.GetType().Name} leads to no coded frame"),
        };

    private static CodedFrame Shown(EffectContext context, CodecStream? stream = null) => Coded(context, stream).ToFin(Errors.None).ThrowIfFail();

    // --- [NAMES]

    [Fact]
    public void AFrameHasOneNameWhicheverFrameThePersonStandsOn() {
        CodedFrame late = Shown(At(40));

        Assert.Equal(Shown(At(12)).Key, late.Earlier(12).ThrowIfFail().Key);
        Assert.NotEqual(late.Key, late.Earlier(12).ThrowIfFail().Key);
    }

    [Fact]
    public void AFrameRenderedAgainRenamesItselfAndEveryFrameAfterItAndNoneBefore() {
        CodedFrame before = Shown(At(40));
        CodedFrame after = Shown(At(40, key: static number => number is 8 ? UInt128.MaxValue : (UInt128)number));

        Assert.Equal([true, false, false], new[] { 7, 8, 40 }.Select(number => before.Earlier(number).ThrowIfFail().Key == after.Earlier(number).ThrowIfFail().Key));
    }

    public static TheoryData<int, int> Prints => new() { { 1280, 720 }, { 1920, 1080 }, { 3841, 2160 }, { 16384, 9216 } };

    [Theory]
    [MemberData(nameof(Prints), DisableDiscoveryEnumeration = true)]
    public void AStreamAsksForTheFrameAndTheOneBeforeItAtOneSizeWhateverSizeIsPrinted(int width, int height) {
        PixelExtent print = PixelExtent.Validated(width, height).ThrowIfFail();
        Atom<Seq<Option<PixelExtent>>> asked = Atom(Seq<Option<PixelExtent>>());
        EffectContext context = At(30, print) with {
            Shot = new Shot(Rate, static number => (UInt128)number, (_, size) => {
                _ = asked.Swap(held => held.Add(size));
                return ((Picture)new Picture.Frame(), At(30, print) with { Extent = size.IfNone(print) });
            }),
        };

        Option<PixelExtent> coded = PixelExtent.Validated(856, 480).ThrowIfFail();
        Assert.Equal(Shown(At(30)).Key, Shown(context).Key);
        Assert.Equal([coded, coded], asked.Value);
    }

    // --- [TIMES]

    [Theory]
    [InlineData(23, -1)]
    [InlineData(24, 0)]
    [InlineData(36, 12)]
    public void AStreamCountsFromItsOpeningAndLeavesTheShotBeforeItAlone(int frame, int number)
        => Assert.Equal(number, Coded(At(frame), CodecStream.Default with { Opening = NodaTime.Duration.FromSeconds(1) }).Map(static coded => coded.Number).IfNone(-1));

    [Fact]
    public void AClipOfThirtyPicturesASecondDragsAShotOfTwentyFourAtItsOwnSpeed() {
        PictureSequence dancer = new(PixelExtent.Validated(640, 480).ThrowIfFail(), 30d, static _ => new Picture.Frame()) { Count = 90 };
        CodecStream torn = CodecStream.Datamosh with { Clip = new Clip("dancer.mov") { Clock = new EffectClock(NodaTime.Duration.Zero, Pace: 0.5f) } };

        (Picture vectors, motion_field field, float pace) = Shown(At(10) with { Clips = [("dancer.mov", dancer)] }, torn).Drag.ToFin(Errors.None).ThrowIfFail();

        Assert.Equal(dancer.Extent, Assert.IsType<Picture.Generated>(vectors).Extent);
        Assert.Equal(-1d / 30d, field.span, 1e-6d);
        Assert.Equal(-0.25d / 30d, field.moment, 1e-6d);
        Assert.Equal(0.5f, pace);
    }
}
