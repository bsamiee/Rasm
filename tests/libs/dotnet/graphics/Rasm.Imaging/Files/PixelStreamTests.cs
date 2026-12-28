using System.Drawing;
using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PixelStreamTests {
    private static readonly PixelContent s_light = new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(Gamut.StandardRgb));

    private static readonly Gen<(PixelExtent Full, PixelExtent Size, Rectangle Region)> s_reductions =
        from width in Gen.Int[1, 40]
        from height in Gen.Int[1, 40]
        from across in Gen.Int[1, width]
        from down in Gen.Int[1, height]
        from left in Gen.Int[0, across - 1]
        from top in Gen.Int[0, down - 1]
        from wide in Gen.Int[1, across - left]
        from tall in Gen.Int[1, down - top]
        select (PixelExtent.Validated(width, height).ThrowIfFail(), PixelExtent.Validated(across, down).ThrowIfFail(), new Rectangle(left, top, wide, tall));

    private static PixelFrame Frame(PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, PixelSamples.Fill(extent.Width, extent.Height,
            static at => new Vector4(at.X * at.X % 17, at.Y % 7, (at.X + 3 * at.Y) % 11, (at.X * 5 + at.Y) % 4 / 3f)));

    private static PixelStream Stream(PixelFrame frame)
        => PixelStream.Declared(frame.Extent, frame.Content) with { Read = region => IO.lift(frame.Cut(region)) };

    [Fact]
    public void EachPixelIsTheMeanOfTheAreaItCoversWhateverPartOfThePictureIsRead()
        => s_reductions.Sample(static reduction => {
            PixelFrame full = Frame(reduction.Full, s_light);
            PixelFrame read = Stream(full).Reduced(reduction.Size).ThrowIfFail().Read(reduction.Region).RunSafe().ThrowIfFail();
            Vector4[] expected = [.. from y in Enumerable.Range(reduction.Region.Y, reduction.Region.Height)
                                     from x in Enumerable.Range(reduction.Region.X, reduction.Region.Width)
                                     select Mean(full, reduction.Size, x, y)];

            Assert.Equal((reduction.Region, reduction.Size, s_light), (read.Window, read.Extent, read.Content));
            Expect.Close(expected, read.View.Span.ToArray().Cast<Vector4>().ToArray(), 1e-3f);
        });

    private static Vector4 Mean(PixelFrame full, PixelExtent size, int x, int y) {
        (double left, double right) = ((double)x * full.Extent.Width / size.Width, (x + 1d) * full.Extent.Width / size.Width);
        (double top, double bottom) = ((double)y * full.Extent.Height / size.Height, (y + 1d) * full.Extent.Height / size.Height);
        return Enumerable.Range(0, full.Extent.Height).SelectMany(row => Enumerable.Range(0, full.Extent.Width).Select(column =>
            full.View.Span[row, column] * (float)(double.Max(0d, double.Min(bottom, row + 1d) - double.Max(top, row)) * double.Max(0d, double.Min(right, column + 1d) - double.Max(left, column)))))
            .Aggregate(Vector4.Zero, static (sum, part) => sum + part) / (float)((right - left) * (bottom - top));
    }

    [Fact]
    public void ValuesThatNameSomethingAreNeverMixed()
        => s_reductions.Sample(static reduction => {
            PixelFrame ids = Frame(reduction.Full, new PixelContent.Values());
            PixelFrame read = Stream(ids).Reduced(reduction.Size, averaged: false).ThrowIfFail().Read(reduction.Region).RunSafe().ThrowIfFail();
            ImmutableHashSet<Vector4> held = [.. ids.View.Span.ToArray().Cast<Vector4>()];

            Assert.All(read.View.Span.ToArray().Cast<Vector4>(), value => Assert.Contains(value, held));
        });

    [Fact]
    public void AStreamIsNotEnlarged()
        => Expect.FailedReason(Stream(Frame(PixelExtent.Validated(4, 4).ThrowIfFail(), s_light)).Reduced(PixelExtent.Validated(5, 4).ThrowIfFail()), ImagingReason.Range);

    [Fact]
    public void APartHandsOverItsRowsAsTheWholePictureDoes()
        => s_reductions.Sample(static cut => {
            PixelFrame full = Frame(cut.Full, s_light);
            Rectangle band = new(0, cut.Region.Y, cut.Full.Width, cut.Region.Height);
            foreach (AlphaConvention alpha in new[] { AlphaConvention.Associated, AlphaConvention.Straight }) {
                Vector4[] whole = new Vector4[cut.Full.Width * cut.Full.Height];
                Vector4[] read = new Vector4[band.Width * band.Height];
                full.CopyTo(whole, alpha);
                full.Cut(band).Bind(part => part.Read(band.Top, band.Bottom, alpha, (top, rows) => rows.CopyTo(read.AsSpan((top - band.Top) * band.Width)), None)).ThrowIfFail();

                Assert.Equal(whole.Skip(band.Top * band.Width).Take(read.Length), read);
            }
        });

    [Fact]
    public void AWindowReadsAsAPictureOfItsOwn()
        => s_reductions.Sample(static cut => {
            PixelFrame full = Frame(cut.Full, s_light);
            Rectangle part = Rectangle.Intersect(cut.Region, new Rectangle(0, 0, 3, 3)) is { Width: > 0, Height: > 0 } held ? held with { X = 0, Y = 0 } : new Rectangle(0, 0, 1, 1);
            PixelStream window = (Stream(full) with { Window = cut.Region }).Rebased().ThrowIfFail();
            PixelFrame read = window.Read(part).RunSafe().ThrowIfFail();

            Assert.Equal((cut.Region.Width, cut.Region.Height), (window.Extent.Width, window.Extent.Height));
            Assert.Equal((part, window.Extent), (read.Window, read.Extent));
            Assert.Equal(full.View.Span[cut.Region.Y + part.Bottom - 1, cut.Region.X + part.Right - 1], read.View.Span[part.Height - 1, part.Width - 1]);
        });
}
