using System.ComponentModel;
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
    [Description("No time at all, for a picture that is not exposed over its motion")]
    public static Shutter Instant { get; } = new() { Seconds = NodaTime.Duration.Zero, ReadoutDown = NodaTime.Duration.Zero };

    [Description("Seconds from the first pixel read to the last")]
    internal double Read => double.Abs(ReadoutAcross.TotalSeconds) + double.Abs(ReadoutDown.TotalSeconds);
}

public sealed partial record Iris {
    public static ImmutableArray<Vector2> Quadrature { get; } = [.. new GaussLegendreRule(-1d, 1d, 16) switch {
        var rule => rule.Abscissas.Zip(rule.Weights, static (place, weight) => new Vector2((float)place, (float)weight)),
    }];

    [Description("Distance from the middle to a corner, where 1 is the radius of a blur")]
    public float Circumradius => CameraTypes.imaging_iris_circumradius(Blades, Roundness);

    public double Reach => Circumradius / double.Min(Squeeze, 1d);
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
    [Description("The same lens, or a fault where it cannot focus there")]
    public Fin<LensFocus> Focusing
        => Fault.Unless(
                FocalLength > UnitsNet.Length.Zero && Distance > FocalLength && QuantityValue.IsFinite(Distance.Value) && FNumber is > 0f and < float.PositiveInfinity,
                ImagingReason.Range, this)
            .Map(_ => this);

    [Description("As a shader reads it")]
    public imaging_lens_focus Parameters() => new() {
        focal_length = (float)FocalLength.Meters, f_number = FNumber, sensor_height = (float)SensorHeight.Meters, distance = (float)Distance.Meters,
        tilt = new Vector2((float)TiltAcross.Radians, (float)TiltUp.Radians), curvature = (float)Curvature.InverseMeters,
    };

    [Description("Lens that blurs what is far away by this share of the picture's height")]
    public static Fin<LensFocus> Blurring(LensProjection view, UnitsNet.Length distance, double blur) {
        LensFocus open = new LensFocus { FocalLength = UnitsNet.Length.FromMeters(double.Min(0.05d, (double)distance.Meters / 8d)), Distance = distance, FNumber = 1f }.On(view);
        return (open with { FNumber = CameraTypes.imaging_lens_f_number(open.Parameters(), (float)blur) }).Focusing;
    }

    [Description("The same focus over the sensor a view looks through")]
    public LensFocus On(LensProjection view)
        => this with { SensorHeight = UnitsNet.Length.FromMeters((double)FocalLength.Meters * (view is LensProjection.Rectilinear flat ? flat.Window.Size.Y : 1d)) };

    [Description("The same focus with the lens turned until a plane is sharp, its normal toward the right, the top and the camera")]
    public LensFocus Facing(Vector3 normal)
        => this with {
            TiltAcross = Angle.FromRadians(CameraTypes.imaging_lens_tilt(Parameters(), normal.X, normal.Z)),
            TiltUp = Angle.FromRadians(CameraTypes.imaging_lens_tilt(Parameters(), normal.Y, normal.Z)),
        };

    [Description("Lens a share of the way through a pull, its distance even with the turn of the ring and its opening even in stops")]
    public LensFocus Pulled(LensFocus to, double share) {
        imaging_lens_focus pulled = CameraTypes.imaging_lens_pulled(Parameters(), to.Parameters(), (float)share);
        return new() {
            FocalLength = UnitsNet.Length.FromMeters(pulled.focal_length), FNumber = pulled.f_number, SensorHeight = UnitsNet.Length.FromMeters(pulled.sensor_height),
            Distance = UnitsNet.Length.FromMeters(pulled.distance), TiltAcross = Angle.FromRadians(pulled.tilt.X), TiltUp = Angle.FromRadians(pulled.tilt.Y),
            Curvature = ReciprocalLength.FromInverseMeters(pulled.curvature),
        };
    }

    [Description("Width and height of the view at this focus over those at infinity. An anamorphic lens breathes less across")]
    public Vector2 Breathing(double squeeze = 1d) => CameraTypes.imaging_lens_breathing(Parameters(), (float)squeeze);

    [Description("Distance to the first dark ring of a star, for a picture so many of its shorter sides high. It grows as the lens closes")]
    public Fin<ShortSideLength> Ring(double height = 1d) => Focusing.Bind(focus => ShortSideLength.Validated(StarTypes.imaging_diffraction_radius(focus.Parameters(), (float)height)));

    [Description("Picture value of a surface of 1 cd/m2, where the metered gray is 0.18")]
    public double Exposed(Exposure exposure, double squeeze = 1d)
        => CameraTypes.imaging_lens_exposed(new Shading.Lens {
            focus = Parameters(), pupil = new imaging_lens_pupil { iris = new imaging_iris { squeeze = (float)squeeze } },
            exposure = new imaging_exposure {
                shutter = new imaging_shutter { seconds = (float)exposure.Shutter.Seconds.TotalSeconds, opening = exposure.Shutter.Opening, closing = exposure.Shutter.Closing },
                sensitivity = exposure.Sensitivity, transmission = exposure.Transmission,
            },
        });
}

public sealed partial record Lens {
    [Description("This lens closed to another f-number. Its opening and its glass stay as stated for its widest one, and whatever is drawn through it lets them follow")]
    public Lens Stopped(float number) => this with { Focus = Focus with { FNumber = number }, Widest = Widest > 0f ? Widest : Focus.FNumber };

