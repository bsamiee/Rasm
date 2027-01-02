using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record Shutter {
    public static Shutter Instant { get; } = new() { Seconds = NodaTime.Duration.Zero, ReadoutDown = NodaTime.Duration.Zero };

    internal double Read => double.Abs(ReadoutAcross.TotalSeconds) + double.Abs(ReadoutDown.TotalSeconds);
}

public sealed partial record Iris {
    public float Circumradius => CameraTypes.imaging_iris_circumradius(Blades, Roundness);
    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    public static ImmutableArray<Vector2> Quadrature(int order = 16) {
        GaussLegendreRule rule = new(-1d, 1d, order);
        return [.. rule.Abscissas.Zip(rule.Weights, static (place, weight) => new Vector2((float)place, (float)weight))];
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ViewWindow {
    public Vector2 Center { get; }
    public Vector2 Size { get; }

    public static Fin<ViewWindow> Centered(float width, PixelExtent extent) => Validated(Vector2.Zero, new(width, width * ((float)extent.Height / extent.Width)));

    public Fin<ViewWindow> Raised(float height) => Validated(Center + new Vector2(0f, height), Size);

    internal ViewWindow Scaled(Vector2 scale) => new(Center * scale, Size * scale);

    [MethodShape]
    public static Fin<ViewWindow> Validated(Vector2 center, Vector2 size)
        => Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center) & Vector2.IsFinite(size) & Vector2.GreaterThan(size, Vector2.Zero)), ImagingReason.Range, (center, size))
            .Map(_ => new ViewWindow(center, size));
}

public sealed partial record LensFocus {
    public Fin<LensFocus> Focusing
        => Fault.Unless(
                FocalLength > UnitsNet.Length.Zero && Distance > FocalLength && QuantityValue.IsFinite(Distance.Value) && FNumber is > 0f and < float.PositiveInfinity,
                ImagingReason.Range, this)
            .Map(_ => this);

    public imaging_lens_focus Parameters() => new() {
        focal_length = (float)FocalLength.Meters, f_number = FNumber, sensor_height = (float)SensorHeight.Meters, distance = (float)Distance.Meters,
        tilt = new Vector2((float)TiltAcross.Radians, (float)TiltUp.Radians), curvature = (float)Curvature.InverseMeters,
    };

    public static Fin<LensFocus> Blurring(LensProjection view, UnitsNet.Length distance, double blur) {
        LensFocus open = new LensFocus { FocalLength = UnitsNet.Length.FromMeters(double.Min(0.05d, (double)distance.Meters / 8d)), Distance = distance, FNumber = 1f }.On(view);
        return (open with { FNumber = CameraTypes.imaging_lens_f_number(open.Parameters(), (float)blur) }).Focusing;
    }

    public LensFocus On(LensProjection view)
        => view is LensProjection.Orthographic ? this : this with { SensorHeight = UnitsNet.Length.FromMeters((double)FocalLength.Meters * view.Parameters().size.Y) };

    internal Fin<LensProjection> Projected(PixelExtent extent)
        => ViewWindow.Centered((float)(SensorHeight / FocalLength) * extent.Width / extent.Height, extent)
            .Map(LensProjection (window) => new LensProjection.Rectilinear(extent, window));

    public LensFocus Facing(Vector3 normal)
        => this with {
            TiltAcross = Angle.FromRadians(CameraTypes.imaging_lens_tilt(Parameters(), normal.X, normal.Z)),
            TiltUp = Angle.FromRadians(CameraTypes.imaging_lens_tilt(Parameters(), normal.Y, normal.Z)),
        };

    public LensFocus Pulled(LensFocus to, double share) {
        imaging_lens_focus pulled = CameraTypes.imaging_lens_pulled(Parameters(), to.Parameters(), (float)share);
        return new() {
            FocalLength = UnitsNet.Length.FromMeters(pulled.focal_length), FNumber = pulled.f_number, SensorHeight = UnitsNet.Length.FromMeters(pulled.sensor_height),
            Distance = UnitsNet.Length.FromMeters(pulled.distance), TiltAcross = Angle.FromRadians(pulled.tilt.X), TiltUp = Angle.FromRadians(pulled.tilt.Y),
            Curvature = ReciprocalLength.FromInverseMeters(pulled.curvature),
        };
    }

    public Vector2 Breathing(double squeeze = 1d) => CameraTypes.imaging_lens_breathing(Parameters(), (float)squeeze);

    public Fin<ShortSideLength> Ring(double height = 1d) => Focusing.Bind(focus => ShortSideLength.Validated(StarTypes.imaging_diffraction_radius(focus.Parameters(), (float)height)));

    public double Exposed(Exposure exposure, double squeeze = 1d)
        => CameraTypes.imaging_lens_exposed(new imaging_lens {
            focus = Parameters(), pupil = new imaging_lens_pupil { iris = new imaging_iris { squeeze = (float)squeeze } },
            exposure = new imaging_exposure {
                shutter = new imaging_shutter { seconds = (float)exposure.Shutter.Seconds.TotalSeconds, opening = exposure.Shutter.Opening, closing = exposure.Shutter.Closing },
                sensitivity = exposure.Sensitivity, transmission = exposure.Transmission,
            },
        });
}

public sealed partial record Lens {
    public Lens Stopped(float number) => this with { Focus = Focus with { FNumber = number }, Widest = Widest > 0f ? Widest : Focus.FNumber };

