using System.Drawing;

namespace Rasm.RhinoCommon.Display.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PictureTile(Rectangle Area, Rectangle Drawn);

public sealed record PictureTiles(Size Largest) {
    public int Border { get; init; } = 64;

    public PictureTiles(int side) : this(new Size(side, side)) { }

    public static PictureTiles Within(long bytes, int pixelBytes) => new(bytes > 0 && pixelBytes > 0 ? int.CreateSaturating(double.Sqrt((double)bytes / pixelBytes)) : 0);

    public Fin<Seq<PictureTile>> Of(Size picture)
        => from valid in Fault.Unless(Border >= 0 && picture is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (this, picture))
           from columns in Cut(picture.Width, Largest.Width)
           from rows in Cut(picture.Height, Largest.Height)
           select rows.Bind(row => columns.Map(column => Tile(Rectangle.FromLTRB(column.From, row.From, column.To, row.To), picture))).Strict();

    private PictureTile Tile(Rectangle area, Size picture)
        => new(area, Rectangle.FromLTRB(int.Max(0, area.Left - Border), int.Max(0, area.Top - Border),
            area.Right + int.Min(Border, picture.Width - area.Right), area.Bottom + int.Min(Border, picture.Height - area.Bottom)));

    private Fin<Seq<(int From, int To)>> Cut(int length, int side)
        => Fault.Unless(length <= side || side > 2L * Border, RhinoReason.OutOfRange, (this, length)).Map(_ => {
            int count = length <= side ? 1 : (length - 1) / (side - 2 * Border) + 1;
            return toSeq(Range(0, count)).Map(index => (From: (int)((long)length * index / count), To: (int)((long)length * (index + 1) / count))).Strict();
        });
}
