using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NoiseSequence {
    FilmGrain = (int)metal_seed_stream.film_grain,
    SensorNoise = (int)metal_seed_stream.sensor_noise,
    VideoSync = (int)metal_seed_stream.video_sync,
    Glitch = (int)metal_seed_stream.glitch,
    Mosaic = (int)metal_seed_stream.mosaic,
    GlyphCells = (int)metal_seed_stream.glyph_cells,
    FilmMarks = (int)metal_seed_stream.film_marks,
    FilmFlicker = (int)metal_seed_stream.film_flicker,
    WaveWarp = (int)metal_seed_stream.wave_warp,
    Turbulence = (int)metal_seed_stream.turbulence,
    Glass = (int)metal_seed_stream.glass,
    CameraShake = (int)metal_seed_stream.camera_shake,
    NoiseTexture = (int)metal_seed_stream.noise_texture,
    Fog = (int)metal_seed_stream.fog,
    Starfield = (int)metal_seed_stream.starfield,
    ParticleField = (int)metal_seed_stream.particle_field,
    Shapes = (int)metal_seed_stream.shapes,
    Lightning = (int)metal_seed_stream.lightning,
    Grid = (int)metal_seed_stream.grid,
    LensFlare = (int)metal_seed_stream.lens_flare,
    LightRays = (int)metal_seed_stream.light_rays,
    StarGlare = (int)metal_seed_stream.star_glare,
    FilmWeave = (int)metal_seed_stream.film_weave,
    VideoNoise = (int)metal_seed_stream.video_noise,
    VideoSnow = (int)metal_seed_stream.video_snow,
    Coverage = (int)metal_seed_stream.coverage,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectContext(PixelExtent Extent, Gamut Working, DisplayDevice Display) {

    // --- [FACTS]

    private static readonly Func<int, GaussLegendreRule> s_rules = memoUnsafe(static (int count) => new GaussLegendreRule(0d, 1d, count));

    public Transfer Signal { get; init; } = new Transfer.Linear();
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<OutputDepth> Depth { get; init; }
    public double Exposure { get; init; }
    public Option<Camera> Camera { get; init; }
    public Option<Camera> PreviousCamera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public HashMap<Guid, ushort> Owners { get; init; }
    public Option<PixelPass> Subject { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public HashMap<GuideRole, PixelPass> Guides { get; init; }
    public Option<(PixelPass Pass, ColorEncoding Encoding)> SourceColor { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public int Samples { get; init; } = 32;
    public bool Rendering { get; init; }

    public bool DisplayReferred { get; init; }
    public bool Formed => DisplayReferred || Signal is not Transfer.Linear;
    public ColorEncoding Encoding => new(Working, Signal);
    public GaussLegendreRule Integration => s_rules(Samples);

    // --- [READS]

    public Option<PixelPass> Guide(GuideRole role) => Guides.Find(role);

    internal Fin<PixelPass> Required(GuideRole role) => Guide(role).ToFin(Fault.Of(ImagingReason.Missing, role));

    internal Fin<Camera> View => Camera.ToFin(Fault.Of(ImagingReason.Missing, nameof(Camera)));

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<ColorTransform> Lut(string path) => Luts.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<Vector4> Light(Guid light) => Lights.Bind(held => held.Lights.Find(light)).ToFin(Fault.Of(ImagingReason.Missing, light));

    // --- [VARIATION]

    public Fin<VaryingNumber> Varied(PixelPass input, Varying<float> number)
        => number.Follows.Traverse(coverage => coverage.Plane(input, this)).As().Map(plane => new VaryingNumber(number.Value, number.Least, plane.Flatten()));

    internal Fin<VaryingNumber> Varied(PixelPass input, Varying<ShortSideLength> length) => Varied(input, length.Map(size => (float)size.Pixels(Extent)));

    public Fin<PointScatter> Scattered(PixelPass input, Scatter scatter, NoiseSequence sequence, NodaTime.Duration time, float reach = 1f, uint period = 0u)
        => from count in Fault.Unless(scatter.Levels is >= 1 and <= 32 && scatter.Spacing > 0f && reach is >= 0f and < float.PositiveInfinity,
               ImagingReason.Range, (scatter.Levels, scatter.Spacing, reach))
           from distribution in Fault.Unless(scatter.Evenness is >= 0f and <= 1f && scatter.Density.Value is >= 0f and <= 1f,
               ImagingReason.Range, (scatter.Evenness, scatter.Density.Value))
           from lifetime in Fault.Unless(scatter.Life.ForAll(life => life >= NodaTime.Duration.Zero && scatter.Onset is >= 0f and <= 1f),
               ImagingReason.Range, (scatter.Life, scatter.Onset))
           from size in Varied(input, scatter.Size.Map(static side => (float)side))
           from density in Varied(input, scatter.DensityAt(Extent))
           from gain in Varied(input, scatter.Brightness.Map(float.Exp2))
           let placed = new PointScatter(
               density, size, gain, scatter.Spacing, scatter.Evenness, scatter.Growth, scatter.Rise, scatter.Levels,
                   scatter.Life.Map(static life => life.TotalSeconds).IfNone(0d), time.TotalSeconds,
               scatter.Density.Needs.Time ? 0.1f : 0f, HashSeed.Of(sequence, scatter.Seed, period)) { Onset = scatter.Onset }
           from fit in Fault.Unless(
               placed.Largest(0) * reach <= 2d * placed.Spacing && placed.Largest(placed.Levels - 1) * reach <= double.ScaleB(placed.Spacing, placed.Levels),
               ImagingReason.Range, (scatter.Size.Value, scatter.Spacing, scatter.Levels, reach))
           from light in Fault.Unless(float.IsFinite(placed.Rise) && float.IsFinite(gain.Value * float.Exp2(float.Max(0f, placed.Rise) * placed.Levels)),
               ImagingReason.Range, (scatter.Brightness.Value, scatter.Rise, scatter.Levels))
           select placed;

    // --- [LAYERS]

    internal PixelPass Field(ProceduralField field) => new PixelPass.Generated(Extent, field);

    internal EffectResult Layer(ProceduralField field, Func<PixelPass, PixelPass>? finish = null) {
        PixelPass generated = Field(field);
        PixelPass pass = finish?.Invoke(generated) ?? generated;
        return field switch {
            ProceduralField.Rays or ProceduralField.Flare or Finishing.Leak
                or ProceduralField.Starfield { Settings.SkyExposure: 0f }
                or ProceduralField.Particles { Covering: false }
                or ProceduralField.NoiseLayer { Glow.IsSome: true, Flame.IsNone: true } => new EffectResult.Light(pass),
            ProceduralField.RampGradient or ProceduralField.CornerColors or ProceduralField.ColorFieldLayer or ProceduralField.Stripes or ProceduralField.Grid
                or ProceduralField.Starfield or ProceduralField.Particles or ProceduralField.NoiseLayer
                or Drafting.SurfaceMarks or Drafting.Bands => new EffectResult.Layer(pass),
            Matching or Enhancement or Reprojection or Shading
                or Finishing.Debanding or Finishing.Antialiasing or Finishing.EncodeGain or Finishing.DecodeGain or Finishing.Engraving
                or ProceduralField.Normals or ProceduralField.Tiled or ProceduralField.Spectral or ProceduralField.Distance or ProceduralField.Focus
                or ProceduralField.ScatterCoverage or ProceduralField.Spread or ProceduralField.Surface or ProceduralField.Glyphs or ProceduralField.Noise
                or ProceduralField.STMap or ProceduralField.DepthMeters or ProceduralField.UnitNormals or ProceduralField.SkyProfile or ProceduralField.SkyKey
                or ProceduralField.LevelKey or ProceduralField.GeometryKey
                or ProceduralField.Peaks or ProceduralField.Fog or ProceduralField.CellMeans or ProceduralField.MosaicCells or ProceduralField.MosaicSites
                or ProceduralField.Halftone or ProceduralField.GlyphTiles or ProceduralField.ReferenceScene or ProceduralField.ShapeLayer or ProceduralField.ShapeCopies
                or ProceduralField.Bolt or ProceduralField.GlitchOffsets or ProceduralField.GlitchCorruption or ProceduralField.VideoSync => pass,
        };
    }

    // --- [DISPLAYS]

    public EffectContext Shown(DisplayDevice display)
        => this with { Display = display, Working = display.Encoding.Gamut, Signal = display.Encoding.Transfer, DisplayReferred = true };

    // --- [COLORS]

    public SignalLight Encoded(Unicolour color) => new(Working.Linear(color), Signal.Encode);

    public Fin<RampTable> Ramp(ColorRamp ramp) => RampTable.Of(ramp, Working, RampSampling.Endpoint);

    public PixelPass Diffused(PixelPass layer, PixelPass input, Option<ShortSideLength> radius)
        => radius.Fold(layer, (held, reach) => held.Times(new PixelPass.Filtered(input.Straight, new ImageFilter.Gaussian(reach.Pixels(Extent) / 3d, WrapMode.Clamp))));

    internal Fin<Option<EffectResult>> Spread(
        PixelPass input, Coverage source, float strength, float threshold, float knee, Func<PixelPass, PixelExtent, Fin<PixelPass>> scatter, double radius = 0d) {
        int step = source.Layers.IsEmpty ? 1 : int.Clamp(int.CreateSaturating(radius / 2d), 1, int.Max(1, Extent.ShortSide / 2));
        return strength switch {
            0f => Option<EffectResult>.None,
            _ when strength is not (>= 0f and <= 1f) || threshold is not (>= 0f and < float.PositiveInfinity) || knee is not (>= 0f and < float.PositiveInfinity)
                => Fault.Of(ImagingReason.Range, (strength, threshold, knee)),
            _ => from size in PixelExtent.Validated(Extent.Width / step, Extent.Height / step)
                 from masks in source.Masks(input, this)
                 let bright = Glare.Bright(input, threshold, knee, masks)
                 let sampled = size == Extent ? bright : new PixelPass.Filtered(bright, new ImageFilter.Scale(size, Sampling.Lanczos))
                 from light in scatter(sampled, size)
                 let spread = size == Extent && masks.IsEmpty && threshold is 0f && knee is 0f
                     ? light.WithAlpha(input)
                     : new PixelPass.Filtered(input, new ImageFilter.Residual(bright, light))
                 select BlendingMode.Normal.Mixed(input, spread, strength, []).Map(static EffectResult (mixed) => mixed),
        };
    }

    public Fin<PixelPass> Table(Seq<Unicolour> colors) => PixelPass.Table([.. colors.Map(Working.Linear)]).Map(straight => new PixelPass.Point(straight.Opaque, Signal.Encode).WithAlpha(straight));

    public Fin<PixelPass> Associated(ImmutableArray<Vector4> lights)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Working, new Transfer.Linear())))
            .Map(PixelPass (row) => new PixelPass.Point(PixelPass.Of(row), Signal.Encode));
}

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    private static readonly Int128 s_wrap = NodaTime.Duration.FromSeconds(1 << 14).ToInt128Nanoseconds();

    [Description("Time held at each sample. Omit to run continuously with one seed")]
    public Option<Hold> Hold { get; init; }

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    internal EffectNeeds Reseeding => Hold.IsSome ? Needs : EffectNeeds.None;

    public (NodaTime.Duration Time, NodaTime.Duration Held, uint Period) At(EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % s_wrap);
        (NodaTime.Duration held, uint period) = Hold.Map(hold => hold.At(time)).IfNone((time, 0u));
        return (time, held, period);
    }
}

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public (NodaTime.Duration Held, uint Period) At(NodaTime.Duration time) {
        Int128 interval = _value.ToInt128Nanoseconds();
        (Int128 quotient, Int128 remainder) = Int128.DivRem(time.ToInt128Nanoseconds(), interval);
        Int128 period = remainder < 0 ? quotient - 1 : quotient;
        return (NodaTime.Duration.FromNanoseconds(interval * period), uint.CreateTruncating(period));
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