    public Fin<Diffraction> Star() => Focus.Focusing.Map(_ => Diffraction.Default with { Lens = this });
}

public sealed partial record Diffraction {
    public Option<Lens> Lens { get; init; }
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class LensDistortion {
    public double K1 { get; }
    public double K2 { get; }
    public double P1 { get; }
    public double P2 { get; }
    public double K3 { get; }

    internal shading_camera_distortion Parameters()
        => ShadingTypes.shading_camera_folding(new shading_camera_distortion { k1 = (float)K1, k2 = (float)K2, p1 = (float)P1, p2 = (float)P2, k3 = (float)K3 });

    [MethodShape]
    public static Fin<LensDistortion> Validated(double k1, double k2, double p1, double p2, double k3)
        => TryCreate(k1, k2, p1, p2, k3, out LensDistortion? lens, out Fault<ImagingReason>? fault) ? lens : fault;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref double k1, ref double k2, ref double p1, ref double p2, ref double k3)
        => validationError = TensorPrimitives.IsFiniteAll([(float)k1, (float)k2, (float)p1, (float)p2, (float)k3]) ? null : Fault.Of(ImagingReason.Range, (k1, k2, p1, p2, k3));
}

public sealed record Camera(Matrix4x4 ViewToWorld, LensProjection Lens, Option<LensFocus> Focus) {
    internal Quaternion Orientation => Quaternion.Normalize(Quaternion.CreateFromRotationMatrix(ViewToWorld));
    public Option<LensProjection.Rectilinear> Rectilinear => Lens is LensProjection.Rectilinear rectilinear ? Some(rectilinear) : None;

    public Fin<Matrix4x4> WorldToView
        => Matrix4x4.Invert(ViewToWorld, out Matrix4x4 inverse)
            && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.Range, ViewToWorld);

    internal Quaternion Turned(Camera other) => Quaternion.Concatenate(other.Orientation, Quaternion.Conjugate(Orientation));

    public Fin<Camera> Pulled(LensFocus to, double share, double squeeze = 1d)
        => from held in Focus.ToFin(Fault.Of(ImagingReason.Missing, this))
           let pulled = held.Pulled(to, share)
           let scale = pulled.Breathing(squeeze) / held.Breathing(squeeze) * (float)((double)held.FocalLength.Meters / (double)pulled.FocalLength.Meters)
           let lens = Lens.Parameters()
           from window in ViewWindow.Validated(lens.center * scale, lens.size * scale)
           select this with { Lens = Lens is LensProjection.Orthographic ? Lens : Lens.Framed(Lens.Extent, window), Focus = pulled };

    internal Fin<Camera> Around(PixelExtent whole, Point origin) {
        shading_camera_lens entire = ShadingTypes.shading_camera_part(
            new shading_camera_view { camera = new shading_camera_pose { lens = Lens.Parameters() } },
            new Vector4(-origin.X, -origin.Y, whole.Width, whole.Height), (uint)whole.Width, (uint)whole.Height).camera.lens;
        return ViewWindow.Validated(entire.center, entire.size).Map(window => this with { Lens = Lens.Framed(whole, window) });
    }
}

public sealed partial record SensorCapture : IEffect<SensorCapture> {
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Option<PlaneRole> InfraredPlane { get; init; }
    public Option<PlaneRole> LampPlane { get; init; }

    private bool Flickers => Flicker.Depth != Vector3.Zero && Flicker.Frequency > Frequency.Zero;
    public EffectNeeds Needs => (Flickers ? Clock.Needs : Clock.Reseeding) with { Guides = InfraredPlane.ToSeq() + LampPlane.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reach(Exposed(context) with { Columns = Sensor.Smear > 0f ? Some<Picture>(new Picture.Frame()) : None });

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from infrared in InfraredPlane.Traverse(context.Required).As()
           from lamp in LampPlane.Traverse(context.Required).As()
           from columns in context.Window.Filter(_ => Sensor.Smear > 0f).Traverse(_ => context.Entire(input)
               .Map(Picture (whole) => new Picture.Filtered(whole.Input, Exposed(whole.Context) with { Result = SensorResult.Columns }))).As()
           select Some<EffectResult>(new Picture.Filtered(input, Exposed(context) with { Infrared = infrared, Lamp = lamp, Columns = columns }));

    private CaptureFilter Exposed(EffectContext context) {
        (NodaTime.Duration time, _, uint period) = Clock.At(context);
        return new(Flickers ? this with { Flicker = Flicker with { Start = Flicker.Start + time } } : this, context.Seeded(Seed, period), context.Working) { Window = context.Window };
    }
}

public sealed record CaptureFilter(SensorCapture Camera, HashSeed Frame, Gamut Working) : ImageFilter {
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Infrared { get; init; }
    public Option<Picture> Lamp { get; init; }
    public Option<Picture> Columns { get; init; }
    public SensorResult Result { get; init; } = SensorResult.Picture;

    internal bool Measures => Result == SensorResult.Raw || Result == SensorResult.Columns;
}

[SmartEnum]
public sealed partial class SensorResult {
    public static readonly SensorResult Picture = new();
    public static readonly SensorResult Raw = new();
    public static readonly SensorResult Developed = new();
    public static readonly SensorResult Columns = new();
}
