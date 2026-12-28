using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Files;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Fixed marks a print head sets one by one")]
public sealed record Rasterizing(Print_raster Marks, Plate_diffusion Diffusion);

public enum PrintStage { Separations, Plates, Impressions, Relief, Surface, Proof }

public sealed record PrintedSheet(Picture Picture, PrintProcess Process, Paper_sheet Paper, PixelExtent Extent, float TexelSize) {
    private static readonly PixelContent s_values = new PixelContent.Values();

    [Description("Size of the whole sheet in pixels and the place in it where the drawn window starts")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }

    [Description("Part of the sheet the picture, its artwork and its bends cover, in meters from the middle of the sheet. The drawn window where left out")]
    public Option<(Vector2 Middle, Vector2 Size)> Area { get; init; }

    [Description("Pictures of four channels each for the plates that print artwork, all of one size")]
    public Seq<Picture> Artwork { get; init; }

    public int Rounds { get; init; } = 6;
    public Option<Rasterizing> Raster { get; init; }
    public Option<Picture> Bends { get; init; }
    public Option<Picture> ScreenPicture { get; init; }
    public Option<Picture> Relief { get; init; }
    public Seq<Photocopier> Copies { get; init; }
    public Option<Scanned_sheet> Scan { get; init; }
    public Viewing_lamp Lamp { get; init; }

    // --- [PLACES]

    public Vector2 Center => Window.Map(held => new Vector2(held.Origin.X, held.Origin.Y) + (Across(Extent) - Across(held.Extent)) / 2f).IfNone(Vector2.Zero) * TexelSize;

    public (Vector2 Middle, Vector2 Size) Covered => Area.IfNone(() => (Center, Across(Extent) * TexelSize));

    private PixelExtent Toned
        => Area.Map(held => Vector2.Max(Vector2.Round(held.Size / TexelSize), Vector2.One))
            .Map(static size => PixelExtent.Validated(int.CreateSaturating(size.X), int.CreateSaturating(size.Y)).ThrowIfFail()).IfNone(Extent);

    private static Vector2 Across(PixelExtent extent) => new(extent.Width, extent.Height);

    // --- [PICTURES]

    public Picture At(PrintStage stage) => new Picture.Generated(Drawn(stage), new Printing.Stage(this, stage));

    public Picture Proof => At(PrintStage.Proof);

    public Picture Form => new Picture.Generated(Extent, new Printing.SheetRelief(this));

    public (Picture Reflectance, Picture Relief, Picture Transmission) Surface => (Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1), Plane(PrintStage.Surface, 2));

    internal Picture Solved => new Picture.Generated(Toned, new Printing.Tones(this));

    internal Picture Original => Copies.Fold(Picture, (held, copier) => new Picture.Generated(Toned, new Printing.Copied(held, copier)));

    private Picture Plane(PrintStage stage, int index) => new Picture.Generated(Drawn(stage), new ProceduralField.Slice(At(stage), index));

    private PixelExtent Drawn(PrintStage stage) => stage is PrintStage.Separations ? Toned : Extent;

    // --- [PLATES]

    [Description("Gray plates before any screen, trapped, grown and curved, without a fault of the press")]
    public Seq<(PrintPlate Plate, Picture Tones)> Separations
        => Process.Plates.Map((plate, index) => {
            (int plane, int lane) = int.DivRem(index, 4);
            Picture planes = Plane(PrintStage.Separations, plane);
            ChannelSource source = ChannelSource.Get(lane);
            return (plate, new Picture.Positional(planes, new PositionalOperation.Channels(planes, source, source, source, source)).Opaque);
        }).Strict();

    [Description("Plates in the setter's dots with its marks, each drawn as its file is written. A label picture for each plate goes above the sheet")]
    public Fin<Seq<InkPlate>> Exposed(Plate_setter setter, IRenderer renderer, params Seq<Picture> labels) {
        int count = Process.Plates.Count;
        Plate_extent dots = PlateTypes.plate_extent(setter);
        return from valid in Process.Valid
               from stated in Fault.Unless(setter.resolution is > 0f and < float.PositiveInfinity && (labels.IsEmpty || labels.Count == count), ImagingReason.Range, (setter.resolution, labels.Count))
               from extent in PixelExtent.Validated(int.CreateSaturating(dots.columns), int.CreateSaturating(dots.rows))
               from fits in Fault.Unless((extent.Width + 7L) / 8L <= renderer.Largest.Width && count <= renderer.Largest.Height, ImagingReason.Oversize, extent)
               select PixelStream.Together(extent, new Rectangle(Point.Empty, new Size(extent.Width, extent.Height)), Process.Plates.Map(static _ => s_values),
                       region => Dots(region, extent, setter, renderer, labels))
                   .Zip(Process.Plates, static (coverage, plate) => new InkPlate(plate.Name, coverage)).Strict();
    }

    private IO<Seq<PixelFrame>> Dots(Rectangle region, PixelExtent plate, Plate_setter setter, IRenderer renderer, Seq<Picture> labels) {
        int count = Process.Plates.Count;
        int first = region.X / 8;
        int bytes = (region.Right + 7) / 8 - first;
        int rows = renderer.Largest.Height / count;
        return from size in IO.lift(PixelExtent.Validated(region.Width, region.Height))
               from strips in toSeq(Enumerable.Sequence(region.Top, region.Bottom - 1, rows)).MapM(top =>
                   from strip in IO.lift(PixelExtent.Validated(bytes, count * int.Min(rows, region.Bottom - top)))
                   from exposed in renderer.Rendered(new Picture.Generated(strip, new Printing.Bits(this, setter with { first_column = 8u * (uint)first, first_row = (uint)top }, labels)), strip)
                   select exposed)
               from plates in toSeq(Range(0, count)).MapM(index => PixelFrame.Filled(region.Location, size, plate, s_values, dots => IO.lift(() => ignore(
                   Parallel.For(0, region.Height, y => {
                       ReadOnlyMemory2D<Vector4> strip = strips[y / rows].View;
                       Unpacked(strip.Span.GetRowSpan(index * (strip.Height / count) + y % rows), region.X - 8 * first, dots.Span.GetRowSpan(y));
                   })))))
               select plates;
    }

    private static void Unpacked(ReadOnlySpan<Vector4> packed, int first, Span<Vector4> dots) {
        for (int i = 0; i < dots.Length; i++) {
            (int at, int bit) = int.DivRem(first + i, 8);
            dots[i] = new Vector4(new Vector3(((int)float.Round(packed[at].X * byte.MaxValue) >> (7 - bit)) & 1), 1f);
        }
    }
}
