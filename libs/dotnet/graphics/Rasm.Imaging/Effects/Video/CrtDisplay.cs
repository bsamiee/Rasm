using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CrtDisplay(
    PhosphorMask Mask,
    ShortSideLength Pitch,
    float MaskStrength,
    ScanLines Lines,
    bool Interlaced,
    float ScanlineDepth,
    [property: Description("0 fills the screen, 0.5 collapses the picture to a line, 1 to a point")] float Collapse,
    [property: Description("Barrel distortion of curved glass")] float Curvature,
    float Framing) : IEffect<CrtDisplay> {

    // --- [STATE]

    public static CrtDisplay Default { get; } =
        new(PhosphorMask.SlotMask, ShortSideLength.Of(8d, PixelExtent.Reference), 0.8f, ScanLines.Create(480), Interlaced: false, 1f, 0f, 0f, 0f);

    public static CrtDisplay CathodeRayTube { get; } = Default with {
        Mask = PhosphorMask.ApertureGrille,
        Pitch = ShortSideLength.Of(3d, PixelExtent.Reference),
        MaskStrength = 0.705394f,
        Lines = ScanLines.Create(240),
        ScanlineDepth = 0.5f,
        Glow = ShortSideLength.Of(6.4d, PixelExtent.Reference),
        Curvature = 0.0497677f,
    };

    public static CrtDisplay Scanlines { get; } = Default with { MaskStrength = 0f, ScanlineDepth = 0.4f };

    public Option<ShortSideLength> Glow { get; init; }

    [Description("Weight of the near lobe of glow, its far lobe taking the rest")]
    public float GlowShare { get; init; } = 0.890909f;

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Lit => MaskStrength is not 0f || ScanlineDepth is not 0f || Collapse is not 0f;

    private Vector2 Scales => new(float.Clamp(2f - 2f * Collapse, 1f / Lines, 1f), float.Max(1f - 2f * Collapse, 1f / Lines));

    public EffectNeeds Needs => Lit ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => !Lit && Glow.IsNone && Curvature is 0f ? Option<PixelPass>.None
            : from glowed in Glow.Map(glow => VideoSignal.Halation(Collapsed(input, context), Lobes(glow.Pixels(context.Extent)))).IfNone(() => Collapsed(input, context))
              let rastered = Lit ? Rastered(glowed, context) : glowed
              from glassed in Curvature is 0f ? rastered : Glass(context.Extent).Map(glass => rastered.Through(glass))
              select Some(glassed);

    private Seq<(Vector2 Sigma, float Weight)> Lobes(double sigma) => [(new Vector2((float)sigma), GlowShare), (new Vector2(float.Sqrt(17f), float.Sqrt(2f)) * (float)sigma, 1f - GlowShare)];

    private PixelPass Collapsed(PixelPass input, EffectContext context)
        => Collapse is 0f ? input
            : input.Through(new CoordinateMap.Planar(
                Matrix3x2.CreateScale(Vector2.One / Scales, context.Extent.Point(UnitPoint.Center.Vector)), Sampling.Linear, (WrapMode.Black, WrapMode.Black)));

    private PixelPass.Positional Rastered(PixelPass input, EffectContext context)
        => new(input, new PositionalOperation.Raster(
            Lines, Interlaced, Television.Frame((float)Clock.At(context).TotalSeconds), Scales, Mask, Pitch.Pixels(context.Extent), MaskStrength, ScanlineDepth));

    private Fin<CoordinateMap> Glass(PixelExtent extent)
        => from window in ViewWindow.Centered(2f * extent.Width / int.Max(extent.Width, extent.Height), extent)
           from lens in LensDistortion.Validated(-Curvature, 0d, 0d, 0d, 0d)
           select new LensProfile(0d, Framing) { Lens = lens, Resampling = Resampling.Default }.Map(new Projection.Rectilinear(extent, window));
}
