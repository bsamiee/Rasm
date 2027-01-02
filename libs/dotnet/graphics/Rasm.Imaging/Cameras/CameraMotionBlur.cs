using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CameraMotionBlur : IEffect<CameraMotionBlur>, IDomains<CameraMotionBlur> {
    public static Seq<DomainRule<CameraMotionBlur>> Domains { get; } = [
        DomainRule.Of(static (CameraMotionBlur state) => state.Interval, static _ => new Scale(new Notation.Time(NodaTime.Duration.FromMilliseconds(1))).Above(0d)),
    ];

    public static CameraMotionBlur Default { get; } = new();

    public Shutter Shutter { get; init; } = Shutter.Cine;
    public Option<NodaTime.Duration> Interval { get; init; }
    public ShortSideLength MaximumRadius { get; init; } = ShortSideLength.Create(0.06f);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);

    [Range(1, 256)] public int Taps { get; init; } = 24;

    public Angle Pan { get; init; } = Angle.FromDegrees(1.5);
    public Angle Tilt { get; init; } = Angle.Zero;
    public Angle Roll { get; init; } = Angle.Zero;
    public Vector3 Travel { get; init; }
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Moving => (Shutter.Seconds != NodaTime.Duration.Zero || Shutter.Read > 0d) && Taps is not 1 && (float)MaximumRadius > 0f;
    public EffectNeeds Needs => Moving ? Clock.Reseeding with { OptionalGuides = [PlaneRole.Depth], Shot = true } : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context)
        => Exposed(new Picture.Frame(), context).ToOption().Bind(blurred => blurred.Match(
            Some: blur => context.Reach(blur), None: static () => Some(new EffectReach(0))));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Exposed(input, context).Map(blurred => blurred.Map(EffectResult (blur) => context.Generated(blur)));

    private Fin<Option<MotionBlur>> Exposed(Picture input, EffectContext context)
        => !Moving
            ? Option<MotionBlur>.None
            : from camera in context.View
              from whole in context.WholeView
              let previous = context.PreviousCamera.IfNone(() => camera with {
                  ViewToWorld = Matrix4x4.CreateFromYawPitchRoll((float)Pan.Radians, (float)Tilt.Radians, (float)Roll.Radians)
                      * Matrix4x4.CreateTranslation(Travel) * camera.ViewToWorld,
              })
              from valid in Fault.Unless(float.IsFinite(previous.ViewToWorld.GetDeterminant()), ImagingReason.Range, this)
              let turned = whole.Rectilinear.Filter(static lens => lens.Distortion.IsNone).Map(lens => (Lens: lens, Turn: camera.Turned(previous)))
              let unturned = turned.IsSome ? previous with { ViewToWorld = camera.ViewToWorld with { Translation = previous.ViewToWorld.Translation } } : previous
              from depth in camera == unturned ? Option<Picture>.None : context.Required(PlaneRole.Depth).Map(static plane => Some(plane))
              select camera == previous
                  ? Option<MotionBlur>.None
                  : new MotionBlur(input, Shutter, -Interval.IfNone(() => NodaTime.Duration.FromSeconds(1d / context.Rate)), MaximumRadius, Taps) {
                      Window = context.Window, Motion = depth.Map(plane => context.Generated(new CameraVelocity(plane, camera, unturned))), Turned = turned, Depth = depth,
                      Discontinuity = (float)Discontinuity.Meters, Seed = context.Seeded(Seed, Clock.At(context).Period),
                  };
}

public sealed record MotionBlur(
    Picture Picture, Shutter Shutter,
    NodaTime.Duration Interval,
    ShortSideLength Radius, int Taps) : PictureGenerator {
    public Option<Picture> Motion { get; init; }
    public Option<(LensProjection.Rectilinear Lens, Quaternion Turn)> Turned { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<Picture> Behind { get; init; }
    public float Discontinuity { get; init; } = 1f;
    public HashSeed Seed { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
