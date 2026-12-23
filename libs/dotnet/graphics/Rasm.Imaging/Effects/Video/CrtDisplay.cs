using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;

using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Effects.Warping;
namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CrtDisplay(
    PhosphorMask Mask,
    [property: Description("Width of one phosphor triad")] ShortSideLength Pitch,
    [property: Description("0 hides the phosphor mask, 1 shows it whole")] float MaskStrength,
    ScanLines Lines,
    bool Interlaced,
    [property: Description("Darkening between scan lines, 0 none, 1 full")] float ScanlineDepth,
    [property: Description("0 fills the screen, 0.5 collapses the picture to a line, 1 to a point")] float Collapse,
    [property: Description("Barrel distortion of curved glass")] float Curvature,
    [property: Description("0 crops the curved picture to fill the screen, 1 keeps the whole picture inside the glass")] float Framing) : IEffect<CrtDisplay>,
    IDomains<CrtDisplay> {
    public static Seq<DomainRule<CrtDisplay>> Domains { get; } = [
        DomainRule.Of(static (CrtDisplay state) => state.ScanlineDepth, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static CrtDisplay Default { get; } =
        new(PhosphorMask.SlotMask, ShortSideLength.Create(PixelExtent.Reference.Share(8d)), 0.22f, ScanLines.Create(480), Interlaced: false, 0.55f, 0f, 0f, 0f);

    public static CrtDisplay CathodeRayTube { get; } = Default with {
        Mask = PhosphorMask.ApertureGrille,
        Pitch = ShortSideLength.Create(PixelExtent.Reference.Share(3d)),
        MaskStrength = 0.7f,
        Lines = ScanLines.Create(240),
        ScanlineDepth = 0.5f,
        Glow = ShortSideLength.Create(PixelExtent.Reference.Share(6d)),
        Curvature = 0.05f,
    };

    public static CrtDisplay Scanlines { get; } = Default with { Lines = ScanLines.Create(120), MaskStrength = 0f, ScanlineDepth = 0.4f };

    [Description("Light lost in stops from one phosphor refresh to the next")]
    [Range(0f, 4f)]
    public float PhosphorFade { get; init; }

    [Description("Horizontal displacement of each color beam, in phosphor stripe widths")]
    public Vector3 Misalignment { get; init; }

    [Description("Spread of glow around lit phosphors")]
    public Option<ShortSideLength> Glow { get; init; }

    [Description("Weight of the near lobe of glow, its far lobe taking the rest")]
    public float GlowShare { get; init; } = 0.9f;

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Lit => MaskStrength is not 0f || ScanlineDepth is not 0f || Collapse is not 0f || PhosphorFade is not 0f;

    private Vector2 Scales => new(float.Clamp(2f - 2f * Collapse, 1f / Lines, 1f), float.Max(1f - 2f * Collapse, 1f / Lines));

    public EffectNeeds Needs => (ScanlineDepth is not 0f && Interlaced) || PhosphorFade is not 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Lit && Misalignment == Vector3.Zero && Glow.IsNone && Curvature is 0f ? Option<EffectResult>.None
            : from sized in Fault.Unless(
                  MaskStrength is >= 0f and <= 1f && ScanlineDepth is >= 0f and <= 1f && Collapse is >= 0f and <= 1f
                  && float.IsFinite(Curvature) && Framing is >= 0f and <= 1f && GlowShare is >= 0f and <= 1f
                  && ((!Lit && Misalignment == Vector3.Zero) || (Pitch > 0f && PhosphorFade is >= 0f and <= 4f && float.IsFinite(Misalignment.LengthSquared()))),
                  ImagingReason.Range, (Pitch, MaskStrength, ScanlineDepth, Collapse, PhosphorFade, Misalignment, Curvature, Framing, GlowShare))
              let collapsed = Collapse is 0f
                  ? input
                  : input.Through(new CoordinateMap.Planar(
                      Matrix3x2.CreateScale(Vector2.One / Scales, context.Extent.Point(UnitPoint.Center.Vector)), Sampling.Linear, (WrapMode.Black, WrapMode.Black)))
              from glowed in Glowed(Converged(collapsed, context.Extent), context.Extent)
              let rastered = Lit ? Rastered(glowed, context) : glowed
              from glassed in Curvature is 0f ? rastered : Glass(context.Extent).Map(glass => rastered.Through(glass))
              select Some<EffectResult>(glassed);

    private PixelPass Converged(PixelPass input, PixelExtent extent) {
        float stripe = (float)(Pitch.Pixels(extent) / 3d);
        return Misalignment == Vector3.Zero
            ? input
            : new PixelPass.Warped(input, [
                new WarpSample(
                    new CoordinateMap.Planar(Matrix3x2.CreateTranslation(Misalignment.X * stripe, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.UnitX),
                new WarpSample(
                    new CoordinateMap.Planar(Matrix3x2.CreateTranslation(Misalignment.Y * stripe, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)),
                    new Vector4(0f, 1f, 0f, 1f)),
                new WarpSample(
                    new CoordinateMap.Planar(Matrix3x2.CreateTranslation(Misalignment.Z * stripe, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.UnitZ),
            ]);
    }

    private Fin<PixelPass> Glowed(PixelPass collapsed, PixelExtent extent)
        => Glow.Map(glow => (float)glow.Pixels(extent))
            .Map(sigma => VideoSignal.Halation(collapsed, [(new Vector2(sigma), GlowShare), (new Vector2(float.Sqrt(17f), float.Sqrt(2f)) * sigma, 1f - GlowShare)]))
            .IfNone(collapsed);

    private PixelPass.Positional Rastered(PixelPass input, EffectContext context) {
        double time = Clock.At(context).Held.TotalSeconds;
        return new PixelPass.Positional(input, new PositionalOperation.Raster(
            Lines, Interlaced, Interlaced ? Television.Frame(time) : 0L, Scales, Mask, Pitch.Pixels(context.Extent), MaskStrength, ScanlineDepth,
            PhosphorFade, Television.Sweep(time), Misalignment));
    }

    private Fin<CoordinateMap> Glass(PixelExtent extent)
        => from window in ViewWindow.Centered(2f * extent.Width / int.Max(extent.Width, extent.Height), extent)
           from lens in LensDistortion.Validated(-Curvature, 0d, 0d, 0d, 0d)
           select new LensProfile(Dispersion: 0d, Fit: Framing) { Lens = lens, Resampling = Resampling.Default }.Map(new Projection.Rectilinear(extent, window));
}
