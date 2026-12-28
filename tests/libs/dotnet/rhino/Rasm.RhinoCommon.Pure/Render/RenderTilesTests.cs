using System.Drawing;
using CommunityToolkit.HighPerformance;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Files;
using Rasm.Testing;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderTilesTests {
    private sealed class Plate(Rectangle area) : IRenderedFrame {
        public IO<Size> Size => IO.pure(area.Size);
        public IO<FrameChannels> Channels => IO.pure(FrameChannels.Of([]));

        public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
            => IO.lift(() => Expected(region.Map(read => read with { X = area.X + read.X, Y = area.Y + read.Y }).IfNone(area)));

        public IO<Unit> Write(FrameSave save, FilePath path) => unitIO;

        internal static Memory2D<float> Expected(Rectangle read) {
            float[,] samples = new float[read.Height, 4 * read.Width];
            toSeq(Range(0, read.Height)).Iter(row => toSeq(Range(0, 4 * read.Width)).Iter(lane =>
                samples[row, lane] = (read.Y + row) * 4096f + read.X * 4 + lane));
            return samples;
        }
    }

    private static readonly Gen<(RenderTiles Tiles, Size Picture)> s_cuts =
        from border in Gen.Int[0, 9]
        from side in Gen.Int[2 * border + 1, 2 * border + 90]
        from width in Gen.Int[1, 240]
        from height in Gen.Int[1, 240]
        select (new RenderTiles(side) { Border = border }, new Size(width, height));

    [Fact]
    public void EveryPixelBelongsToOneTileWhoseWindowStaysInsideTheLimitAndThePicture()
        => s_cuts.Sample(static cut => {
            Rectangle picture = new(System.Drawing.Point.Empty, cut.Picture);
            Seq<RenderTile> tiles = cut.Tiles.Of(cut.Picture).ThrowIfFail();
            int[,] owners = new int[cut.Picture.Height, cut.Picture.Width];
            tiles.Iter(tile => toSeq(Range(tile.Area.Y, tile.Area.Height)).Iter(row =>
                toSeq(Range(tile.Area.X, tile.Area.Width)).Iter(column => ignore(owners[row, column]++))));

            Assert.All(owners.Cast<int>(), static count => Assert.Equal(1, count));
            Assert.All(tiles, tile => {
                Assert.Equal(Rectangle.Intersect(picture, Rectangle.Inflate(tile.Area, cut.Tiles.Border, cut.Tiles.Border)), tile.Rendered);
                Assert.True(tile.Rendered.Width <= cut.Tiles.Side && tile.Rendered.Height <= cut.Tiles.Side);
            });
        });

    [Theory]
    [InlineData(64, 32)]
    [InlineData(63, 32)]
    [InlineData(64, -1)]
    public void ABorderThatLeavesNoPixelOfItsOwnToATileIsRefused(int side, int border)
        => Expect.FailedReason(new RenderTiles(side) { Border = border }.Of(new Size(640, 480)), RhinoReason.OutOfRange);

    [Fact]
    public void ARegionAcrossTilesReadsAsOnePictureWithoutTheirBorders()
        => (from cut in s_cuts
            from left in Gen.Int[0, cut.Picture.Width - 1]
            from top in Gen.Int[0, cut.Picture.Height - 1]
            from width in Gen.Int[1, cut.Picture.Width - left]
            from height in Gen.Int[1, cut.Picture.Height - top]
            select (cut.Tiles, cut.Picture, Region: new Rectangle(left, top, width, height))).Sample(static read => {
                TiledFrame joined = read.Tiles.Of(read.Picture).Bind(tiles =>
                    TiledFrame.Of(read.Picture, tiles.Map(static tile => (tile, (IRenderedFrame)new Plate(tile.Rendered))))).ThrowIfFail();

                Assert.Equal(Plate.Expected(read.Region).ToArray(),
                    joined.Read(RenderWindow.StandardChannels.RGBA, read.Region).RunSafe().ThrowIfFail().ToArray());
            });

    [Fact]
    public void APictureWithATileMissingIsRefusedBeforeAnythingIsRead() {
        Size picture = new(300, 200);
        Seq<RenderTile> tiles = new RenderTiles(128) { Border = 8 }.Of(picture).ThrowIfFail();
        Expect.FailedReason(TiledFrame.Of(picture, tiles.Tail.Map(static tile => (tile, (IRenderedFrame)new Plate(tile.Rendered)))), RhinoReason.Mismatched);
    }
}
