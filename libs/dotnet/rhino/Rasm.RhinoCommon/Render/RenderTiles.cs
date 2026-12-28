using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Files;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderTile(Rectangle Area, Rectangle Rendered) {
    internal Fin<FilePath> File(FolderPath folder, Size picture)
        => NamePart.From($"{picture.Width}x{picture.Height} {Rendered.Width}x{Rendered.Height}+{Rendered.X}+{Rendered.Y}").Map(name => folder[name, new FrameSave.Frame().Extension]);

    internal Step<RenderSettings> Backdrop(Size picture, float gamma) => Step.Write<RenderSettings>(settings => IO.lift(() => Backed(settings, picture, gamma)));

    private Fin<Unit> Backed(RenderSettings settings, Size picture, float gamma) {
        Color4f top = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorTop), gamma);
        Color4f bottom = Color4f.ApplyGamma(new Color4f(settings.BackgroundColorBottom), gamma);
        return settings switch { { TransparentBackground: true } or { BackgroundStyle: BackgroundStyle.SolidColor or BackgroundStyle.Environment } => unit,
            { BackgroundStyle: BackgroundStyle.Gradient } => ignore((settings.BackgroundColorTop, settings.BackgroundColorBottom) = (Between(Rendered.Top), Between(Rendered.Bottom))),
            _ => Fault.Of(RhinoReason.Unsupported, settings.BackgroundStyle),
        };

        Color Between(int row) => Color4f.ApplyGamma(top.BlendTo((float)row / picture.Height, bottom), 1f / gamma).AsSystemColor();
    }
}

public sealed record RenderTiles(int Side) {
    public int Border { get; init; } = 64;

    public static RenderTiles Within(long bytes, ChannelRequest channels) => new(int.CreateSaturating(double.Sqrt((double)bytes / channels.PixelBytes)));

    public Fin<Seq<RenderTile>> Of(Size picture)
        => from valid in Fault.Unless(Border >= 0 && Side > 2L * Border && picture is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (this, picture))
           let columns = Cut(picture.Width)
           select Cut(picture.Height).Bind(row => columns.Map(column => Tile(Rectangle.FromLTRB(column.From, row.From, column.To, row.To), picture))).Strict();

    private RenderTile Tile(Rectangle area, Size picture)
        => new(area, Rectangle.Intersect(Rectangle.Inflate(area, Border, Border), new Rectangle(System.Drawing.Point.Empty, picture)));

    private Seq<(int From, int To)> Cut(int length) {
        int count = length <= Side ? 1 : (length - 1) / (Side - 2 * Border) + 1;
        return toSeq(Range(0, count)).Map(index => ((int)((long)length * index / count), (int)((long)length * (index + 1) / count))).Strict();
    }
}
