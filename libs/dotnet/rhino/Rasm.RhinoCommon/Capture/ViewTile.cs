using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CapturedTone(int BitDepth) {
    public Option<double> Gamma { get; init; }
    public Option<double> Exposure { get; init; }
    public Option<int> Samples { get; init; }

    public bool Linear => Gamma == Some(1d);

    internal static float[] Decoding(double gamma)
        => [.. Enumerable.Range(0, byte.MaxValue + 1).Select(code => (float)double.Pow((double)code / byte.MaxValue, gamma))];
}

[SupportedOSPlatform("macos")]
public sealed class ViewTile {
    private readonly ViewportCapture _capture;
    private readonly uint _document;
    private readonly Guid _viewport;
    private readonly ViewInfo _view;
    private readonly DisplayModeDescription? _draft;
    private readonly Rectangle _drawn;

    internal ViewTile(ViewportCapture capture, RhinoDoc doc, Guid viewport, ViewInfo view, DisplayModeDescription? draft, CameraView camera, PictureTile part)
        => (_capture, _document, _viewport, _view, _draft, Camera, Area, _drawn) = (capture, doc.RuntimeSerialNumber, viewport, view, draft, camera, part.Area, part.Drawn);

    public Size FrameSize => _capture.Camera.Pixels;
    public Rectangle Area { get; }
    public CameraView Camera { get; }

    // --- [LAYERS]

    public IO<T> Picture<T>(Func<PixelView, CapturedTone, T> read)
        => Drawn(new() { layer = rhino_view_layer.picture }, image => PixelView.Read(image.pixels, drawn => Kept(drawn, picture => read(picture, new CapturedTone(BitDepth(picture)) {
            Gamma = Conversions.Present(!image.post_processed, image.gamma), Exposure = Conversions.Present(!image.post_processed, 1d), Samples = Conversions.Present(image.samples > 0, image.samples),
        }))));

    public IO<T> Light<T>(Func<ReadOnlySpan2D<Vector4>, CapturedTone, T> read)
        => Drawn(new() { layer = rhino_view_layer.light }, image => PixelView.Read(image.pixels, drawn => {
            CapturedTone tone = new(BitDepth(drawn)) { Gamma = Some(1d), Exposure = Some(1d), Samples = Conversions.Present(image.samples > 0, image.samples) };
            return drawn.Format == DisplayPixelFormat.Rgba32f
                ? read(Kept(MemoryMarshal.Cast<byte, Vector4>(drawn.Bytes).AsSpan2D(drawn.Size.Height, drawn.Size.Width)), tone)
                : Decoded(drawn, CapturedTone.Decoding(image.gamma), light => read(Kept(light), tone));
        }));

    public IO<T> Mask<T>(FrameMask mask, Func<PixelView, T> read)
        => Drawn(new() { layer = rhino_view_layer.mask, mask = mask.NativeRequest }, image => PixelView.Read(image.pixels, drawn => Kept(drawn, read)));

    public IO<T> Lines<T>(OverlayFeatures features, Func<PixelView, T> read)
        => Drawn(new() { layer = rhino_view_layer.lines, features = (rhino_overlay_features_flags)features }, image => PixelView.Read(image.pixels, drawn => Kept(drawn, read)));

    public IO<T> LineCoverage<T>(OverlayFeatures features, Func<ReadOnlySpan2D<byte>, T> read)
        => Lines(features, lines => read(new ReadOnlySpan2D<byte>(LineWork.Coverage(lines), lines.Size.Height, lines.Size.Width)));

    public unsafe IO<T> Depth<T>(Func<ReadOnlySpan2D<float>, T> read)
        => Drawn<T>(new() { layer = rhino_view_layer.depth }, image => image.distances is null
            ? Fault.Of(RhinoReason.Missing, Area)
            : read(Kept(new ReadOnlySpan2D<float>(image.distances, image.pixels.region.height, image.pixels.region.width, pitch: 0))));

    private IO<T> Drawn<T>(rhino_view_capture request, Func<rhino_view_image, Fin<T>> read)
        => IO.lift(() => Captures.Image(_capture, _view, request with {
            viewport = _viewport,
            mode = _capture.Mode,
            document = _document,
            samples = _capture.Samples.IfNone(0),
            conduits = _capture.IncludesPlugInDrawing,
        }, read, _draft)).OnMainThread;

    // --- [PIXELS]

    private static int BitDepth(PixelView pixels) => pixels.Format.Layout.GetBytesPerPixel() * 8 / 4;

    private ReadOnlySpan2D<T> Kept<T>(ReadOnlySpan2D<T> drawn) => drawn.Slice(Area.Y - _drawn.Y, Area.X - _drawn.X, Area.Height, Area.Width);

    private T Kept<T>(PixelView drawn, Func<PixelView, T> read) {
        return Area == _drawn ? read(drawn) : Cut(drawn, drawn.Format.Layout.GetBytesPerPixel());

        T Cut(PixelView whole, int texel) {
            int stride = Area.Width * texel;
            using MemoryOwner<byte> pixels = MemoryOwner<byte>.Allocate(checked(stride * Area.Height));
            for (int y = 0; y < Area.Height; y++)
                whole.Row(Area.Y - _drawn.Y + y).Slice((Area.X - _drawn.X) * texel, stride).CopyTo(pixels.Span.Slice(y * stride, stride));
            return read(new PixelView(Area.Size, stride, whole.Format, pixels.Span, origin: Area.Location));
        }
    }

    private static T Decoded<T>(PixelView coded, ReadOnlySpan<float> curve, Func<ReadOnlySpan2D<Vector4>, T> read) {
        (int red, int blue) = coded.Format == DisplayPixelFormat.Bgra8 ? (2, 0) : (0, 2);
        using MemoryOwner<Vector4> light = MemoryOwner<Vector4>.Allocate(checked(coded.Size.Width * coded.Size.Height));
        Span2D<Vector4> rows = light.Span.AsSpan2D(coded.Size.Height, coded.Size.Width);
        for (int y = 0; y < rows.Height; y++) {
            ReadOnlySpan<byte> codes = coded.Row(y);
            Span<Vector4> texels = rows.GetRowSpan(y);
            for (int x = 0; x < texels.Length; x++) {
                ReadOnlySpan<byte> code = codes.Slice(x * sizeof(uint), sizeof(uint));
                texels[x] = new Vector4(curve[code[red]], curve[code[1]], curve[code[blue]], (float)code[3] / byte.MaxValue);
            }
        }

        return read(rows);
    }
}
