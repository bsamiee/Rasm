using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CameraMotionBlur : IEffect<CameraMotionBlur>, IDomains<CameraMotionBlur> {
    public static Seq<DomainRule<CameraMotionBlur>> Domains { get; } = [
        DomainRule.Of(static (CameraMotionBlur state) => state.Interval, static _ => new Scale(new Notation.Time(NodaTime.Duration.FromMilliseconds(1))).Above(0d)),
        DomainRule.Of(static (CameraMotionBlur state) => state.Pan, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Tilt, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Discontinuity, static _ => Scale.Length.Above(0d)),
    ];

    public static CameraMotionBlur Default { get; } = new();

    public ShutterCurve Shutter { get; init; } = new(NodaTime.Duration.FromSeconds(1d / 48d));

    [Description("Time between this frame and the one before it")]
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(1d / 24d);

    [Description("Seconds from the first column and row to the last, as a rolling shutter reads them")]
    public Vector2 Readout { get; init; }

    public ShortSideLength MaximumRadius { get; init; } = ShortSideLength.Create(0.06f);
    public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    [Range(1, 256)] public int Taps { get; init; } = 24;
    [Range(1, 64)] public int Tile { get; init; } = 8;

    [Description("Camera pan used when the render has no previous camera")]
    public Angle Pan { get; init; } = Angle.FromDegrees(1.5);

    [Description("Camera tilt used when the render has no previous camera")]
    public Angle Tilt { get; init; } = Angle.Zero;

    [Description("Camera travel in local meters when the render has no previous camera")]
    public Vector3 Travel { get; init; }

    private bool Moving => (Shutter.Exposure != NodaTime.Duration.Zero || Readout != Vector2.Zero) && Taps is not 1 && (float)MaximumRadius > 0f;

    public EffectNeeds Needs => Moving ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !Moving
            ? Option<EffectResult>.None
            : from camera in context.View
              let previous = context.PreviousCamera.IfNone(() => camera with {
                  ViewToWorld = Matrix4x4.CreateFromYawPitchRoll((float)Pan.Radians, (float)Tilt.Radians, 0f)
                      * Matrix4x4.CreateTranslation(Travel) * camera.ViewToWorld,
              })
              from valid in Fault.Unless(float.IsFinite(previous.ViewToWorld.GetDeterminant()), ImagingReason.Range, this)
              from effect in camera == previous
                  ? Option<EffectResult>.None
                  : context.Required(GuideRole.Depth).Map(depth => Some(context.Replacement(
                      new Reprojection.Blur(input, context.Field(new Reprojection.Velocity(depth, camera, previous)), Shutter, Interval, MaximumRadius, Taps, Tile) {
                          Depth = depth, Discontinuity = (float)Discontinuity.Meters, Readout = Readout,
                      })))
              select effect;
}
