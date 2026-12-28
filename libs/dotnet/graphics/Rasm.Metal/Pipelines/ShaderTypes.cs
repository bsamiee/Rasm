using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Riok.Mapperly.Abstractions;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ShaderFunction {
    BrushResolve, ChartScaledColors, ColorProgram, ColorProgramFragment, CornerColors, DepthMeters, Distance, EffectPrismDelays,
    EffectPrismPicture, EffectTransitionContainer, EffectTransitionCurtain, EffectTransitionFlat, EffectTransitionGenie, EffectTransitionMelt,
    EffectTransitionMorph, EffectTransitionPage, EffectTransitionPanels, GamutCheck, ImagingAntialiasSignal, ImagingCoherentLines, ImagingColorMoves,
    ImagingCorrelation, ImagingCubicUpsample, ImagingDefectsFound, ImagingDensity, ImagingDepthVeil, ImagingDigest, ImagingEdgeMatte, ImagingEdgeResponse,
    ImagingExtremum, ImagingExtremumRuns, ImagingFilmClouds, ImagingFilmDevelopment, ImagingFilmDyes, ImagingFilmExposure, ImagingFilmFinish, ImagingFilmGrain,
    ImagingFilmHalation, ImagingFilmInhibition, ImagingFilmPrinting, ImagingFilmProjection, ImagingFilmReduction, ImagingFilmSpread, ImagingFilmTransmission,
    ImagingFlickerRemoved, ImagingFlowAgreement, ImagingFlowCut, ImagingFlowMatch, ImagingFringesRemoved,
    ImagingGamutFit, ImagingGlitch, ImagingLineResponse, ImagingMotionChoices, ImagingMotionExtremes, ImagingNoiseDeviations,
    ImagingNoiseFiltered, ImagingNoiseHalved, ImagingNoiseMeasurement, ImagingNoiseMerged, ImagingNoiseRestored, ImagingNoiseStabilized, ImagingOutlineClaim,
    ImagingOverlaid, ImagingPeakKey, ImagingReferencePicture, ImagingRepairDifferences, ImagingRepaired, ImagingResidualRestored,
    ImagingScopeCells, ImagingScopeTallies, ImagingSelectiveGrade, ImagingSharpen, ImagingSpreadJoined, ImagingSpreadReduced, ImagingStructureTensor,
    ImagingTransfer, NegativeDesaturation, Opaque, PbrNeutral, PixelConversion, PopulationRelax, Premultiply,
    PresentConvert, PresentConvertArray, PresentCopy, PresentCopyArray, Quantized, RampTotals, Reciprocal, StarInstrumentReach,
    StarInstrumentSpread, StippleCentroid, StippleDots, StippleLabels, StippleMeasure, StippleSeeds, StippleStamp, ToneCurveLogarithmic, ToneCurveRational,
    ToneCurveSegmented, ToneCurveSigmoid, UnitNormals, Unpremultiply, ViewportMarked, ViewportOccluded, ViewportOcclusionFiltered, ViewportShadowed,
    WatercolorDried, WatercolorLaid, WatercolorSpread, ImagingWarp, ImagingWarpPlaces, ImagingWarpStrokes,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.SnakeCase)]
public static partial class ShaderTypes {

