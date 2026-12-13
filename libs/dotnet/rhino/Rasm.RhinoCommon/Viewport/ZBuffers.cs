using System.Drawing;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ZBuffer {
    private readonly ZBufferCapture _capture;
    private readonly Rectangle _frame;

    private ZBuffer(ZBufferCapture capture, Rectangle frame) => (_capture, _frame) = (capture, frame);

    public IO<Option<(int Hits, float Near, float Far)>> Range
        => IO.lift(() => _capture.HitCount() switch {
            > 0 and var hits => Some((Hits: hits, Near: _capture.MinZ(), Far: _capture.MaxZ())),
            _ => None,
        });

    public IO<Bitmap> Grayscale => Products.Of(_capture.GrayscaleDib);

    public IO<Seq<(System.Drawing.Point Pixel, float Depth, Point3d World)>> Samples(Seq<System.Drawing.Point> pixels)
        => IO.lift(() => Products.Each(pixels, (pixel, index) => Fault.Unless(_frame.Contains(pixel), RhinoReason.OutOfRange, pixel, index))
            .Map(_ => pixels.Map(pixel => (Pixel: pixel, Depth: _capture.ZValueAt(pixel.X, pixel.Y), World: _capture.WorldPointAt(pixel.X, pixel.Y))).Strict()));

    public static IO<TValue> Capture<TValue>(RhinoViewport viewport, Action<ZBufferCapture> setup, Func<ZBuffer, IO<TValue>> body)
        => (from risky in use(static () => new RiskyAction(nameof(ZBufferCapture)))
            from capture in use(() => new ZBufferCapture(viewport))
            from staged in IO.lift(() => setup(capture))
            from value in body(new ZBuffer(capture, new Rectangle(System.Drawing.Point.Empty, viewport.Size)))
            select value).Bracket();
}
