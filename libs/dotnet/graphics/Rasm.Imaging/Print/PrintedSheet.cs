using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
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
    [Description("Light the fluorescent inks give off, with the wavelength that excites them")] Emission,
    [Description("Printed sheet in the light it hangs in")] Proof,
}

[Description("Part of a sheet a picture shows, its middle in meters from the middle of the sheet")]
public sealed record SheetView(PixelExtent Extent, float TexelSize, Vector2 Center = default) {
    [Description("Width and height it shows in meters")]
    public Vector2 Size => Extent.Point(Vector2.One) * TexelSize;

    public Fin<SheetView> Part(Rectangle window)
        => PixelExtent.Validated(window.Width, window.Height).Map(size => new SheetView(size, TexelSize,
            Center + new Vector2(window.Left + window.Right - Extent.Width, window.Top + window.Bottom - Extent.Height) * (0.5f * TexelSize)));
}

[Description("What a sheet turns back and how it stands, which another lamp can light and another sheet can lie on")]
public sealed record SheetSurface(
    [property: Description("Linear color with coverage in alpha")] Picture Reflectance,
    [property: Description("Height in meters, slope across and down, and coverage. None for a flat picture")] Option<Picture> Relief) {
    [Description("A flat picture in linear light")]
    public static implicit operator SheetSurface(Picture flat) => new(flat, None);

    [Description("Light the face mirrors straight on, then its roughness")] public Option<Picture> Specular { get; init; }
    [Description("Light it passes from behind as far as it hangs free, then the share of metal in its face")] public Option<Picture> Transmission { get; init; }
    [Description("Light its fluorescent inks give off, which the color holds too, then the mean wavelength in micrometers that excites them. A renderer with lamps of its own takes it off the color and adds it by their light at that wavelength")]
    public Option<Picture> Emission { get; init; }
}

[Description("What a sheet lies on")]
public readonly union SheetGround(PrintedSheet, SheetSurface) {
    public SheetSurface Under(SheetView view)
        => this switch {
            PrintedSheet sheet => (sheet with { Window = view }).Surface,
            SheetSurface surface => surface,
        };
}

[Description("What is done with a printed sheet, or with any picture on paper")]
public closed record SheetCapture {
    [Description("Laid on a glass and read by its lamp, then printed by a drum where it holds a copier")]
    public sealed record Scanned(ScannedPicture Glass) : SheetCapture;

    [Description("Seen by a phone or a camera over the page, an open book included")]
    public sealed record Photographed(PagePhotograph Camera) : SheetCapture;

    [Description("The capture of any sheet, its size in meters. Each page of a run finds a place, slips and toner of its own on the same glass")]
    public Picture Of(SheetSurface sheet, PixelExtent pixels, Vector2 size, uint page = 0u) => new Picture.Generated(pixels, new Printing.Captured(sheet, size, this, page));
}

[Description("Numbers of one plate that vary over the picture in meters. The plate supplies each number left out")]
public sealed record PlateFields {
    [Description("Screen by object number, 0 for this plate's own, 1 for the first other screen. Read in steps")]
    public Option<Field> Choice { get; init; }

    [Description("Ink spent, from a full brush at 0 to dry at 1")]
    public Option<Field> Dryness { get; init; }

    [Description("Origin of the chosen screen in meters right and down from the middle of the sheet")]
    public Option<Field> Center { get; init; }

    [Description("Direction of the chosen screen in radians")]
    public Option<Field> Angle { get; init; }

    [Description("Mark outline by number, read in steps at its middle")]
    public Option<Field> Outline { get; init; }

    [Description("Width and height in pitches at the middle of each mark")]
    public Option<Field> Size { get; init; }

    [Description("Turn in radians from the rows at the middle of each mark")]
    public Option<Field> Turn { get; init; }
}

[Description("A picture in linear Rec.709 light printed on paper. It covers the whole printed size, given in meters")]
public sealed record PrintedSheet(Picture Picture, PixelExtent Pixels, Vector2 Size, PrintProof Print) {
    private static readonly PixelContent s_values = new PixelContent.Values();

    internal static PrintedSheet Of(Picture input, EffectContext context, float texel, PrintProof print) {
        Vector2 size = context.Extent.Point(Vector2.One) * texel;
        Vector2 origin = new(context.Origin.X, context.Origin.Y);
        return new(input.Converted(context.Encoding, ColorEncoding.LinearSrgb), context.Extent, size, print) {
            Middle = (origin - context.Canvas.Point(Vector2.One) / 2f) * texel + size / 2f,
        };
    }

    [Description("Numbers that vary, in plate order")]
    public Seq<PlateFields> Fields { get; init; }