    // --- [CODES]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
    }

    extension(ColorEncoding encoding) {
        internal shading_color_encoding Stored
            => new() {
                primaries = encoding.Gamut == Gamut.DisplayP3 ? shading_color_primaries.display_p3
                    : encoding.Gamut == Gamut.Rec2020 ? shading_color_primaries.rec2020 : shading_color_primaries.rec709,
                transfer = encoding.Transfer is Transfer.Linear ? shading_color_transfer.linear : shading_color_transfer.srgb,
            };
    }

    internal static Blending_mode_code Code(this BlendingMode item)
        => item.Map(
            normal: Blending_mode_code.normal, multiply: Blending_mode_code.multiply, screen: Blending_mode_code.screen, overlay: Blending_mode_code.overlay,
            darken: Blending_mode_code.darken, lighten: Blending_mode_code.lighten, colorDodge: Blending_mode_code.color_dodge, colorBurn: Blending_mode_code.color_burn,
            hardLight: Blending_mode_code.hard_light, softLight: Blending_mode_code.soft_light, difference: Blending_mode_code.difference, exclusion: Blending_mode_code.exclusion,
            hue: Blending_mode_code.hue, saturation: Blending_mode_code.saturation, color: Blending_mode_code.color, luminosity: Blending_mode_code.luminosity,
            add: Blending_mode_code.add, subtract: Blending_mode_code.subtract, divide: Blending_mode_code.divide, linearLight: Blending_mode_code.linear_light,
            dissolve: Blending_mode_code.dissolve, linearBurn: Blending_mode_code.linear_burn, darkerColor: Blending_mode_code.darker_color, lighterColor: Blending_mode_code.lighter_color,
            vividLight: Blending_mode_code.vivid_light, pinLight: Blending_mode_code.pin_light, hardMix: Blending_mode_code.hard_mix);

    internal static Blending_parameters Parameters(this BlendingSpace space, BlendingMode mode)
        => space switch {
            BlendingSpace.SceneLinear scene => new Blending_parameters { space = Blending_space_code.scene_linear, grey = scene.Grey },
            BlendingSpace.Logarithmic log => new Blending_parameters { space = Blending_space_code.logarithmic, grey = log.Grey, latitude = log.Latitude },
            BlendingSpace.Display => new Blending_parameters { space = Blending_space_code.display },
            BlendingSpace.Signal => new Blending_parameters { space = Blending_space_code.signal },
        } with { mode = mode.Code(), white = space.White, luminance = space.Working.Luminance };

    internal static film_mark_code Code(this FilmMarkShape item)
        => item.Map(stroke: film_mark_code.stroke, particle: film_mark_code.particle, fiber: film_mark_code.fiber, mold: film_mark_code.mold, water: film_mark_code.water);

    internal static Channel_source_code Code(this ChannelSource item) => (Channel_source_code)item.Key;

    internal static Hue_curve_kind_code Code(this HueCurveKind item)
        => item.Map(hueHue: Hue_curve_kind_code.hue_hue, hueSat: Hue_curve_kind_code.hue_sat, hueLum: Hue_curve_kind_code.hue_lum,
            lumSat: Hue_curve_kind_code.lum_sat, satSat: Hue_curve_kind_code.sat_sat, lumLum: Hue_curve_kind_code.lum_lum,
            satLum: Hue_curve_kind_code.sat_lum, hueFx: Hue_curve_kind_code.hue_fx);

    internal static metal_pixel_alpha Code(this PixelContent content)
        => content switch {
            PixelContent.Colors colors => colors.Alpha.Map(straight: metal_pixel_alpha.straight, associated: metal_pixel_alpha.premultiplied, opaque: metal_pixel_alpha.opaque),
            PixelContent.Values => metal_pixel_alpha.opaque,
        };

    // --- [RECORDS]

    public static metal_iris_parameters Parameters(this Iris iris) => iris.Parameters(iris.Circumradius);

    public static Lens_pupil Parameters(this LensPupil pupil) => pupil.Parameters(pupil.Iris.Circumradius);

    public static Lens_glass Parameters(this LensGlass glass) => glass.Parameters(new HashSeed(glass.Seed, 0u, 0u).Parameters());

    public static Fin<metal_noise_source_parameters> Parameters(this NoiseSource source, double time, float fourthCoordinate = 0f) {
        metal_noise_source_parameters basis = source.Basis.Parameters();
        bool wave = basis.basis is metal_noise_basis_code.wave;
        bool rings = wave && basis.wave.type is metal_wave_type_code.rings;
        bool bands = wave && !rings && basis.distortion is 0f;
        bool usesY = rings || (basis.dimensions > 1 && !bands);
        float scaleX = source.ScaleX;
        float scaleY = usesY ? (float)source.ScaleY : 1f;
        float driftX = bands ? Turns(source.DriftX, time, scaleX) : (float)(source.DriftX * time);
        float driftY = usesY ? (float)(source.DriftY * time) : 0f;
        float evolution = wave ? Turns(source.Evolution, time, 1d) : basis.dimensions > 2 ? (float)(source.Evolution * time) : 0f;
        return Fault.Unless(
                double.IsFinite(time) && float.IsNormal(scaleX) && float.IsNormal(scaleY)
                && float.IsFinite(source.DriftX) && float.IsFinite(source.DriftY) && float.IsFinite(source.Evolution)
                && float.IsFinite(driftX) && float.IsFinite(driftY) && float.IsFinite(evolution)
                && source.Stages is >= 0 and <= (int)metal_noise_limit.stages
                && (fourthCoordinate is 0f || (basis.dimensions == NoiseDimensions.Four.Key && float.IsFinite(fourthCoordinate))),
                ImagingReason.Range, (time, scaleX, scaleY, source.DriftX, source.DriftY, source.Evolution, fourthCoordinate))
            .Map(_ => basis with { scale_x = scaleX, scale_y = scaleY, drift_x = driftX, drift_y = driftY, evolution = evolution, stages = (uint)source.Stages });

        static float Turns(float rate, double elapsed, double period) {
            double travel = rate * elapsed;
            double residual = double.FusedMultiplyAdd(rate, elapsed, -travel);
            double wrapped = (travel % period + residual % period) % period;
            return (float)(wrapped / period);
        }
    }

    internal static metal_noise_source_parameters Parameters(this NoiseSource source) => source.Parameters(time: 0d).ThrowIfFail();

    [Description("The noise as a field, its scales counted in a width and its drift and change moving with the time of the graph")]
    internal static field_noise Field(this NoiseSource source, float width, HashSeed seed) {
        metal_noise_source_parameters basis = source.Basis.Parameters();
        return new() {
            wavelength = width * new Vector3(source.ScaleX, source.ScaleY, basis.dimensions > 2 ? (float)source.ScaleX : 0f), drift = width * new Vector3(source.DriftX, source.DriftY, 0f),
            evolution = float.Abs(source.Evolution), seed = XxHash32.HashToUInt32(MemoryMarshal.AsBytes<HashSeed>([seed])), distortion = basis.distortion, stages = (uint)source.Stages,
            basis = basis.basis, octaves = basis.octaves, perlin = basis.perlin, voronoi = basis.voronoi, gabor = basis.gabor, impulses = 4u, magic = basis.magic, wave = basis.wave, shard = basis.shard,
        };
    }

    public static metal_noise_source_parameters Parameters(this NoiseBasis basis) {
        return basis switch {
            NoiseBasis.Perlin(var noise) => Source(metal_noise_basis_code.perlin, noise.Dimensions, noise.Octaves.Parameters(), noise.Distortion) with {
                perlin = new() { fractal = noise.Fractal.Code, offset = noise.Offset, gain = noise.Gain },
            },
            NoiseBasis.Voronoi(var noise) => Source(metal_noise_basis_code.voronoi, noise.Dimensions, noise.Octaves.Parameters()) with {
                voronoi = new() { feature = noise.Feature.Code, exponent = noise.Exponent, randomness = noise.Randomness, smoothness = noise.Smoothness },
            },
            NoiseBasis.Gabor(var noise) => Source(metal_noise_basis_code.gabor, noise.Dimensions) with {
                gabor = new() { frequency = noise.Frequency, anisotropy = noise.Anisotropy, orientation = (float)double.Ieee754Remainder(noise.Orientation.Radians, double.Tau) },
            },
            NoiseBasis.Magic(var noise) => Source(metal_noise_basis_code.magic, NoiseDimensions.Three, distortion: noise.Distortion) with {
                magic = new() { depth = (uint)noise.Depth },
            },
            NoiseBasis.Wave(var noise) => Source(metal_noise_basis_code.wave, noise.Dimensions, noise.Octaves.Parameters(), noise.Distortion) with {
                wave = new() { type = noise.WaveType.Code, profile = noise.Profile.Code, phase = (float)noise.Phase.Radians, detail_scale = noise.DetailScale },
            },
            NoiseBasis.Shard(var noise) => Source(metal_noise_basis_code.shard, noise.Dimensions, noise.Octaves.Parameters(), noise.Distortion) with {
                shard = new() { sharpness = noise.Sharpness, count = (uint)noise.Count },
            },
            NoiseBasis.White(var dimensions) => Source(metal_noise_basis_code.white, dimensions),
        };

        static metal_noise_source_parameters Source(metal_noise_basis_code code, NoiseDimensions dimensions, metal_octaves_parameters octaves = default, float distortion = 0f)
            => new() { basis = code, dimensions = dimensions.Key, octaves = octaves, distortion = distortion, scale_x = 1f, scale_y = 1f };
    }

    internal static Log_curve_parameters Parameters(this LogCurve curve)
        => curve.Camera.Fold(new Log_curve_parameters {
            log2_slope = curve.LogSideSlope / float.Log2(curve.Base), log_side_offset = curve.LogSideOffset,
            linear_side_slope = curve.LinSideSlope, linear_side_offset = curve.LinSideOffset,
        }, static (parameters, camera) => parameters with { has_camera = true.Flag, linear_side_break = camera.LinSideBreak, linear_slope = camera.LinearSlope });

    internal static Dynamic_range_parameters Parameters(this DynamicRange range) => new() { white = (float)range.WhiteLuminance, peak = (float)range.MaxLuminance };

    extension(GamutCompression compression) {
        internal Vector3 Scale {
            get {
                Vector3 headroom = Vector3.One - compression.Threshold;
                return headroom / Vector3.Exp(
                    Vector3.Log(Vector3.One - Vector3.Exp(Vector3.Log(headroom / (compression.Limit - compression.Threshold)) * compression.Power)) / compression.Power);
            }
        }
    }

    internal static Grading_style_parameters Parameters(this GradingStyle style)
        => new() {
            saturation_scale = style.SaturationScale, style = style.Map(log: Grading_style_code.log, linear: Grading_style_code.linear, video: Grading_style_code.video),
            encoding = style.Encoding.Map(static encoding => encoding.Parameters()).IfNone(new Log_curve_parameters()),
        };

    public static shading_camera_lens Parameters(this Projection lens)
        => (lens, new shading_camera_lens { width = (uint)lens.Extent.Width, height = (uint)lens.Extent.Height }) switch {
            (Projection.Rectilinear shape, var header) => Windowed(header with { kind = shading_camera_projection.rectilinear }, shape.Window, shape.Distortion),
            (Projection.Fitted shape, _) => ShadingTypes.shading_camera_straightened(shape.Distorted.Parameters(), shape.Alpha),
            (Projection.Orthographic shape, var header) => Windowed(header with { kind = shading_camera_projection.orthographic }, shape.Window, None),
            (Projection.Equirectangular, var header) => header with { kind = shading_camera_projection.equirectangular, size = new Vector2(float.Tau, float.Pi) },
            (Projection.Cylindrical shape, var header) => Windowed(header with { kind = shading_camera_projection.cylindrical }, shape.Window, None),
            (Projection.Equidistant shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.fisheye, sweep = (float)shape.Sweep.Radians }, (float)shape.Sweep.Radians, shape.Extent.ShortSide),
            (Projection.Equisolid shape, var header) => header with {
                kind = shading_camera_projection.fisheye,
                factor = -0.5f,
                sweep = (float)shape.Sweep.Radians,
                size = new Vector2(1f, (float)shape.Extent.Height / shape.Extent.Width) / (float)shape.FocalRatio,
            },
            (Projection.Stereographic shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.fisheye, factor = 0.5f }, (float)shape.Sweep.Radians, shape.Extent.Width),
            (Projection.Panini shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.panini, panini = new Vector2(shape.Distance, shape.Compression) }, (float)shape.Field.Radians, shape.Extent.Width),
        };

    internal static metal_varying_parameters Parameters(this VaryingNumber number, Func<Picture, metal_table_texture> bind)
        => new() { coverage = number.Coverage.Map(bind).IfNone(default(metal_table_texture)), value = number.Value, least = number.Least };

    public static shading_camera_pose Parameters(this Camera camera) => new() { view_to_world = camera.ViewToWorld, lens = camera.Lens.Parameters() };

    internal static shading_camera_depth Metered { get; } = new() { scale = 1f, empty = float.PositiveInfinity };

    public static shading_camera_view Metric(this Camera camera) => new() { camera = camera.Parameters(), depth = Metered };

    private static shading_camera_lens Windowed(shading_camera_lens parameters, ViewWindow window, Option<LensDistortion> distortion)
        => parameters with {
            center = window.Center,
            size = window.Size,
            distortion = distortion.Map(static lens => ShadingTypes.shading_camera_folding(lens.Parameters())).IfNone(new shading_camera_distortion()),
        };

    // --- [MAPPINGS]

    [MapEnum(EnumMappingStrategy.ByValueCheckDefined)]
    internal static partial Pixel_alpha_composition_mode_code Code(this AlphaComposition value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial Lut_interpolation_code Code(this LutInterpolation value);

    public static partial metal_seed_parameters Parameters(this HashSeed source);

    [MapNestedProperties(nameof(Octaves.Slope))]
    public static partial metal_octaves_parameters Parameters(this Octaves source);

    private static shading_camera_distortion Parameters(this LensDistortion lens)
        => new() { k1 = (float)lens.K1, k2 = (float)lens.K2, p1 = (float)lens.P1, p2 = (float)lens.P2, k3 = (float)lens.K3 };

    internal static partial Affine_parameters Parameters(this ColorTransform.Affine source);

    internal static Range_parameters Parameters(this ColorTransform.Range range) {
        (float input, float output) = (range.Minimum || range.Maximum).IfNone(default((float, float)));
        float gain = (from bottom in range.Minimum
                      from top in range.Maximum
                      select top.In == bottom.In ? 0f : (top.Out - bottom.Out) / (top.In - bottom.In)).IfNone(1f);
        float low = range.Minimum.Map(static bound => bound.Out).IfNone(float.NegativeInfinity);
        float high = range.Maximum.Map(static bound => bound.Out).IfNone(float.PositiveInfinity);
        return new Range_parameters {
            gain = gain, offset = output - input * gain, low = range.Clamps ? float.MinNumber(low, high) : float.NegativeInfinity,
            high = range.Clamps ? float.MaxNumber(low, high) : float.PositiveInfinity,
        };
    }

    internal static partial Primary_parameters Parameters(this PrimaryCorrection source, Vector3 luminance);

    internal static partial Gain_decode Parameters(this Gain_encode source, float weight, uint channels);

    internal static partial Deband Parameters(this Finishing.Debanding source);

    [MapProperty(nameof(Finishing.Antialiasing.Search), nameof(Antialias.search), Use = nameof(UnsignedCount))]
    internal static partial Antialias Parameters(this Finishing.Antialiasing source, uint encoded);

    internal static partial Light_leak Parameters(this LightLeak source, Vector3 color, float angle, float time, float exposure);

    internal static partial Tone_curve_segmented_parameters Parameters(this ToneCurveShape.Segmented source, Tone_curve_parameters tone_curve);

    internal static partial Bright_pass_parameters Parameters(this PositionalOperation.BrightPass source);

    internal static partial Color_match Parameters(this Matching.Apply source);

    internal static partial Haze Parameters(this HazeRemoval source, Vector3 air);

    internal static partial Tone_equalization Parameters(this ToneEqualization source, float darkest, float range);

    internal static partial Canvas_weave_parameters Parameters(this CanvasWeave source);

    internal static partial Adaptive_sharpen_parameters Parameters(this ImageFilter.AdaptiveSharpen source, Light_weights light);

    internal static partial Ghost_copies Parameters(this ImageFilter.Ghosts source);

    internal static partial Defect_search Parameters(this ImageFilter.DefectRepair source, Light_weights light);

    [MapProperty(nameof(ImageFilter.FringeRemoval.HueWidth), nameof(Fringe_removal.width))]
    internal static partial Fringe_removal Parameters(this ImageFilter.FringeRemoval source, Light_weights light);

    internal static partial Flicker_removal Parameters(this ImageFilter.FlickerRemoval source);

    internal static metal_distribution_parameters Parameters(this Distribution source, Func<Picture, metal_table_texture> bind)
        => source switch {
            Distribution.Fixed => new metal_distribution_parameters { law = metal_distribution_code.@fixed },
            Distribution.Uniform => new metal_distribution_parameters { law = metal_distribution_code.uniform },
            Distribution.Normal(var mean, var deviation) => new metal_distribution_parameters { law = metal_distribution_code.normal, location = mean, spread = deviation },
            Distribution.LogNormal(var median, var width) => new metal_distribution_parameters { law = metal_distribution_code.log_normal, location = median, spread = width },
            Distribution.Power { Exponent: var exponent } => new metal_distribution_parameters { law = metal_distribution_code.power, spread = exponent },
            Distribution.Gamma(var shape, var scale) => new metal_distribution_parameters { law = metal_distribution_code.gamma, location = scale, spread = shape },
            Distribution.Poisson { Mean: var mean } => new metal_distribution_parameters { law = metal_distribution_code.poisson, location = mean },
            Distribution.MarshallPalmer(var rainfall, var unit) => new metal_distribution_parameters { law = metal_distribution_code.marshall_palmer, location = rainfall, spread = unit },
            Distribution.Tabulated { Shares: var rows } => new metal_distribution_parameters {
                law = metal_distribution_code.tabulated, table = bind(Picture.Table([.. rows.Map(static row => new Vector4(row, 0f, 0f))]).ThrowIfFail()),
            },
        } with { least = source.Least, most = source.Most.IfNone(float.PositiveInfinity) };

    private static partial metal_attitude_parameters Parameters(this Attitude source);

    [MapProperty(nameof(ClusterShape.KnotCount), nameof(metal_cluster_parameters.knot_count), Use = nameof(UnsignedCount))]
    private static partial metal_cluster_parameters Parameters(this ClusterShape source);

    internal static metal_scatter_parameters Parameters(this PointScatter source, Func<Picture, metal_table_texture> bind) {
        Scatter places = source.Places;
        return new() {
            density = source.Density.Parameters(bind), size = source.Size.Parameters(bind), gain = source.Gain.Parameters(bind), attractor = source.Attractor.Parameters(bind),
            size_spread = places.Sizes.Parameters(bind), gain_spread = places.Lights.Parameters(bind),
            sites = source.Sites.Map(bind).IfNone(default(metal_table_texture)), stream = source.Stream.Map(bind).IfNone(default(metal_table_texture)),
            attitude = places.Attitude.Parameters(), ranks = new Vector4(places.SizeByRank, places.LightByRank, places.TintByRank, places.PhaseByRank),
            seed = source.Seed.Parameters(), variation = new Vector2(places.SizeVariation, places.BrightnessVariation), travel = source.Travel, fall = places.Fall,
            spacing = places.Spacing, separation = places.Separation.Map(static length => (float)length).IfNone(places.Evenness * places.Spacing), evenness = places.Evenness,
            attraction = places.Attraction, alignment = places.Alignment, launch = places.Launch, wander = places.Wander, wander_rate = places.WanderRate,
            lifetime = (float)places.Life.Map(static life => life.TotalSeconds).IfNone(0d), onset = places.Onset, time = (float)source.Time,
            fade = places.Fade.IfNone(places.Density.Needs.Time ? 0.1f : 0f), zoom = source.Zoom.IfNone(0f), parallax = source.Parallax, recession = places.Recession,
            levels = (uint)places.Levels, layers = (uint)places.Layers, flying = source.Zoom.IsSome.Flag,
        };
    }

    internal static metal_population_parameters Parameters(this PointPopulation source, Func<Picture, metal_table_texture> bind)
        => source.Clusters.Fold(new metal_population_parameters { elements = source.Elements.Parameters(bind) },
            (held, clusters) => held with { clusters = clusters.Places.Parameters(bind), cluster = clusters.Shape.Parameters() });

    [UserMapping(Default = false)]
    private static uint UnsignedCount(int value) => uint.CreateSaturating(value);

    [MapProperty(nameof(ProceduralField.Bolt.BranchAngle), nameof(Bolt_path.spread))]
    internal static partial Bolt_path Parameters(this ProceduralField.Bolt source);

    internal static Glitch Parameters(this ProceduralField.DamagedSignal source, metal_scatter_parameters blocks)
        => new() {
            blocks = blocks, shift = source.Shift, freeze = source.Freeze, heading = source.Heading, split = source.Split, lean = source.Lean, follow = source.Follow,
            light = new Light_weights { rgb = source.Luminance }, aspect = source.Aspect, snap = source.Snap, band = (float)source.Band, tear = source.Tear, drift = source.Drift,
            torn = source.Torn, ragged = source.Ragged, strip = (float)source.Strip, evenness = source.Evenness, joint = source.Joint, jitter = source.Jitter, smear = source.Smear,
            luma = source.Luma, chroma = source.Chroma, stops = source.Stops, wraps = source.Wraps, fall = source.Fall, grain = source.Grain,
            layout = source.Divided.IsSome ? imaging_glitch_layout.nested : imaging_glitch_layout.scattered, divided = source.Divided.IfNone(0f), speeds = source.Speeds,
            motion = source.Motion.Map(static motion => motion.Field).IfNone(default(motion_field)), carried = source.Motion.Map(static motion => motion.Seconds).IfNone(0f),
            wrap = source.Wrap.Code,
        };

    internal static Shape_layer Parameters(this ShapeStyle source, Matrix3x2 frame, HashSeed seed, float band)
        => new() {
            frame = frame, gate = source.EdgeNoise.Parameters(), seed = seed.Parameters(), band = band, outline_offset = source.OutlineOffset.Share, outline_width = source.OutlineWidth.Share,
            roughness = source.Roughness.Share, roughness_frequency = source.RoughnessFrequency, inverted = source.Inverted.Flag,
        };

    internal static imaging_reference_lighting Parameters(this ReferenceLighting source)
        => new() {
            tint = source.Tint.Parameters(), level = source.Level, gradient = source.Gradient, vignette = source.Vignette,
            rim = source.Rim.Map(static rim => new imaging_rim { amount = rim.Amount, radius = rim.Radius, falloff = rim.Falloff, gel = rim.Gel.Parameters() }).IfNone(default(imaging_rim)),
            blinds = source.Blinds.Map(static blinds => new imaging_blinds { slats = blinds.Slats, shade = blinds.Shade }).IfNone(default(imaging_blinds)),
            dapples = source.Dapples.Map(static dapples => new imaging_dapples {
                count = UnsignedCount(dapples.Count), seed = dapples.Seed, sharpness = dapples.Sharpness, sharpness_spread = dapples.SharpnessSpread,
                intensity = dapples.Intensity, intensity_spread = dapples.IntensitySpread,
            }).IfNone(default(imaging_dapples)),
        };

    private static imaging_gel Parameters(this Gel source) => new() { color = source.Color };

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;

    // --- [FILM]

    internal static partial Film_marks Parameters(this FilmMarks source, film_place_code place, Vector2 position, uint frame, metal_seed_parameters seed);

    internal static partial Film_damage Parameters(
        this FilmWear source, Film_format format, metal_grid_origin origin, Vector2 frame, float pitch, uint index, metal_seed_parameters seed, uint populations);

    internal static partial Film_gate Parameters(
        this FilmGate source, Film_format format, metal_grid_origin origin, Vector2 frame, Vector2 weave, float phase, uint index, metal_seed_parameters seed);

    internal static metal_working_gamut Parameters(this Gamut gamut)
        => new() { to_xyz = gamut.ToXyz.Packed(), from_xyz = Matrix4x4.Invert(gamut.ToXyz, out Matrix4x4 back) ? back.Packed() : default };

    internal static metal_grid_origin Parameters(this Point origin) => new() { x = uint.CreateSaturating(origin.X), y = uint.CreateSaturating(origin.Y) };

    [UserMapping]
    private static float Micrometers(UnitsNet.Length value) => (float)value.Micrometers;

    [UserMapping]
    private static float Kelvins(UnitsNet.Temperature value) => (float)value.Kelvins;

    [UserMapping]
    private static float Kelvins(Option<UnitsNet.Temperature> value) => value.Map(Kelvins).IfNone(0f);
}
