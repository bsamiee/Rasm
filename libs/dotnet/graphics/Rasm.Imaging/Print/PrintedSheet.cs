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

public enum PrintStage { Separations, Plates, Impressions, Surface, Proof, Paper }

public sealed record ExposedPlate(PrintPlate Plate, PixelPass Tones, PixelPass Dots);

public sealed record PrintedSheet(PixelPass Picture, PrintProcess Process, Paper_sheet Paper, PixelExtent Extent, float TexelSize) {
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public int Rounds { get; init; } = 6;
    public Option<Rasterizing> Raster { get; init; }
    public Option<PixelPass> Bends { get; init; }
    public Option<PixelPass> ScreenPicture { get; init; }
    public Option<PixelPass> Relief { get; init; }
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

    public PixelPass At(PrintStage stage) => new PixelPass.Generated(Extent, new Printing.Stage(this, stage));

    public PixelPass Proof => At(PrintStage.Proof);

    public (PixelPass Reflectance, PixelPass Relief, PixelPass Transmission) Surface => (Plane(PrintStage.Surface, 0), Plane(PrintStage.Surface, 1), Plane(PrintStage.Surface, 2));

    public Seq<ExposedPlate> Plates
        => Process.Plates.Map((plate, index) => {
            (int slice, int lane) = int.DivRem(index, 4);
            return new ExposedPlate(plate, Lane(Plane(PrintStage.Separations, slice), lane),
                Lane(new PixelPass.Generated(Extent, new Printing.Dots(Plane(PrintStage.Plates, slice))), lane));
        }).Strict();

    private PixelPass Plane(PrintStage stage, int index) => new PixelPass.Generated(Extent, new ProceduralField.Slice(At(stage), index));

    private static PixelPass Lane(PixelPass planes, int lane) {
        ChannelSource source = ChannelSource.Get(lane);
        return new PixelPass.Positional(planes, new PositionalOperation.Channels(planes, source, source, source, source)).Opaque;
    }
}
