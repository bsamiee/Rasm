using System.Drawing;
using Rasm.RhinoCommon.Documents;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PictureTile(Rectangle Area, Rectangle Drawn);

public sealed record PictureTiles(Size Largest) {
    public PictureTiles(int side) : this(new Size(side, side)) { }

    public int Border { get; init; } = 64;

    public static PictureTiles Within(long bytes, int pixelBytes) => new(int.CreateSaturating(double.Sqrt((double)bytes / pixelBytes)));

    public Fin<Seq<PictureTile>> Of(Size picture)
        => from valid in Fault.Unless(Border >= 0 && picture is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (this, picture))
           from columns in Cut(picture.Width, Largest.Width)
           from rows in Cut(picture.Height, Largest.Height)
           select rows.Bind(row => columns.Map(column => Tile(Rectangle.FromLTRB(column.From, row.From, column.To, row.To), picture))).Strict();

    private PictureTile Tile(Rectangle area, Size picture)
        => new(area, Rectangle.Intersect(Rectangle.Inflate(area, Border, Border), new Rectangle(System.Drawing.Point.Empty, picture)));

    private Fin<Seq<(int From, int To)>> Cut(int length, int side)
        => Fault.Unless(length <= side || side > 2L * Border, RhinoReason.OutOfRange, (this, length)).Map(_ => {
            int count = length <= side ? 1 : (length - 1) / (side - 2 * Border) + 1;
            return toSeq(Range(0, count)).Map(index => (From: (int)((long)length * index / count), To: (int)((long)length * (index + 1) / count))).Strict();
        });
}
