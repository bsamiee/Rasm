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
    public Rectangle DataWindow => new((Frame.Width - Padded.Width) / 2, (Frame.Height - Padded.Height) / 2, Padded.Width, Padded.Height);
    public Size Pad => new(-DataWindow.X, -DataWindow.Y);

    public static Fin<OverscanFrame> Around(PixelExtent frame, double overscan)
        => PixelExtent.Validated(Grown(frame.Width, overscan), Grown(frame.Height, overscan)).Map(padded => new OverscanFrame(frame, padded));

    public IO<Unit> Widen(ViewportInfo view)
        => IO.lift(() => {
            view.FrustumAspect = (double)Frame.Width / Frame.Height;
            return Fault.Unless(
                   view.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far), DarkroomReason.Frustum, view.Id)
               .Bind(_ => {
                   (double x, double y) = ((right - left) * Pad.Width / Frame.Width, (top - bottom) * Pad.Height / Frame.Height);
                   return Fault.Unless(view.SetFrustum(left - x, right + x, bottom - y, top + y, near, far), DarkroomReason.Frustum, view.Id);
               });
        });

    private static int Grown(int side, double overscan) => int.CreateSaturating(2d * Math.Round(overscan * side, MidpointRounding.ToEven) + side);
}
