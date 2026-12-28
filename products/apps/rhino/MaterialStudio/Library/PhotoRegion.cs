using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record KnownLine(UnitLine Line) {
    internal static KnownLine Level { get; } = new(new UnitLine(UnitPoint.Clamped(new Vector2(0.35f, 0.5f)), UnitPoint.Clamped(new Vector2(0.65f, 0.5f))));

    public Option<UnitsNet.Length> Length { get; init; }
}

internal sealed record PhotoRegion(FilePath File) {
    private static readonly Seq<Lens<PhotoRegion, Vector2>> s_corners = toSeq(Range(0, 4)).Map(static index => Lens<PhotoRegion, Vector2>.New(
        region => region.Corners[index].Vector,
        to => region => region with {
            Corners = region.Corners.Map((corner, at) => at == index ? UnitPoint.Clamped(to) : corner).Strict(),
            LeftOut = [],
        })).Strict();

    private static readonly Grips<PhotoRegion> s_marked = Grips.Fixed(s_corners) with { Placed = None };

    private static readonly Grips<PhotoRegion> s_measured = Grips.Fixed(s_corners
        .Add(End(static line => line.From, static (line, at) => line with { From = at }))
        .Add(End(static line => line.To, static (line, at) => line with { To = at }))) with { Placed = None };

    public Seq<UnitPoint> Corners { get; init; } = [UnitPoint.Start, UnitPoint.TopTrailing, UnitPoint.BottomTrailing, UnitPoint.BottomLeading];
    public Option<KnownLine> Known { get; init; }
    public Seq<PaletteColor> LeftOut { get; init; }

    private static Lens<PhotoRegion, Vector2> End(Func<UnitLine, UnitPoint> read, Func<UnitLine, UnitPoint, UnitLine> write)
        => Lens<PhotoRegion, Vector2>.New(
            region => region.Known.Map(known => read(known.Line).Vector).IfNone(Vector2.Zero),
            to => region => region with { Known = region.Known.Map(known => known with { Line = write(known.Line, UnitPoint.Clamped(to)) }) });

    internal Fin<PictureRegion> Within(PixelExtent photo) {
        Vector2 scale = new(photo.Width, photo.Height);
        return from corners in FrameQuad.Validated(Corners[0].Vector * scale, Corners[1].Vector * scale, Corners[2].Vector * scale, Corners[3].Vector * scale)
               let wall = PictureRegion.Straightened(corners, photo)
               from sized in Known.Bind(known => known.Length.Map(length => wall.Sized(known.Line.From.Vector * scale, known.Line.To.Vector * scale, length)))
                   .IfNone(() => wall)
               select sized;
    }

    // --- [DRAWING]

    internal static View Drawn(Photo photo, Bound<PhotoRegion> bound, Func<UnitsNet.Length, string> written)
        => new ImageView(photo.Picture) {
            Caption = Path.GetFileName(photo.File.To()),
            Overlays = bound.Value.Map<ImageOverlay>(region => new Interaction.Drag<PhotoRegion>(bound, region.Known.IsSome ? s_measured : s_marked)
                .Drawn(ImageView.Plane, [Outlined(region), .. region.Known.Map(known => Ruled(known, written)).ToSeq()])).ToSeq(),
        };

    private static View Outlined(PhotoRegion region)
        => new View.Mark(new Figure.Path(region.Corners.Map(static corner => corner.Vector).Add(region.Corners[0].Vector))) { Style = StyleRole.Ring };

    private static View Ruled(KnownLine known, Func<UnitsNet.Length, string> written)
        => new View.Plotted(ImageView.Plane,
            new View.Mark(new Figure.Path([known.Line.From.Vector, known.Line.To.Vector])) { Style = StyleRole.Needle },
            new Positioned(known.Line.At(Fraction.Half).Vector, new View.Text(known.Length.Map(written).IfNone("Type its length")) {
                Role = TypeRole.Label, Style = StyleRole.Chip,
            }) { Align = UnitPoint.Center }).Grown();
}

internal sealed record Photo(FilePath File, PixelFrame Pixels, Rasm.Skia.Media.ImageSource Picture) {
    private const float LongSide = 2000f;

    private readonly Atom<Option<(Seq<UnitPoint> Corners, Option<KnownLine> Known, Fin<Appearance> Look)>> _measured =
        Atom(Option<(Seq<UnitPoint> Corners, Option<KnownLine> Known, Fin<Appearance> Look)>.None);

    internal static IO<Photo> Open(FilePath file)
        => MaterialBake.InBackground(from read in Rasm.Imaging.Files.ImageFile.Read(file.To())
                                     from pixels in IO.lift(PictureRegion.Whole(read.Size).Swatch(read,
                                         int.CreateSaturating(read.Size.ShortSide * float.Min(1f, LongSide / int.Max(read.Size.Width, read.Size.Height)))))
                                     from picture in IO.lift(() => pixels.Shown)
                                     select new Photo(file, pixels, picture));

    internal Fin<Appearance> Whole(PhotoRegion region)
        => _measured.Swap(held => held.Filter(last => last.Corners == region.Corners && last.Known == region.Known)
                || Some((region.Corners, region.Known, Look: region.Within(Pixels.Size).Bind(part => Appearance.Measured(Pixels, part)))))
            .Map(static last => last.Look).IfNone(() => Fault.Of(RhinoReason.Missing, region.File));

    internal Fin<Appearance> Look(PhotoRegion region)
        => from whole in Whole(region)
           from palette in region.LeftOut.FoldM(whole.Palette, static (held, left) =>
               held.Colors.Find(color => color.Oklab == left.Oklab).Map(held.Without).IfNone(() => held)).As()
           select whole with { Palette = palette };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FramePictures {
    extension(PixelFrame frame) {
        internal Fin<Rasm.Skia.Media.ImageSource> Shown
            => frame.Straight.Converted(ColorEncoding.Srgb).Bind(static display => {
                SKImageInfo info = new(display.Size.Width, display.Size.Height, SKColorType.RgbaF32, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb());
                return Optional(SKImage.FromPixelCopy(info, MemoryMarshal.AsBytes(display.Block), info.RowBytes))
                    .Map<Rasm.Skia.Media.ImageSource>(static image => new Rasm.Skia.Media.ImageSource.Still(image)).ToFin(Fault.Of(RhinoReason.Unreadable, display.Size));
            });
    }
}
