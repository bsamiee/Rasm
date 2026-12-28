using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TiledFrame : IRenderedFrame {
    private readonly Size _picture;
    private readonly Seq<(RenderTile Tile, IRenderedFrame Frame)> _tiles;

    private TiledFrame(Size picture, Seq<(RenderTile Tile, IRenderedFrame Frame)> tiles) => (_picture, _tiles) = (picture, tiles);

    public static Fin<TiledFrame> Of(Size picture, Seq<(RenderTile Tile, IRenderedFrame Frame)> tiles)
        => Fault.Unless(tiles.ForAll(row => row.Tile.Rendered.Contains(row.Tile.Area) && Viewports.Fits(row.Tile.Rendered, picture))
                && tiles.Sum(static row => (long)row.Tile.Area.Width * row.Tile.Area.Height) == (long)picture.Width * picture.Height,
                RhinoReason.Mismatched, (picture, tiles.Map(static row => row.Tile)))
            .Map(_ => new TiledFrame(picture, tiles.Strict()));

    public IO<Size> Size => IO.pure(_picture);

    public IO<FrameChannels> Channels
        => _tiles.MapM(static row => row.Frame.Channels).Map(static held => held[0] with {
            Requested = held[0].Requested.Filter(id => held.ForAll(row => row.Requested.Exists(other => other == id))),
            Available = held[0].Available.Filter(id => held.ForAll(row => row.Available.Contains(id))),
        });

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => from area in IO.lift(RenderRegion.Within(_picture, region))
           from held in IO.lift(Fault.Unless((long)area.Width * area.Height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, area))
           from pixels in IO.lift(() => new Memory2D<float>(GC.AllocateUninitializedArray<float>(4 * area.Width * area.Height), area.Height, 4 * area.Width))
           from copied in _tiles.Filter(row => row.Tile.Area.IntersectsWith(area)).IterM(row => Copied(row.Tile, row.Frame, channel, area, pixels))
           select pixels;

    private static IO<Unit> Copied(RenderTile tile, IRenderedFrame frame, RenderWindow.StandardChannels channel, Rectangle area, Memory2D<float> pixels) {
        Rectangle shared = Rectangle.Intersect(tile.Area, area);
        return frame.Read(channel, Some(new Rectangle(shared.X - tile.Rendered.X, shared.Y - tile.Rendered.Y, shared.Width, shared.Height))).Bind(read =>
            IO.lift(() => Fault.Unless(read.Height == shared.Height && read.Width == 4 * shared.Width, RhinoReason.Mismatched, (tile, channel, read.Width, read.Height)).Map(_ => {
                read.Span.CopyTo(pixels.Slice(shared.Y - area.Y, 4 * (shared.X - area.X), shared.Height, 4 * shared.Width).Span);
                return unit;
            })));
    }

    public IO<Unit> Write(FrameSave save, FilePath path) => save.Written(this, path);
}
