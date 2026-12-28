using System.ComponentModel;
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

    [Description("Time between this frame and the one before it")]
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(1d / 24d);

    public ShortSideLength MaximumRadius { get; init; } = ShortSideLength.Create(0.06f);
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    [Range(1, 256)] public int Taps { get; init; } = 24;

    [Description("Camera pan used when the render has no previous camera")]
    public Angle Pan { get; init; } = Angle.FromDegrees(1.5);

    [Description("Camera tilt used when the render has no previous camera")]
    public Angle Tilt { get; init; } = Angle.Zero;

    [Description("Camera travel in local meters when the render has no previous camera")]
    public Vector3 Travel { get; init; }

    [Description("Seed of the noise between the moments of the exposure")]
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Moving => (Shutter.Seconds != NodaTime.Duration.Zero || Shutter.Read > 0d) && Taps is not 1 && (float)MaximumRadius > 0f;

    public EffectNeeds Needs => Moving ? Clock.Reseeding with { Guides = [PlaneRole.Depth] } : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context)
        => from blurred in Exposed(new Picture.Frame(), context).ToOption()
           from reach in blurred.Match(Some: blur => context.Reads.Bind(reads => reads(blur).ToOption()), None: static () => Some(new EffectReach(0)))
           select reach;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Exposed(input, context).Map(blurred => blurred.Map(context.Replacement));

    private Fin<Option<MotionBlur>> Exposed(Picture input, EffectContext context)
        => !Moving
            ? Option<MotionBlur>.None
            : from camera in context.View
              from whole in context.WholeView
              let previous = context.PreviousCamera.IfNone(() => camera with {
                  ViewToWorld = Matrix4x4.CreateFromYawPitchRoll((float)Pan.Radians, (float)Tilt.Radians, 0f)
                      * Matrix4x4.CreateTranslation(Travel) * camera.ViewToWorld,
              })
              from valid in Fault.Unless(float.IsFinite(previous.ViewToWorld.GetDeterminant()), ImagingReason.Range, this)
              let turned = whole.Rectilinear.Filter(static lens => lens.Distortion.IsNone).Map(lens => (Lens: lens, Turn: camera.Turned(previous)))
              let unturned = turned.IsSome ? previous with { ViewToWorld = camera.ViewToWorld with { Translation = previous.ViewToWorld.Translation } } : previous
              from depth in camera == unturned ? Option<Picture>.None : context.Required(PlaneRole.Depth).Map(static plane => Some(plane))
              select camera == previous
                  ? Option<MotionBlur>.None
                  : new MotionBlur(input, Shutter, -Interval, MaximumRadius, Taps) {
                      Window = context.Window, Motion = depth.Map(plane => context.Generated(new CameraVelocity(plane, camera, unturned))), Turned = turned, Depth = depth,
                      Discontinuity = (float)Discontinuity.Meters, Seed = context.Seeded(Seed, Clock.At(context).Period),
                  };
}

[Description("Exposure of a picture over the motion of each point and the turn of the camera")]
public sealed record MotionBlur(
    Picture Picture, Shutter Shutter,
    [property: Description("Time from the picture to the one its motion and turn lead to, below 0 for an earlier one")] NodaTime.Duration Interval,
    [property: Description("Farthest a point is followed from its pictured place")] ShortSideLength Radius, int Taps) : PictureGenerator {
    [Description("Pixels each point moves in that time, with trust from 0 to 1, as Velocity and Flow measure them. The turn stays out of them")]
    public Option<Picture> Motion { get; init; }

    [Description("Turn of the camera in that time, which takes its directions then to those of the picture")]
    public Option<(LensProjection.Rectilinear Lens, Quaternion Turn)> Turned { get; init; }

    [Description("Meters to the surface of each pixel, which sorts what hides what")]
    public Option<Picture> Depth { get; init; }

    [Description("Picture this made of what the scene hides, which fills the places moving things leave")]
    public Option<Picture> Behind { get; init; }

    [Description("Meters between surfaces that hide one another")]
    public float Discontinuity { get; init; } = 1f;

    [Description("Noise between the moments, another draw of it for another frame")]
    public HashSeed Seed { get; init; }

    [Description("Size of the whole picture and the first pixel of this part in it. The turning lens is that of the whole")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
