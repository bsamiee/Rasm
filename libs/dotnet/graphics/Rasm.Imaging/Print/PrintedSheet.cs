using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
using Rasm.Traversals;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PrintStage {
    [Description("Gray plates before any screen, trapped, grown and curved, four to a plane")] Separations,
    [Description("Screened plates before the press, as the distance in pixels to the edge of a mark, below 0 where they print")] Plates,
    [Description("Share of each pixel under each ink, then the mean film")] Impressions,
    [Description("Height of the ink over the bare sheet in meters")] Relief,
    [Description("Bare sheet without a plate: height and slope, place on the flat sheet, stains")] Stock,
    [Description("Light the inks pass once, without their sheet")] Passed,
    [Description("Printed sheet without a lamp: reflectance, relief, specular with roughness, transmission")] Surface,
    [Description("Printed sheet in the light it hangs in")] Proof,
}

[Description("Part of a sheet a picture shows, its middle in meters from the middle of the sheet")]
public sealed record SheetView(PixelExtent Extent, float TexelSize, Vector2 Center = default) {
    internal Vector2 Size => Extent.Point(Vector2.One) * TexelSize;

    public Fin<SheetView> Part(Rectangle window)
        => PixelExtent.Validated(window.Width, window.Height).Map(size => new SheetView(size, TexelSize,
            Center + new Vector2(window.Left + window.Right - Extent.Width, window.Top + window.Bottom - Extent.Height) * (0.5f * TexelSize)));
}

[Description("What a sheet turns back and how it stands, which another lamp can light and another sheet can lie on")]
public sealed record SheetSurface(
    [property: Description("Linear color with coverage in alpha")] Picture Reflectance,
    [property: Description("Height in meters, slope across and down, and coverage")] Picture Relief) {
    [Description("Light the face mirrors straight on, then its roughness")] public Option<Picture> Specular { get; init; }
    [Description("Light it passes from behind, then the share of metal in its face")] public Option<Picture> Transmission { get; init; }
}

[Description("What a sheet lies on")]
public readonly union SheetGround(PrintedSheet, SheetSurface) {
    public SheetSurface Under(SheetView view)
        => this switch {
            PrintedSheet sheet => (sheet with { Window = view }).Surface,
            SheetSurface surface => surface,
        };
}

[Description("Fixed marks a print head sets one by one")]
public sealed record Rasterizing(Print_raster Marks, Plate_diffusion Diffusion);

[Description("A picture printed on paper. The picture covers the whole printed size, given in meters")]
public sealed record PrintedSheet(Picture Picture, PixelExtent Pixels, Vector2 Size, PrintProcess Process, PaperSheet Paper) {
    private static readonly PixelContent s_values = new PixelContent.Values();

    internal static PrintedSheet Of(Picture input, EffectContext context, float texel, PrintProcess process, PaperSheet paper) {
        Vector2 size = context.Extent.Point(Vector2.One) * texel;
        Vector2 origin = context.Window.Map(static held => new Vector2(held.Origin.X, held.Origin.Y)).IfNone(Vector2.Zero);
        return new(input.Converted(context.Encoding, ColorEncoding.LinearSrgb), context.Extent, size, process, paper) {
            Middle = (origin - context.Canvas.Point(Vector2.One) / 2f) * texel + size / 2f,
        };
    }

    [Description("Middle of the picture in meters from the middle of the sheet")]
    public Vector2 Middle { get; init; }

    [Description("Part and scale of the sheet to draw, the picture at its own pixels where left out. Parts of one sheet join without a seam")]
    public Option<SheetView> Window { get; init; }

    public SheetView View => Window.IfNone(() => new SheetView(Pixels, Size.X / Pixels.Width, Middle));

    [Description("Pictures of four channels each for the plates that print artwork, all of one size")]
    public Seq<Picture> Artwork { get; init; }

    [Description("Print head that sets fixed marks in place of the plates' screens")]
    public Option<Rasterizing> Raster { get; init; }

    [Description("Picture whose dark parts print first in every cell, in place of the drawn mark")]
    public Option<Picture> ScreenPicture { get; init; }

    [Description("Shifts the rows of a screen follow, meters across in red and down in green")]
    public Option<Picture> Bends { get; init; }

    [Description("Heights of the bare stock in meters over the drawn part")]
    public Option<Picture> Relief { get; init; }

    [Description("What the sheet lies on, a pile of its own stock where left out")]
    public Option<SheetGround> Ground { get; init; }

    [Description("Print on the other side, as it is seen with the sheet turned over. Its inks hold back the light the sheet lets through")]
    public Option<PrintedSheet> Back { get; init; }

    public Viewing_lamp Lamp { get; init; }

    // --- [FORM]

    [Description("Strokes drawn along the form, which lead the rows of plates that follow one. The picture leads where nothing else does")]
    public Seq<BrushStroke> Strokes { get; init; }

    [Description("Positions of the surface the picture shows, whose bends lead where no stroke does")]
    public Option<Picture> Positions { get; init; }

    [Description("Normal map that leads where neither strokes nor positions say anything")]
    public Option<Picture> Normals { get; init; }

    [Description("Near side of every outline in red and its far side in green, both on a drawn line. No row passes")]
    public Option<Picture> Outlines { get; init; }

    [Description("Vectors that carry the rows of the frame before, how they read, and the seconds since that frame. Without them every frame is laid anew")]
    public Option<(Picture Vectors, motion_field Field, float Seconds)> Motion { get; init; }

    [Description("Share of its distance a row can stray as it moves with the picture before it is laid again")]
    [Range(0f, 1f), Usual(0.3d, 0.6d)] public float Slack { get; init; } = 0.5f;

    // --- [PICTURES]

    public Picture At(PrintStage stage) => new Picture.Generated(Drawn(stage), new Printing.Stage(this, stage));

    public Picture Proof => At(PrintStage.Proof);

    public SheetSurface Surface
        => new(Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1)) { Specular = Plane(PrintStage.Surface, 2), Transmission = Plane(PrintStage.Surface, 3) };

    [Description("Bare sheet with its folds and wear, before any plate")]
    public (Picture Relief, Picture Place, Picture Stains) Stock => (Plane(PrintStage.Stock, 0), Plane(PrintStage.Stock, 1), Plane(PrintStage.Stock, 2));

    public Picture Captured(SheetCapture capture) => capture.Of(Plane(PrintStage.Surface, 0), View.Extent, View.Size, Plane(PrintStage.Surface, 1));

    [Description("Light the inks pass once, over the part of the sheet that lies behind a view of its other side")]
    public Picture Behind(SheetView view)
        => (this with { Window = view with { Center = view.Center with { X = -view.Center.X } }, Paper = PaperSheet.Flat.Sized(Paper.Settings.size) }).At(PrintStage.Passed);

    private Picture Plane(PrintStage stage, int index) => new Picture.Generated(Drawn(stage), new ProceduralField.Slice(At(stage), index));

    private PixelExtent Drawn(PrintStage stage) => stage is PrintStage.Separations ? Pixels : View.Extent;

    [Description("How far a picture of one part has to go past it, none where the whole picture or sheet decides")]
    internal Option<EffectReach> Reach
        => Process.FollowsForm || Raster.IsSome || !Paper.Level
            ? None
            : new EffectReach(int.CreateSaturating(float.Ceiling(Process.Reach(Middle.Length() + 0.5f * Size.Length()) / View.TexelSize)) + 4);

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
        int bytes = (plate.Width + 7) / 8 - first;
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