    [Description("When the plate fields are read")]
    public NodaTime.Duration Time { get; init; }

    [Description("Middle of the picture in meters from the middle of the sheet")]
    public Vector2 Middle { get; init; }

    [Description("Part and scale of the sheet to draw, the picture at its own pixels where left out. Parts of one sheet join without a seam")]
    public Option<SheetView> Window { get; init; }

    public SheetView View => Window.IfNone(() => new SheetView(Pixels, Size.X / Pixels.Width, Middle));

    [Description("All of the sheet at the scale of the picture, with the margins around the print")]
    public Fin<SheetView> Whole {
        get {
            float texel = Size.X / Pixels.Width;
            return PixelExtent.Validated(Across(Print.Sheet.Paper.SizeWidth), Across(Print.Sheet.Paper.SizeHeight)).Map(extent => new SheetView(extent, texel));

            int Across(UnitsNet.Length side) => int.CreateSaturating(double.Round(side.Meters.ToDouble() / texel, MidpointRounding.ToEven));
        }
    }

    [Description("Sheets of the run printed before this one. Each has fibers, register and faults of the press of its own, and finds the plates worn by the ones before")]
    public uint Impression { get; init; }

    [Description("Finished copy over the whole printed size, whose dark lies on the sheet as the toner of the first plate. No plate prints")]
    public Option<Picture> Toner { get; init; }

    [Description("Pictures of four channels each for the plates that print artwork, all of one size")]
    public Seq<Picture> Artwork { get; init; }

    [Description("Picture whose dark parts print first in every cell, in place of the drawn mark")]
    public Option<Picture> ScreenPicture { get; init; }

    [Description("Shifts the rows of a screen follow, meters across in red and down in green")]
    public Option<Picture> Bends { get; init; }

    [Description("Heights of the bare stock in meters over the drawn part")]
    public Option<Picture> Relief { get; init; }

    [Description("Sheet a material forms, which the press prints on in place of the color, grade and flecks of the stock: its base color and the light within it, as the material bakes both for a sheet laid flat, over the drawn part. Its heights go in Relief")]
    public Option<(Picture Face, Picture Within)> Formed { get; init; }

    [Description("What the sheet lies on, a pile of its own stock where left out")]
    public Option<SheetGround> Ground { get; init; }

    [Description("Print on the other side, as it is seen with the sheet turned over. Its inks hold back the light the sheet lets through")]
    public Option<PrintedSheet> Back { get; init; }

    // --- [FORM]

    [Description("Strokes drawn along the form, which lead the rows of plates that follow one. The picture leads where nothing else does")]
    public Seq<LiquifyStroke> Strokes { get; init; }

    [Description("Positions of the surface the picture shows, whose bends lead where no stroke does")]
    public Option<Picture> Positions { get; init; }

    [Description("Normal map that leads where neither strokes nor positions say anything")]
    public Option<Picture> Normals { get; init; }

    [Description("Near side of every outline in red and its far side in green, both on a drawn line. No row passes")]
    public Option<Picture> Outlines { get; init; }

    [Description("Vectors that carry the rows of the frame before as far as the slack of the print lets them, how they read, and the seconds since that frame. Without them every frame is laid anew")]
    public Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion { get; init; }

    [Description("Rows of each field the screens follow, then their waves, over the whole picture. Parts of one sheet and sheets of one run share them")]
    public Seq<(int Field, Picture Laid)> Rows {
        get {
            PrintedSheet still = this with { Window = None, Impression = 0u, Relief = None, Formed = None, Ground = None, Back = None };
            return Print.Fields.Map(field => (field, (Picture)new Picture.Generated(Pixels, new Printing.Rows(still, field)))).Strict();
        }
    }

    // --- [PICTURES]

    [Description("The same sheet with its folds and stains, before any ink")]
    public PrintedSheet Blank() => this with { Toner = new Picture.Pattern(Pixels, 1f) };

    public Picture At(PrintStage stage) => new Picture.Generated(Drawn(stage), new Printing.Stage(this, stage));

    public Picture Proof => At(PrintStage.Proof);