    [Description("Star a light in focus becomes behind this lens, which follows its f-number")]
    public Fin<Diffraction> Star() => Focus.Focusing.Map(_ => Diffraction.Default with { Lens = this });
}

public sealed partial record Diffraction {
    [Description("Lens the light came through. Its opening, its glass and its f-number make the star, in place of the opening, the glass and the radius stated here")]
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

    [MethodShape]
    public static Fin<LensDistortion> Validated(double k1, double k2, double p1, double p2, double k3)
        => TryCreate(k1, k2, p1, p2, k3, out LensDistortion? lens, out Fault<ImagingReason>? fault) ? lens : fault;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref double k1, ref double k2, ref double p1, ref double p2, ref double k3)
        => validationError = TensorPrimitives.IsFiniteAll([(float)k1, (float)k2, (float)p1, (float)p2, (float)k3]) ? null : Fault.Of(ImagingReason.Range, (k1, k2, p1, p2, k3));
}

public sealed record Camera(Matrix4x4 ViewToWorld, LensProjection Lens, Option<LensFocus> Focus) {
    internal Quaternion Orientation => Quaternion.Normalize(Quaternion.CreateFromRotationMatrix(ViewToWorld));

    internal Quaternion Turned(Camera other) => Quaternion.Concatenate(other.Orientation, Quaternion.Conjugate(Orientation));

    [Description("Camera a share of the way through a pull of its focus, whose view breathes and zooms with the lens")]
    public Fin<Camera> Pulled(LensFocus to, double share, double squeeze = 1d)
        => from held in Focus.ToFin(Fault.Of(ImagingReason.Missing, this))
           let pulled = held.Pulled(to, share)
           let scale = pulled.Breathing(squeeze) / held.Breathing(squeeze) * (float)((double)held.FocalLength.Meters / (double)pulled.FocalLength.Meters)
           select this with { Lens = Rectilinear.Map(LensProjection (flat) => flat with { Window = flat.Window.Scaled(scale) }).IfNone(Lens), Focus = pulled };

    [Description("Camera of a larger picture, of which this one shows the part from a pixel on")]
    internal Fin<Camera> Around(PixelExtent whole, Point origin) {
        return Lens switch {
            LensProjection.Rectilinear flat => Placed(flat.Window).Map(window => this with { Lens = new LensProjection.Rectilinear(whole, window, flat.Distortion) }),
            LensProjection.Orthographic flat => Placed(flat.Window).Map(window => this with { Lens = new LensProjection.Orthographic(whole, window) }),
            _ => Fault.Of(ImagingReason.Unsupported, Lens),
        };

        Fin<ViewWindow> Placed(ViewWindow part) {
            shading_camera_lens shown = new() { width = (uint)Lens.Extent.Width, height = (uint)Lens.Extent.Height, center = part.Center, size = part.Size };
            shading_camera_lens entire = ShadingTypes.shading_camera_part(
                new shading_camera_view { camera = new shading_camera_pose { lens = shown } }, new Vector4(-origin.X, -origin.Y, whole.Width, whole.Height), (uint)whole.Width, (uint)whole.Height).camera.lens;
            return ViewWindow.Validated(entire.center, entire.size);
        }
    }

    public Fin<Matrix4x4> WorldToView
        => Matrix4x4.Invert(ViewToWorld, out Matrix4x4 inverse)
            && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.Range, ViewToWorld);
    public Option<LensProjection.Rectilinear> Rectilinear => Lens is LensProjection.Rectilinear rectilinear ? Some(rectilinear) : None;
}

public sealed partial record SensorCapture : IEffect<SensorCapture> {
    [Description("Time that turns the lamp's flicker and draws new noise for each frame")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    [Description("Rendered plane of infrared light, in red. Without one the sensor assumes it from the color")]
    public Option<PlaneRole> InfraredPlane { get; init; }

    [Description("Rendered plane of what a flickering lamp lights. Without one all of the light flickers")]
    public Option<PlaneRole> LampPlane { get; init; }

    private bool Flickers => Flicker.Depth != Vector3.Zero && Flicker.Frequency > UnitsNet.Frequency.Zero;

    public EffectNeeds Needs => (Flickers ? Clock.Needs : Clock.Reseeding) with { Guides = InfraredPlane.ToSeq() + LampPlane.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => reads(Exposed(context) with { Columns = Sensor.Smear > 0f ? Some<Picture>(new Picture.Frame()) : None }).ToOption());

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
    [Description("Size of the whole picture and the first pixel of this part in it")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Infrared light on the sensor, in red")]
    public Option<Picture> Infrared { get; init; }
    [Description("Part of the light a flickering lamp gives")]
    public Option<Picture> Lamp { get; init; }
    [Description("Mean light of each column of the whole picture, which a smear lays over it, as this filter gives it of a small copy")]
    public Option<Picture> Columns { get; init; }
    public SensorResult Result { get; init; } = SensorResult.Picture;

    internal bool Measures => Result == SensorResult.Raw || Result == SensorResult.Columns;
}

[SmartEnum]
public sealed partial class SensorResult {
    [Description("The finished picture")] public static readonly SensorResult Picture = new();
    [Description("Share of full scale each sensel reads, below 0 where noise falls under black")] public static readonly SensorResult Raw = new();
    [Description("Linear light at the rows of the raw picture")] public static readonly SensorResult Developed = new();
    [Description("Mean light of each column, which a smear lays over the picture")] public static readonly SensorResult Columns = new();
}
