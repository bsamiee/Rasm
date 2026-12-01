using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Xunit;

namespace Rasm.Imaging.Tests.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct TwoWordName(float Amount, int Count);

public readonly record struct Other(float Amount, int Count);

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PassesTests {

    // --- [EDGES]

    private static readonly PixelPass First = new PixelPass.Guide(GuideRole.Depth);
    private static readonly PixelPass Second = new PixelPass.Guide(GuideRole.Normal);
    private static readonly PixelPass Third = new PixelPass.Guide(GuideRole.Albedo);

    private static void Reads(PixelPass pass, params ReadOnlySpan<PixelPass> expected) {
        PixelPass[] read = [.. pass.Inputs];
        Assert.Equal(expected.Length, read.Length);
        for (int at = 0; at < read.Length; at++)
            Assert.Same(expected[at], read[at]);
    }

    [Fact]
    public void SourcesReadNoPass() {
        Reads(new PixelPass.Frame());
        Reads(First);
        Reads(new PixelPass.Image(new ImageSource.File("plate.exr", None)));
        Reads(new PixelPass.Data(new ImageSource.File("motion.exr", Some("velocity"))));
    }

    [Fact]
    public void PointReadsItsInput() => Reads(new PixelPass.Point(First, new ColorTransform.NegativeDesaturation()), First);

    [Fact]
    public void PositionalReadsItsInputBeforeThePassesOfItsOperation() {
        Reads(new PixelPass.Positional(First, new PositionalOperation.Reciprocal()), First);
        Reads(new PixelPass.Positional(First, new PositionalOperation.Matte(Second)), First, Second);
        Reads(new PixelPass.Positional(First, new PositionalOperation.Sharpen(Second, Third, 0.5f, 2f)), First, Second, Third);
        Reads(new PixelPass.Positional(First, new PositionalOperation.Channels(Second, ChannelSource.SourceRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputAlpha)), First, Second);
    }

    [Fact]
    public void PassReadTwiceByOneOperationIsTwoEdges() =>
        Reads(new PixelPass.Positional(First, new PositionalOperation.Sharpen(First, Second, 0.5f, 2f)), First, First, Second);

    [Fact]
    public void ConvolvedReadsItsInputBeforeItsSpread() => Reads(new PixelPass.Convolved(First, Second, WrapMode.Clamp), First, Second);

    [Fact]
    public void FilterWithoutASecondPassReadsItsInputAlone() => Reads(new PixelPass.Filtered(First, new ImageFilter.Gaussian(1.5, WrapMode.Mirror)), First);

    [Fact]
    public void CompositedReadsBackdropThenLayerThenTheMatteOfEachMask() {
        Mask keyed = new(MaskOperation.Multiply, new MaskKey.Alpha(), Some(Third), Inverted: false);
        Reads(BlendingMode.Multiply.Composite(First, Second, 0.5f, []), First, Second);
        Reads(BlendingMode.Multiply.Composite(First, Second, 0.5f, [keyed with { Matte = None }, keyed]), First, Second, Third);
    }

    [Fact]
    public void MeasuredReadsTheReferenceOfAComparisonAlone() {
        Reads(new PixelPass.Measured(First, new Measurement.Clipping(new LevelRange(0.25f, 0.75f))), First);
        Reads(new PixelPass.Measured(First, new Measurement.Comparison(Second)), First, Second);
    }

    [Fact]
    public void DenoisedReadsColorThenAlbedoThenNormal() {
        Reads(new PixelPass.Denoised(First, None, new DenoiseFilter.Beauty(), DenoiseQuality.High), First);
        Reads(new PixelPass.Denoised(First, Some(new DenoiseGuides(Second, None, Clean: false)), new DenoiseFilter.Beauty(), DenoiseQuality.High), First, Second);
        Reads(new PixelPass.Denoised(First, Some(new DenoiseGuides(Second, Some(Third), Clean: false)), new DenoiseFilter.Beauty(), DenoiseQuality.High), First, Second, Third);
    }

    // --- [KERNELS]

    [Fact]
    public void KernelNamesItsEntryAfterItsParametersInSnakeCase() => Assert.Equal("two_word_name", new PixelKernel<TwoWordName>(default).Entry);

    [Fact]
    public void KernelReadsItsArgumentsInOrder() =>
        Reads(new PixelPass.Kernel(new PixelKernel<TwoWordName>(default), [Second, First], PixelExtent.Validated(4, 3).ThrowIfFail()), Second, First);

    [Fact]
    public void KernelParametersAreTheBytesOfTheirFieldsInDeclarationOrder() {
        byte[] bytes = new PixelKernel<TwoWordName>(new TwoWordName(1.5f, 7)).Parameters.ToArray();
        Assert.Equal((8, 1.5f, 7), (bytes.Length, BitConverter.ToSingle(bytes, 0), BitConverter.ToInt32(bytes, 4)));
    }

    [Fact]
    public void KernelsAreEqualByTypeAndParameters() {
        PixelKernel kernel = new PixelKernel<TwoWordName>(new TwoWordName(1.5f, 7));
        Assert.Equal(kernel, new PixelKernel<TwoWordName>(new TwoWordName(1.5f, 7)));
        Assert.NotEqual(kernel, new PixelKernel<TwoWordName>(new TwoWordName(1.5f, 8)));
        Assert.NotEqual(kernel, new PixelKernel<Other>(new Other(1.5f, 7)));
    }

    // --- [ALPHA]

    [Fact]
    public void RecoloredTakesColorFromItsArgumentAndAlphaFromThePass() {
        PixelPass.Positional premultiplied = Assert.IsType<PixelPass.Positional>(First.Recolored(Second));
        PixelPass.Positional exchanged = Assert.IsType<PixelPass.Positional>(premultiplied.Input);
        PositionalOperation.Channels channels = Assert.IsType<PositionalOperation.Channels>(exchanged.Operation);
        Assert.IsType<PositionalOperation.Premultiply>(premultiplied.Operation);
        Assert.Same(Second, exchanged.Input);
        Assert.Same(First, channels.Source);
        Assert.Equal((ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha), (channels.Red, channels.Green, channels.Blue, channels.Alpha));
    }
}
