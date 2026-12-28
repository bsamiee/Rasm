using System.Numerics;
using System.Text.Json;
using MaterialStudio.Library;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.Storage.Files;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FindingTests {
    private static readonly FilePath s_file = FilePath.From("/photos/isfahan.jpg").ThrowIfFail();

    [Fact]
    public void AWallMarkedOnAPhotoTakenAtAnAngleIsAsWideAsTheLengthOnItSays() {
        PixelExtent photo = PixelExtent.Validated(4000, 3000).ThrowIfFail();
        PhotoRegion marked = new PhotoRegion(s_file) with {
            Corners = [Seen(-2d, -1.5d), Seen(2d, -1.5d), Seen(2d, 1.5d), Seen(-2d, 1.5d)],
            Known = Some(new KnownLine(new UnitLine(Seen(-1.5d, 0.2d), Seen(0.5d, 0.2d))) { Length = Some(UnitsNet.Length.FromMeters(2d)) }),
        };

        PictureRegion wall = marked.Within(photo).ThrowIfFail();

        Assert.Equal(4d, wall.Width.Map(static width => (double)width.Meters).IfNone(double.NaN), 0.02);
        Assert.Equal(4d / 3d, wall.Proportion, 0.01);

        static UnitPoint Seen(double across, double down) {
            (double turned, double facing) = double.SinCos(double.Pi / 6d);
            (double raised, double level) = double.SinCos(double.Pi / 15d);
            double away = across * turned;
            double depth = 8d + down * raised + away * level;
            return UnitPoint.Clamped(new Vector2(
                (float)(0.5 + 3000d * across * facing / depth / 4000d), (float)(0.5 + 3000d * (down * level - away * raised) / depth / 3000d)));
        }
    }

    [Fact]
    public void EveryColorLeftOutOfAPhotoStaysOut() {
        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();
        using SKImage pixel = SKImage.Create(new SKImageInfo(1, 1));
        using Rasm.Skia.Media.ImageSource picture = new Rasm.Skia.Media.ImageSource.Still(pixel);
        Photo photo = new(s_file, new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Srgb), static block => {
            Span<Vector4> pixels = System.Runtime.InteropServices.MemoryMarshal.Cast<float, Vector4>(block);
            foreach ((int index, Vector4 _) in pixels.ToArray().Index())
                pixels[index] = (index % 64) switch { < 32 => new(0.6f, 0.2f, 0.15f, 1f), < 48 => new(0.7f, 0.7f, 0.7f, 1f), _ => new(0.1f, 0.2f, 0.7f, 1f) };
        }), picture);
        PhotoRegion whole = new(s_file);
        Seq<PaletteColor> seen = photo.Look(whole).ThrowIfFail().Palette.Colors;
        Assert.Equal(3, seen.Count);

        Seq<PaletteColor> brick = photo.Look(whole with { LeftOut = seen.Tail.Strict() }).ThrowIfFail().Palette.Colors;

        PaletteColor red = Assert.Single(brick);
        Assert.Equal(seen[0].Oklab, red.Oklab);
        Assert.Equal(1f, red.Share, 1e-6f);
    }

    [Fact]
    public void ASavedPlaceInTheGalleryReadsBackAsItWasLeft() {
        PaletteColor mortar = Palette.Of(new Unicolour(ColourSpace.Rgb, 0.7, 0.7, 0.68)).Colors[0];
        GalleryPosition left = new() {
            Query = new MaterialQuery {
                Photo = Some(new PhotoRegion(s_file) {
                    Corners = [UnitPoint.Start, UnitPoint.Top, UnitPoint.Center, UnitPoint.Leading],
                    Known = Some(new KnownLine(new UnitLine(UnitPoint.Start, UnitPoint.Center)) { Length = Some(UnitsNet.Length.FromMillimeters(215d)) }),
                    LeftOut = [mortar],
                }),
                Colors = Some(Palette.Of(new Unicolour(ColourSpace.Rgb, 0.6, 0.2, 0.15))),
                Likeness = new() { Texture = 0.5f, Upright = true },
            },
            Width = UnitsNet.Length.FromMeters(3d),
            SelectionOnly = true,
            Tile = Some(new Key.Named("limewashed_render").Under(new Key.Named("material_plaster"))),
        };

        string saved = JsonSerializer.Serialize(left, DictionaryCodec.Options);

        Assert.Equal(left, JsonSerializer.Deserialize<GalleryPosition>(saved, DictionaryCodec.Options));
    }
}
