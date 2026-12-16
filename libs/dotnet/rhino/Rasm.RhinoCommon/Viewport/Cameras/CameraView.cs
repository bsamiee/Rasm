using System.Drawing;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct FrustumWindow(double Left, double Right, double Bottom, double Top, double Near, double Far) {
    public double Aspect
        => (Top - Bottom) switch {
            0d => 0d,
            var height => (Right - Left) / height,
        };
}

public sealed record FocalBlur(ViewInfoFocalBlurModes Mode, double Distance, double Aperture, double Jitter, uint Samples) {
    internal static FocalBlur Of(ViewInfo view) => new(view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount);
}

public sealed record CameraView(CameraPose Pose, FrustumWindow Window, Size Pixels, LengthUnit Unit) {
    public Option<FocalBlur> Blur { get; init; }

    // --- [TRANSFORMS]

    public Fin<Transform> ToWorld => Mapped(CoordinateSystem.Camera, CoordinateSystem.World);

    public Fin<Transform> ToClip => Mapped(CoordinateSystem.World, CoordinateSystem.Clip);

    public Fin<Transform> ToScreen => Mapped(CoordinateSystem.World, CoordinateSystem.Screen);

    public Rectangle3d Sheet {
        get {
            double scale = Pose.Lens switch {
                CameraLens.Parallel => 1d,
                CameraLens.Perspective or CameraLens.TwoPoint => Pose.Frame.Origin.DistanceTo(Pose.Target) / Window.Near,
            };
            return new Rectangle3d(Pose.Frame with { Origin = Pose.Target }, new Interval(Window.Left * scale, Window.Right * scale), new Interval(Window.Bottom * scale, Window.Top * scale));
        }
    }

    private Fin<Transform> Mapped(CoordinateSystem from, CoordinateSystem to)
        => Projection().Map(camera => {
            using (camera)
                return camera.GetXform(from, to);
        });

    // --- [CONVERSIONS]

    public CameraView In(LengthUnit unit) {
        double scale = LengthUnit.Scale(Unit, in unit);
        return new CameraView(
            new CameraPose(Pose.Frame with { Origin = Pose.Frame.Origin * scale }, Pose.Target * scale, Pose.Lens switch {
                CameraLens.Parallel parallel => parallel with { Extent = parallel.Extent * scale },
                CameraLens.Perspective or CameraLens.TwoPoint => Pose.Lens,
            }),
            new FrustumWindow(Window.Left * scale, Window.Right * scale, Window.Bottom * scale, Window.Top * scale, Window.Near * scale, Window.Far * scale),
            Pixels,
            unit) { Blur = Blur.Map(blur => blur with { Distance = blur.Distance * scale, Aperture = blur.Aperture * scale }) };
    }

    public CameraView Sized(Size pixels)
        => (pixels, Width: Window.Right - Window.Left, Height: Window.Top - Window.Bottom) switch {
            ( { Width: > 0, Height: > 0 }, var width, var height) when Math.Abs(height) > Math.Abs(width) => this with {
                Pixels = pixels,
                Window = Window with {
                    Bottom = (Window.Bottom + Window.Top) / 2d - width * pixels.Height / pixels.Width / 2d,
                    Top = (Window.Bottom + Window.Top) / 2d + width * pixels.Height / pixels.Width / 2d,
                },
            },
            ( { Width: > 0, Height: > 0 }, _, var height) => this with {
                Pixels = pixels,
                Window = Window with {
                    Left = (Window.Left + Window.Right) / 2d - height * pixels.Width / pixels.Height / 2d,
                    Right = (Window.Left + Window.Right) / 2d + height * pixels.Width / pixels.Height / 2d,
                },
            },
            _ => this with { Pixels = pixels },
        };