    public SheetSurface Surface
        => new(Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1)) {
            Specular = Plane(PrintStage.Surface, 2), Transmission = Plane(PrintStage.Surface, 3),
            Emission = Print.Plates.Exists(static plate => plate.Ink.Fluorescence.Efficiency > 0f) ? Some(At(PrintStage.Emission)) : None,
        };

    [Description("Bare sheet with its folds and wear, before any plate")]
    public (Picture Relief, Picture Place, Picture Stains) Stock => (Plane(PrintStage.Stock, 0), Plane(PrintStage.Stock, 1), Plane(PrintStage.Stock, 2));

    public Picture Captured(SheetCapture capture) => capture.Of(Surface, View.Extent, View.Size, Impression);

    [Description("Light the inks pass once, over the part of the sheet that lies behind a view of its other side")]
    public Picture Behind(SheetView view)
        => (this with {
            Window = view with { Center = view.Center with { X = -view.Center.X } },
            Print = Print with { Sheet = WholeSheet.Flat.Sized(Print.Sheet.Paper.SizeWidth, Print.Sheet.Paper.SizeHeight) },
        }).At(PrintStage.Passed);

    private Picture Plane(PrintStage stage, int index) => new Picture.Generated(Drawn(stage), new TableSlice(At(stage), index));

    private PixelExtent Drawn(PrintStage stage) => stage is PrintStage.Separations ? Pixels : View.Extent;

    [Description("Margin the print needs around a window. A copier reads the entire picture first")]
    internal Option<EffectReach> Reach(EffectContext context)
        => Toner.IsSome ? None : context.Reach(new Printing.Stage(this, PrintStage.Proof));

    // --- [PLATES]

    [Description("Gray plates before any screen, trapped, grown and curved, without a fault of the press")]
    public Seq<(string Name, Picture Tones)> Separations
        => Print.Named().Map((plate, index) => {
            (int plane, int lane) = int.DivRem(index, 4);
            Picture planes = Plane(PrintStage.Separations, plane);
            ChannelSource source = ChannelSource.Get(lane);
            return (plate.Name, new Picture.Positional(planes, new PositionalOperation.Channels(planes, source, source, source, source)).Opaque);
        }).Strict();

    [Description("Plates in the setter's dots with its marks, each drawn as its file is written. The setter cuts to the sheet where it states no trim, and a label picture for each plate goes above the sheet")]
    public Fin<Seq<InkPlate>> Exposed(PlateSetter setter, IRenderer renderer, params Seq<Picture> labels) {
        Seq<string> names = Print.Named().Map(static plate => plate.Name).Strict();
        PaperSheet paper = Print.Sheet.Paper;
        PlateSetter cut = setter.TrimWidth > UnitsNet.Length.Zero && setter.TrimHeight > UnitsNet.Length.Zero ? setter : setter with { TrimWidth = paper.SizeWidth, TrimHeight = paper.SizeHeight };
        return from stated in Domain.Admitted(cut)
               from named in Fault.Unless(names.Distinct().Count == names.Count, ImagingReason.Repeated, names)
               from labeled in Fault.Unless(labels.IsEmpty || labels.Count == names.Count, ImagingReason.Range, labels.Count)
               let dots = PlateTypes.imaging_plate_setter_extent(new imaging_plate_setter {
                   resolution = stated.Resolution, trim = new Vector2((float)stated.TrimWidth.Meters, (float)stated.TrimHeight.Meters), margin = (float)stated.Margin.Meters,
               })
               from extent in PixelExtent.Validated(int.CreateSaturating(dots.columns), int.CreateSaturating(dots.rows))
               from fits in Fault.Unless((extent.Width + 7L) / 8L <= renderer.Largest.Width && names.Count <= renderer.Largest.Height, ImagingReason.Oversize, extent)
               select PixelReader.Together(extent, new Rectangle(Point.Empty, new Size(extent.Width, extent.Height)), names.Map(static _ => s_values), region => Dots(region, extent, stated, renderer, labels))
                   .Zip(names, static (coverage, name) => new InkPlate(name, coverage)).Strict();
    }

    private IO<Seq<PixelFrame>> Dots(Rectangle region, PixelExtent plate, PlateSetter setter, IRenderer renderer, Seq<Picture> labels) {
        int count = Print.Plates.Count;
        int first = region.X / 8;
        int bytes = (plate.Width + 7) / 8 - first;
        int rows = renderer.Largest.Height / count;
        return from size in IO.lift(PixelExtent.Validated(region.Width, region.Height))
               from strips in toSeq(Enumerable.Sequence(region.Top, region.Bottom - 1, rows)).MapM(top =>
                   from strip in IO.lift(PixelExtent.Validated(bytes, count * int.Min(rows, region.Bottom - top)))
                   from exposed in renderer.Rendered(new Picture.Generated(strip, new Printing.Bits(this, setter, new Point(8 * first, top), labels)), strip)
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
            dots[i] = new Vector4(new Vector3(((int)float.Round(packed[at].X * byte.MaxValue, MidpointRounding.ToEven) >> (7 - bit)) & 1), 1f);
        }
    }
}

public sealed record TableSlice(Picture Table, int Index) : PictureGenerator;
