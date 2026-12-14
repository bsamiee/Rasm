using System.Drawing;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Settings;
using Rhino.DocObjects;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RenderRegion(double Left, double Top, double Right, double Bottom) {
    public Rectangle Pixels(PixelExtent frame)
        => Rectangle.FromLTRB((int)(Left * frame.Width), (int)(Top * frame.Height), (int)(Right * frame.Width), (int)(Bottom * frame.Height));
}

[SmartEnum<string>]
internal sealed partial class RegionFrame {
    public static readonly RegionFrame Full = new("full", static (_, _) => Option<Rectangle>.None);
    public static readonly RegionFrame Action = new("action", Framing.Action);
    public static readonly RegionFrame Title = new("title", Framing.Title);

    [UseDelegateFromConstructor]
    public partial Option<Rectangle> Framed(SafeFrame frame, Size extent);
}

internal sealed class OverscanFrame {
    private OverscanFrame(PixelExtent frame, PixelExtent padded) => (Frame, Padded) = (frame, padded);

    public PixelExtent Frame { get; }
    public PixelExtent Padded { get; }
    public Size Pad => new((Padded.Width - Frame.Width) / 2, (Padded.Height - Frame.Height) / 2);
    public Rectangle DataWindow => new(-Pad.Width, -Pad.Height, Padded.Width, Padded.Height);

    public static Fin<OverscanFrame> Around(PixelExtent frame, double overscan)
        => PixelExtent.Validated(Grown(frame.Width, overscan), Grown(frame.Height, overscan)).Map(padded => new OverscanFrame(frame, padded));

    public IO<Unit> Widen(ViewportInfo view)
        => from aspect in IO.lift(() => view.FrustumAspect = (double)Frame.Width / Frame.Height)
           from held in IO.lift(() => Fault.Unless(
                   view.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far), DarkroomReason.Frustum, view.Id)
               .Map(_ => (Left: left, Right: right, Bottom: bottom, Top: top, Near: near, Far: far)))
           let x = (held.Right - held.Left) * Pad.Width / Frame.Width
           let y = (held.Top - held.Bottom) * Pad.Height / Frame.Height
           from widened in IO.lift(() => Fault.Unless(
               view.SetFrustum(held.Left - x, held.Right + x, held.Bottom - y, held.Top + y, held.Near, held.Far), DarkroomReason.Frustum, view.Id))
           select widened;

    private static int Grown(int side, double overscan) => int.CreateSaturating((2d * Math.Round(overscan * side, MidpointRounding.ToEven)) + side);
}