    public (CameraView Padded, Rectangle DataWindow) Overscanned(double share) {
        Size pad = new((int)double.Round(Pixels.Width * share, MidpointRounding.AwayFromZero), (int)double.Round(Pixels.Height * share, MidpointRounding.AwayFromZero));
        (double across, double down) = (
            Pixels.Width switch { > 0 => (Window.Right - Window.Left) / Pixels.Width, _ => 0d },
            Pixels.Height switch { > 0 => (Window.Top - Window.Bottom) / Pixels.Height, _ => 0d });
        return (this with {
            Pixels = new Size(Pixels.Width + 2 * pad.Width, Pixels.Height + 2 * pad.Height),
            Window = Window with {
                Left = Window.Left - pad.Width * across,
                Right = Window.Right + pad.Width * across,
                Bottom = Window.Bottom - pad.Height * down,
                Top = Window.Top + pad.Height * down,
            },
        }, new Rectangle(new System.Drawing.Point(pad.Width, pad.Height), Pixels));
    }

    public Fin<ViewportInfo> Projection() => Owned(static () => new ViewportInfo(), Projected);

    public Fin<ViewInfo> Info()
        => Owned(static () => new ViewInfo(), view => Projected(view.Viewport).Map(_ => Blur.Iter(blur =>
            (view.FocalBlurMode, view.FocalBlurDistance, view.FocalBlurAperture, view.FocalBlurJitter, view.FocalBlurSampleCount) = (blur.Mode, blur.Distance, blur.Aperture, blur.Jitter, blur.Samples))));

    public Fin<Camera> Imaging {
        get {
            CameraView metric = In(LengthUnit.Meters);
            System.Numerics.Vector2 center = new((float)((metric.Window.Left + metric.Window.Right) / 2d), (float)((metric.Window.Bottom + metric.Window.Top) / 2d));
            System.Numerics.Vector2 size = new((float)(metric.Window.Right - metric.Window.Left), (float)(metric.Window.Top - metric.Window.Bottom));
            return from toWorld in metric.ToWorld
                   from extent in PixelExtent.Validated(metric.Pixels.Width, metric.Pixels.Height)
                   from lens in metric.Pose.Lens switch {
                       CameraLens.Parallel => ViewWindow.Validated(center, size)
                           .Map(window => (Rasm.Imaging.Pixels.Projection)new Rasm.Imaging.Pixels.Projection.Orthographic(extent, window)),
                       CameraLens.Perspective or CameraLens.TwoPoint => ViewWindow.Validated(center / (float)metric.Window.Near, size / (float)metric.Window.Near)
                           .Map(window => (Rasm.Imaging.Pixels.Projection)new Rasm.Imaging.Pixels.Projection.Rectilinear(extent, window)),
                   }
                   from focal in metric.Pose.Lens.Focal(metric.Window.Aspect)
                   from focus in metric.Blur.Filter(static blur => blur is { Mode: not ViewInfoFocalBlurModes.None, Aperture: > 0d })
                       .Bind(blur => focal.Map(length => (Blur: blur, Length: length)))
                       .Traverse(held => LensFocus.Validated(held.Length, UnitsNet.Length.FromMeters(held.Blur.Distance), held.Length.Meters.ToDouble() / held.Blur.Aperture))
                       .As()
                   select new Camera(MemoryMarshal.Cast<float, System.Numerics.Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0], lens, focus);
        }
    }

    private Fin<Unit> Projected(ViewportInfo camera)
        => from posed in Pose.Write(camera)
           from unlocked in Try.lift(fun(camera.UnlockFrustumSymmetry)).Run()
           from framed in Fault.Unless(camera.SetFrustum(Window.Left, Window.Right, Window.Bottom, Window.Top, Window.Near, Window.Far), RhinoReason.Declined, Window)
           select ignore(camera.ScreenPort = new Rectangle(System.Drawing.Point.Empty, Pixels));

    private static Fin<T> Owned<T>(Func<T> acquire, Func<T, Fin<Unit>> fill) where T : IDisposable {
        T held = acquire();
        return fill(held).Map(_ => held).MapFail(error => {
            held.Dispose();
            return error;
        });
    }

    // --- [VIEWPORTS]

    public IO<T> Within<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => IO.env.Bind(scope => Viewports.With(doc, target, row =>
            from held in use(() => new ViewportInfo(row.Viewport))
            from projection in use(IO.lift(Projection))
            from applied in IO.lift(CameraPose.Applied(row.Viewport, projection))
            from value in body.Scoped(scope).Ensuring(IO.lift(() => CameraPose.Applied(row.Viewport, held)))
            select value));
}
