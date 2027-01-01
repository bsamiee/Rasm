#if !WINDOWS
using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Render.Frames;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class RenderFrameTests(Fixtures fixtures) {
    private static readonly RenderChannel.Standard s_depth = new(RenderWindow.StandardChannels.DistanceFromCamera);
    private static readonly Rectangle s_tile = new(2, 1, 3, 2);

    private Task<T> InWindowAsync<T>(Func<RenderFrame, CameraView, IO<T>> useFrame)
        => RhinoHost.InDocumentAsync(fixtures, doc =>
            from camera in CameraView.Read(doc, ViewportTarget.Active)
            from frame in RenderFrame.Create(doc, camera)
            from result in useFrame(frame, camera)
            select result, RhinoProcess.Native);

    private static IO<float[]> ReadDepth(RenderFrame frame, float[] values)
        => frame.Read(s_depth.Channel, s_tile, fill => {
            fill(values);
            return values;
        });

    [Fact]
    public async Task AnOffsetDepthTileSkipsSourcePaddingAndExpandsToOpaqueGray() {
        ReadOnlyMemory2D<float> samples = new([-1, 3, 5, 7, -1, -1, 11, 13, 17, -1], 2, 5);
        (float[] packed, Memory2D<float> pixels) = await InWindowAsync((frame, _) =>
            from added in frame.Add(s_depth)
            from written in frame.Write(s_depth.Channel, s_tile, samples.Slice(0, 1, s_tile.Height, s_tile.Width))
            from exact in ReadDepth(frame, new float[s_tile.Width * s_tile.Height])
            from widened in frame.Read(s_depth.Channel, new Rectangle(3, 1, 2, 2))
            select (exact, widened));

        Assert.Equal([3f, 5f, 7f, 11f, 13f, 17f], packed);
        Assert.Equal((2, 8), (pixels.Height, pixels.Width));
        Assert.Equal([5, 5, 5, 1, 7, 7, 7, 1], pixels.Span.GetRowSpan(0));
        Assert.Equal([13, 13, 13, 1, 17, 17, 17, 1], pixels.Span.GetRowSpan(1));
    }

    [Fact]
    public async Task AnRgbReadPacksOrExpandsTheSameTileWithoutTouchingTheAdjacentSamples() {
        Rectangle area = new(3, 2, 1, 2);
        ReadOnlyMemory2D<float> colors = new([1, 0.5f, 0, 0.75f, 0.25f, 0, 1, 0.5f], area.Height, 4);
        float[] packed = [.. Enumerable.Repeat(-1f, area.Width * area.Height * 3 + 2)];
        float[] expanded = [.. Enumerable.Repeat(-1f, colors.Width * colors.Height + 2)];
        await InWindowAsync((frame, _) =>
            frame.Write(RenderWindow.StandardChannels.RGBA, area, colors) >> frame.Read(RenderWindow.StandardChannels.RGB, area, fill => {
                fill(packed.AsSpan()[1..^1]);
                fill(expanded.AsSpan()[1..^1]);
                return unit;
            }));

        Assert.Equal([-1f, 1, 0.5f, 0, 0.25f, 0, 1, -1], packed);
        Assert.Equal([-1f, 1, 0.5f, 0, 1, 0.25f, 0, 1, 1, -1], expanded);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AFillCallbackExpiresWhenItsReadEndsEvenWhileTheWindowStaysOpen(bool interrupted) {
        Rectangle area = new(1, 2, 1, 1);
        float[] target = [-1f];
        InvalidOperationException stopped = new();
        Atom<Option<Action<Span<float>>>> captured = Atom(Option<Action<Span<float>>>.None);
        (Fin<Unit> failure, Memory2D<float> live) = await InWindowAsync((frame, _) =>
            from added in frame.Add(s_depth)
            from written in frame.Write(s_depth.Channel, area, new ReadOnlyMemory2D<float>([7], area.Height, area.Width))
            from readBack in frame.Read(s_depth.Channel, area, copy => {
                captured.Swap(_ => Some(copy));
                return interrupted ? throw stopped : copy;
            }).Try().Run().As()
            let fill = interrupted ? Assert.Single(captured.Value.ToSeq()) : readBack.ThrowIfFail()
            from observed in when(interrupted, IO.lift(() => Assert.Same(stopped, readBack.RequireFailure().ToException()))).As()
            from refused in IO.lift(() => fill(target)).OnMainThread.Try().Run().As()
            from read in frame.Read(s_depth.Channel, area)
            select (refused, read));

        Expect.FailedReason(failure, RhinoReason.Unavailable);
        Assert.Equal(-1f, Assert.Single(target));
        Assert.Equal(7f, live.Span[0, 0]);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(4)]
    [InlineData(5)]
    [InlineData(7)]
    [InlineData(8)]
    [InlineData(23)]
    [InlineData(25)]
    public async Task ADepthReadRefusesAPartialOrOverlongRowBeforeWritingAnySamples(int length) {
        float[] target = [.. Enumerable.Repeat(-1f, length)];
        Fin<float[]> read = await InWindowAsync((frame, _) => frame.Add(s_depth).Bind(_ => ReadDepth(frame, target).Try().Run().As()));

        Expect.FailedReason(read, RhinoReason.Mismatched);
        Assert.All(target, static sample => Assert.Equal(-1f, sample));
    }

    [Fact]
    public async Task ReopeningACustomChannelWithAnotherPixelSizePreservesItsContentsAndRefusesTheChange() {
        RenderChannel.Custom ids = new(Guid.NewGuid(), nameof(ids), sizeof(ushort));
        Rectangle area = new(3, 2, 2, 2);
        ReadOnlyMemory2D<byte> expected = new([1, 3, 5, 7, 11, 13, 17, 19], area.Height, area.Width * sizeof(ushort));
        (Fin<Unit> resized, FrameChannels channels, Memory2D<byte> bytes) = await InWindowAsync((frame, _) =>
            from added in frame.Add(ids)
            from written in frame.Write(ids, area, expected)
            from repeated in frame.Add(ids)
            from changed in frame.Add(ids with { PixelSize = sizeof(uint) }).Try().Run().As()
            from available in frame.Channels
            from read in frame.Read(ids, area)
            select (changed, available, read));

        Expect.FailedReason(resized, RhinoReason.Mismatched);
        Assert.True(channels.Holds(ids));
        Assert.Equal((expected.Height, expected.Width), (bytes.Height, bytes.Width));
        Assert.Equal(expected.Span.GetRowSpan(0), bytes.Span.GetRowSpan(0));
        Assert.Equal(expected.Span.GetRowSpan(1), bytes.Span.GetRowSpan(1));
    }

    [Fact]
    public async Task ADeferredReadCannotReachAnOwnedWindowAfterItsScopeCloses() {
        (IO<Size> read, Size live, CameraView view, CameraView original) = await InWindowAsync((frame, camera) => {
            IO<Size> pending = frame.Size;
            return pending.Map(size => (pending, size, Assert.Single(frame.View.ToSeq()), camera));
        });

        Assert.Equal(original, view);
        Assert.Equal(original.Pixels, live);
        Fault<RhinoReason> closed = await Expect.FailReasonAsync(read, RhinoReason.Unavailable);
        Assert.Equal(typeof(RenderFrame), closed.Subject);
    }
}
#endif
