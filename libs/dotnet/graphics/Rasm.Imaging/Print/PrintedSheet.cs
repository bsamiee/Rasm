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
    Separations,
    Plates,
    Impressions,
    Relief,
    Stock,
    Passed,
    Surface,
    Emission,
    Proof,
}

public sealed record SheetView(PixelExtent Extent, float TexelSize, Vector2 Center = default) {
    public Vector2 Size => Extent.Point(Vector2.One) * TexelSize;

    public Fin<SheetView> Part(Rectangle window)
        => PixelExtent.Validated(window.Width, window.Height).Map(size => new SheetView(size, TexelSize,
            Center + new Vector2(window.Left + window.Right - Extent.Width, window.Top + window.Bottom - Extent.Height) * (0.5f * TexelSize)));
}

public sealed record SheetSurface(
    Picture Reflectance,
    Option<Picture> Relief) {
    public static implicit operator SheetSurface(Picture flat) => new(flat, None);

    public Option<Picture> Specular { get; init; }
    public Option<Picture> Transmission { get; init; }
    public Option<Picture> Emission { get; init; }
}

public readonly union SheetGround(PrintedSheet, SheetSurface) {
    public SheetSurface Under(SheetView view)
        => this switch {
            PrintedSheet sheet => (sheet with { Window = view }).Surface,
            SheetSurface surface => surface,
        };
}

public closed record SheetCapture {
    public sealed record Scanned(ScannedPicture Glass) : SheetCapture;

    public sealed record Photographed(PagePhotograph Camera) : SheetCapture;

    public Picture Of(SheetSurface sheet, PixelExtent pixels, Vector2 size, uint page = 0u) => new Picture.Generated(pixels, new Printing.Captured(sheet, size, this, page));
}

public sealed record PlateFields {
    public Option<Field> Choice { get; init; }

    public Option<Field> Dryness { get; init; }

    public Option<Field> Center { get; init; }

    public Option<Field> Angle { get; init; }

    public Option<Field> Outline { get; init; }

    public Option<Field> Size { get; init; }

    public Option<Field> Turn { get; init; }
}

public sealed record PrintedSheet(Picture Picture, PixelExtent Pixels, Vector2 Size, PrintProof Print) {
    private static readonly PixelContent s_values = new PixelContent.Values();

    internal static PrintedSheet Of(Picture input, EffectContext context, float texel, PrintProof print) {
        Vector2 size = context.Extent.Point(Vector2.One) * texel;
        Vector2 origin = new(context.Origin.X, context.Origin.Y);
        return new(input.Converted(context.Encoding, ColorEncoding.LinearSrgb), context.Extent, size, print) {
            Middle = (origin - context.Canvas.Point(Vector2.One) / 2f) * texel + size / 2f,
        };
    }

    public Seq<PlateFields> Fields { get; init; }

    public NodaTime.Duration Time { get; init; }

    public Vector2 Middle { get; init; }

    public Option<SheetView> Window { get; init; }

    public SheetView View => Window.IfNone(() => new SheetView(Pixels, Size.X / Pixels.Width, Middle));

    public Fin<SheetView> Whole {
        get {
            float texel = Size.X / Pixels.Width;
            return PixelExtent.Validated(Across(Print.Sheet.Paper.SizeWidth), Across(Print.Sheet.Paper.SizeHeight)).Map(extent => new SheetView(extent, texel));

            int Across(UnitsNet.Length side) => int.CreateSaturating(double.Round(side.Meters.ToDouble() / texel, MidpointRounding.ToEven));
        }
    }

    public uint Impression { get; init; }

    public Option<Picture> Toner { get; init; }

    public Seq<Picture> Artwork { get; init; }

    public Option<Picture> ScreenPicture { get; init; }

    public Option<Picture> Bends { get; init; }

    public Option<Picture> Relief { get; init; }

    public Option<(Picture Face, Picture Within)> Formed { get; init; }

    public Option<SheetGround> Ground { get; init; }

    public Option<PrintedSheet> Back { get; init; }

    // --- [FORM]

    public Seq<LiquifyStroke> Strokes { get; init; }

    public Option<Picture> Positions { get; init; }

    public Option<Picture> Normals { get; init; }

    public Option<Picture> Outlines { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion { get; init; }

    public Seq<(int Field, Picture Laid)> Rows {
        get {
            PrintedSheet still = this with { Window = None, Impression = 0u, Relief = None, Formed = None, Ground = None, Back = None };
            return Print.Fields.Map(index => (index, (Picture)new Picture.Generated(Pixels, new Printing.Rows(still, index)))).Strict();
        }
    }

    // --- [PICTURES]

    public PrintedSheet Blank() => this with { Toner = new Picture.Pattern(Pixels, 1f) };

    public Picture At(PrintStage stage) => new Picture.Generated(Drawn(stage), new Printing.Stage(this, stage));

    public Picture Proof => At(PrintStage.Proof);

    public SheetSurface Surface
        => new(Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1)) {
            Specular = Plane(PrintStage.Surface, 2), Transmission = Plane(PrintStage.Surface, 3),
            Emission = Print.Plates.Exists(static plate => plate.Ink.Fluorescence.Efficiency > 0f) ? Some(At(PrintStage.Emission)) : None,
        };

    public (Picture Relief, Picture Place, Picture Stains) Stock => (Plane(PrintStage.Stock, 0), Plane(PrintStage.Stock, 1), Plane(PrintStage.Stock, 2));

    public Picture Captured(SheetCapture capture) => capture.Of(Surface, View.Extent, View.Size, Impression);

    public Picture Behind(SheetView view)
        => (this with {
            Window = view with { Center = view.Center with { X = -view.Center.X } },
            Print = Print with { Sheet = WholeSheet.Flat.Sized(Print.Sheet.Paper.SizeWidth, Print.Sheet.Paper.SizeHeight) },
        }).At(PrintStage.Passed);

    private Picture.Generated Plane(PrintStage stage, int index) => new Picture.Generated(Drawn(stage), new TableSlice(At(stage), index));

    private PixelExtent Drawn(PrintStage stage) => stage is PrintStage.Separations ? Pixels : View.Extent;

    internal Option<EffectReach> Reach(EffectContext context)
        => Toner.IsSome ? None : context.Reach(new Printing.Stage(this, PrintStage.Proof));

    // --- [PLATES]

    public Seq<(string Name, Picture Tones)> Separations
        => Print.Named().Map((plate, index) => {
            (int plane, int lane) = int.DivRem(index, 4);
            Picture planes = Plane(PrintStage.Separations, plane);
            ChannelSource source = ChannelSource.Get(lane);
            return (plate.Name, new Picture.Positional(planes, new PositionalOperation.Channels(planes, source, source, source, source)).Opaque);
        }).Strict();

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
                   IO.lift(PixelExtent.Validated(bytes, count * int.Min(rows, region.Bottom - top)))
                       .Bind(strip => renderer.Rendered(new Picture.Generated(strip, new Printing.Bits(this, setter, new Point(8 * first, top), labels)), strip)))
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
