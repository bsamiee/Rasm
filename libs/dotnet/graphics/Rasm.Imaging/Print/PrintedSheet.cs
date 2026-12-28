using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Fixed marks a print head sets one by one")]
public sealed record Rasterizing(Print_raster Marks, Plate_diffusion Diffusion);

public enum PrintStage { Separations, Plates, Impressions, Surface, Proof }

public sealed record ExposedPlate(PrintPlate Plate, Picture Tones, Picture Dots);

public sealed record PrintedSheet(Picture Picture, PrintProcess Process, Paper_sheet Paper, PixelExtent Extent, float TexelSize) {
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public int Rounds { get; init; } = 6;
    public Option<Rasterizing> Raster { get; init; }
    public Option<Picture> Bends { get; init; }
    public Option<Picture> ScreenPicture { get; init; }
    public Option<Picture> Relief { get; init; }
    public Seq<Photocopier> Copies { get; init; }
    public Option<Scanned_sheet> Scan { get; init; }
    public Option<Print_illuminant> Illumination { get; init; }

    // --- [PLACES]

    public Vector2 Corner => Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero) * TexelSize;

    public Vector2 Center {
        get {
            PixelExtent canvas = Window.Map(static region => region.Extent).IfNone(Extent);
            return Corner + new Vector2(Extent.Width - canvas.Width, Extent.Height - canvas.Height) * (0.5f * TexelSize);
        }
    }

    // --- [PICTURES]

    public Picture At(PrintStage stage) => new Picture.Generated(Extent, new Printing.Stage(this, stage));

    public Picture Proof => At(PrintStage.Proof);

    public Picture Form => new Picture.Generated(Extent, new Printing.SheetRelief(this));

    public (Picture Reflectance, Picture Relief, Picture Transmission) Surface => (Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1), Plane(PrintStage.Surface, 2));

    public Seq<ExposedPlate> Plates
        => Process.Plates.Map((plate, index) => {
            (int slice, int lane) = int.DivRem(index, 4);
            return new ExposedPlate(plate, Lane(Plane(PrintStage.Separations, slice), lane),
                Lane(new Picture.Generated(Extent, new Printing.Dots(Plane(PrintStage.Plates, slice))), lane));
        }).Strict();

    private Picture Plane(PrintStage stage, int index) => new Picture.Generated(Extent, new ProceduralField.Slice(At(stage), index));

    private static Picture Lane(Picture planes, int lane) {
        ChannelSource source = ChannelSource.Get(lane);
        return new Picture.Positional(planes, new PositionalOperation.Channels(planes, source, source, source, source)).Opaque;
    }
}
