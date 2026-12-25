using System.Drawing;
using System.Numerics;
using MetalFX;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Riok.Mapperly.Abstractions;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.SnakeCase)]
public static partial class ShaderTypes {

    // --- [CODES]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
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

    internal static film_stock_code Code(this FilmStock item)
        => item.Map(vision3Tungsten500: film_stock_code.vision3_500t, vision3Daylight250: film_stock_code.vision3_250d, ektachrome100: film_stock_code.ektachrome_100d,
            portra400: film_stock_code.portra_400, ektar100: film_stock_code.ektar_100, triX400: film_stock_code.tri_x_400, vision2383: film_stock_code.vision_2383);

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

    internal static Level_channel_code Code(this EdgeSource value)
        => value switch {
            EdgeSource.Luma => Level_channel_code.luma,
            EdgeSource.Color => Level_channel_code.color,
            EdgeSource.Hue => Level_channel_code.hue,
            EdgeSource.Saturation => Level_channel_code.saturation,
            EdgeSource.Value => Level_channel_code.value,
            EdgeSource.Alpha => Level_channel_code.alpha,
        };

    // --- [RECORDS]

    public static metal_iris_parameters Parameters(this Iris iris) => Map(iris) with {
        blades = int.Min(iris.Blades, (int)ShadingTypes.iris_most_blades),
        rotation = (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades),
    };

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

    public static metal_noise_source_parameters Parameters(this NoiseBasis basis)
        => (basis switch {
            NoiseBasis.Perlin perlin => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.perlin,
                octaves = perlin.Noise.Octaves.Parameters(),
                distortion = perlin.Noise.Distortion,
                dimensions = perlin.Noise.Dimensions.Key,
                perlin = new() {
                    fractal = perlin.Noise.Fractal.Code,
                    offset = perlin.Noise.Offset, gain = perlin.Noise.Gain,
                },
            },
            NoiseBasis.Voronoi voronoi => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.voronoi,
                octaves = voronoi.Noise.Octaves.Parameters(),
                dimensions = voronoi.Noise.Dimensions.Key,
                voronoi = new() {
                    feature = voronoi.Noise.Feature.Code,
                    exponent = voronoi.Noise.Exponent, randomness = voronoi.Noise.Randomness, smoothness = voronoi.Noise.Smoothness,
                },
            },
            NoiseBasis.Gabor gabor => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.gabor,
                dimensions = gabor.Noise.Dimensions.Key,
                gabor = new() {
                    frequency = gabor.Noise.Frequency, anisotropy = gabor.Noise.Anisotropy,
                    orientation = (float)double.Ieee754Remainder(gabor.Noise.Orientation.Radians, double.Tau),
                },
            },
            NoiseBasis.Magic magic => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.magic, distortion = magic.Noise.Distortion, dimensions = NoiseDimensions.Three.Key, magic = new() { depth = (uint)magic.Noise.Depth },
            },
            NoiseBasis.Wave wave => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.wave,
                octaves = wave.Noise.Octaves.Parameters(),
                distortion = wave.Noise.Distortion,
                dimensions = wave.Noise.Dimensions.Key,
                wave = new() {
                    type = wave.Noise.WaveType.Code,
                    profile = wave.Noise.Profile.Code, phase = (float)wave.Noise.Phase.Radians, detail_scale = wave.Noise.DetailScale,
                },
            },
            NoiseBasis.Shard shard => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.shard,
                octaves = shard.Noise.Octaves.Parameters(),
                distortion = shard.Noise.Distortion,
                dimensions = shard.Noise.Dimensions.Key,
                shard = new() { sharpness = shard.Noise.Sharpness, count = (uint)shard.Noise.Count },
            },
            NoiseBasis.White white => new metal_noise_source_parameters { basis = metal_noise_basis_code.white, dimensions = white.Dimensions.Key },
        }) with { scale_x = 1f, scale_y = 1f };

    internal static Log_curve_parameters Parameters(this LogCurve curve)
        => new() {
            log_side_offset = curve.LogSideOffset, lin_side_slope = curve.LinSideSlope, lin_side_offset = curve.LinSideOffset,
            has_camera = curve.Camera.IsSome.Flag,
            lin_side_break = curve.Camera.Map(static camera => camera.LinSideBreak).IfNone(Vector3.Zero),
            linear_slope = curve.Camera.Map(static camera => camera.LinearSlope).IfNone(Vector3.Zero),
            log2_slope = curve.LogSideSlope / float.Log2(curve.Base),
        };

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

    public static metal_projection_parameters Parameters(this Projection lens)
        => (lens, new metal_projection_parameters {
            upright = lens.Upright.Flag, width = (uint)lens.Extent.Width, height = (uint)lens.Extent.Height,
            across = lens.Wrap.Across.Code, down = lens.Wrap.Down.Code,
            alpha = 1f,
        }) switch {
            (Projection.Rectilinear shape, var header) => Windowed(header with { kind = metal_projection_code.rectilinear }, shape.Window, shape.Distortion),
            (Projection.Fitted shape, var header) => Windowed(
                header with { kind = metal_projection_code.fitted, alpha = shape.Alpha }, shape.Distorted.Window, shape.Distorted.Distortion),
            (Projection.Orthographic shape, var header) => Windowed(header with { kind = metal_projection_code.orthographic }, shape.Window, None),
            (Projection.Equirectangular, var header) => header with { kind = metal_projection_code.equirectangular },
            (Projection.Cylindrical shape, var header) => Windowed(header with { kind = metal_projection_code.cylindrical }, shape.Window, None),
            (Projection.Equidistant shape, var header) => header with { kind = metal_projection_code.equidistant, sweep = (float)shape.Sweep.Radians },
            (Projection.Equisolid shape, var header) => header with {
                kind = metal_projection_code.equisolid,
                sweep = (float)shape.Sweep.Radians,
                focal_ratio = (float)shape.FocalRatio,
            },
            (Projection.Stereographic shape, var header) => header with { kind = metal_projection_code.stereographic, sweep = (float)shape.Sweep.Radians },
            (Projection.Panini shape, var header) => header with {
                kind = metal_projection_code.panini,
                sweep = (float)shape.Field.Radians,
                panini = new Vector2(shape.Distance, shape.Compression),
            },
        };

    internal static metal_varying_parameters Parameters(this VaryingNumber number, Func<PixelPass, metal_table_texture> bind)
        => new() { coverage = number.Coverage.Map(bind).IfNone(default(metal_table_texture)), value = number.Value, least = number.Least };

    public static metal_camera_parameters Parameters(this Camera camera) => new() { view_to_world = camera.ViewToWorld, lens = camera.Lens.Parameters() };

    internal static metal_depth_coding Metered { get; } = new() { scale = 1f, empty = float.PositiveInfinity };

    public static metal_depth_view Metric(this Camera camera) => new() { camera = camera.Parameters(), depth = Metered };

    private static metal_projection_parameters Windowed(metal_projection_parameters parameters, ViewWindow window, Option<LensDistortion> distortion)
        => parameters with {
            center = window.Center,
            size = window.Size,
            has_distortion = distortion.IsSome.Flag,
            distortion = distortion.Map(Parameters).IfNone(new metal_lens_distortion_parameters()),
        };

    // --- [MAPPINGS]

    [MapEnum(EnumMappingStrategy.ByValueCheckDefined)]
    internal static partial Pixel_alpha_composition_mode_code Code(this AlphaComposition value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial Lut_interpolation_code Code(this LutInterpolation value);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial MTLFXSpatialScalerColorProcessingMode Code(this UpscaleColorMode value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial metal_denoise_quality Code(this DenoiseQuality value);

    public static partial metal_seed_parameters Parameters(this HashSeed source);

    [MapNestedProperties(nameof(Octaves.Slope))]
    public static partial metal_octaves_parameters Parameters(this Octaves source);

    private static partial metal_iris_parameters Map(Iris source);

    internal static partial metal_lens_distortion_parameters Parameters(this LensDistortion source);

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

    internal static partial Engraving Parameters(this Finishing.Engraving source, uint relief);

    internal static partial Tone_curve_segmented_parameters Parameters(this ToneCurveShape.Segmented source, Tone_curve_parameters tone_curve);

    internal static partial Bright_pass_parameters Parameters(this PositionalOperation.BrightPass source);

    internal static partial Tone_curve_sigmoid_parameters Parameters(this ToneCurveShape.Sigmoid source, Tone_curve_parameters tone_curve, float middle_gray);

    [MapProperty(nameof(ToneCurveShape.Peak.White), nameof(Tone_curve_peak_parameters.peak))]
    internal static partial Tone_curve_peak_parameters Parameters(this ToneCurveShape.Peak source, Tone_curve_parameters tone_curve, float middle_gray);

    internal static partial Tone_curve_hable_parameters Parameters(this ToneCurveShape.Hable source, metal_table_texture statistic, Tone_curve_parameters tone_curve, float white);

    internal static partial Color_match Parameters(this Matching.Apply source);

    internal static partial Haze Parameters(this HazeRemoval source, Vector3 air);

    internal static partial Airlight Estimate(this HazeRemoval source);

    internal static partial Canvas_weave_parameters Parameters(this CanvasWeave source);

    internal static partial Adaptive_sharpen_parameters Parameters(this ImageFilter.AdaptiveSharpen source, Vector3 luminance);

    internal static partial Ghost_copies Parameters(this ImageFilter.Ghosts source);

    internal static partial Defect_repair Parameters(this ImageFilter.DefectRepair source, Vector3 luminance);

    [MapProperty(nameof(ImageFilter.FringeRemoval.HueWidth), nameof(Fringe_removal.width))]
    internal static partial Fringe_removal Parameters(this ImageFilter.FringeRemoval source, Vector3 luminance);

    internal static partial Flicker_removal Parameters(this ImageFilter.FlickerRemoval source);

    internal static partial Foreground_estimate Parameters(this ImageFilter.Foreground source, uint refined);

    internal static partial Mosaic_finish Finish(this ProceduralField.MosaicCells source);

    internal static partial Mosaic_finish Finish(this ProceduralField.MosaicSites source);

    internal static metal_distribution_parameters Parameters(this Distribution source, Func<PixelPass, metal_table_texture> bind)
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
                law = metal_distribution_code.tabulated, table = bind(PixelPass.Table([.. rows.Map(static row => new Vector4(row, 0f, 0f))]).ThrowIfFail()),
            },
        } with { least = source.Least, most = source.Most.IfNone(float.PositiveInfinity) };

    private static partial metal_attitude_parameters Parameters(this Attitude source);

    [MapProperty(nameof(ClusterShape.KnotCount), nameof(metal_cluster_parameters.knot_count), Use = nameof(UnsignedCount))]
    private static partial metal_cluster_parameters Parameters(this ClusterShape source);

    internal static metal_scatter_parameters Parameters(this PointScatter source, Func<PixelPass, metal_table_texture> bind) {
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

    internal static metal_population_parameters Parameters(this PointPopulation source, Func<PixelPass, metal_table_texture> bind)
        => source.Clusters.Fold(new metal_population_parameters { elements = source.Elements.Parameters(bind) },
            (held, clusters) => held with { clusters = clusters.Places.Parameters(bind), cluster = clusters.Shape.Parameters() });

    [UserMapping(Default = false)]
    private static uint UnsignedCount(int value) => uint.CreateSaturating(value);

    internal static partial Grid_layer Parameters(this BrickPattern source, Matrix3x2 frame, metal_seed_parameters seed, Grid_pattern_code pattern, float color_spread);

    [MapProperty(nameof(ProceduralField.Bolt.BranchAngle), nameof(Bolt_path.spread))]
    internal static partial Bolt_path Parameters(this ProceduralField.Bolt source);

    internal static Glitch Parameters(this ProceduralField.DamagedSignal source, metal_scatter_parameters blocks)
        => new() {
            blocks = blocks, shift = source.Shift, freeze = source.Freeze, heading = source.Heading, split = source.Split, lean = source.Lean, follow = source.Follow,
            weights = new Vector2(source.Luminance.X, source.Luminance.Z), aspect = source.Aspect, snap = source.Snap, band = source.Band, tear = source.Tear, drift = source.Drift,
            torn = source.Torn, ragged = source.Ragged, strip = source.Strip, jitter = source.Jitter, smear = source.Smear, luma = source.Luma, chroma = source.Chroma, stops = source.Stops,
            wrap = source.Wrap.Code,
        };

    internal static partial Shape_layer Parameters(this ProceduralField.ShapeLayer source, metal_noise_source_parameters gate, uint inverted);

    internal static partial Shape_layer Parameters(this ProceduralField.ShapeCopies source, Matrix3x2 frame, metal_noise_source_parameters gate, uint inverted);

    internal static partial Reference_scene Parameters(this ReferenceLighting source);

    internal static partial Pose_shake_parameters Parameters(this PoseShake source);

    internal static partial Twirl_parameters Parameters(this Displacement.Twirl source);

    internal static partial Bulge_parameters Parameters(this Displacement.Bulge source);

    internal static partial Brush_stroke Parameters(this Displacement.Brush source);

    internal static partial Edge_curl Parameters(this Displacement.EdgeCurl source);

    internal static partial Kaleidoscope_parameters Parameters(this Displacement.Kaleidoscope source);

    internal static partial Lines_parameters Parameters(this ImageFilter.Lines source, metal_varying_parameters width);

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;

    // --- [FILM]

    internal static partial Film_tables Parameters(this FilmProcess source, metal_working_gamut working);

    internal static partial Film_marks Parameters(this FilmMarks source, film_place_code place, Vector2 position, uint frame, metal_seed_parameters seed);

    internal static partial Film_damage Parameters(
        this FilmWear source, Film_format format, metal_grid_origin origin, Vector2 frame, float pitch, uint index, metal_seed_parameters seed, uint populations);

    internal static partial Film_gate Parameters(
        this FilmGate source, Film_format format, metal_grid_origin origin, Vector2 frame, Vector2 weave, float phase, uint index, metal_seed_parameters seed);

    internal static metal_working_gamut Parameters(this Gamut gamut)
        => new() { to_xyz = gamut.ToXyz.Packed(), from_xyz = Matrix4x4.Invert(gamut.ToXyz, out Matrix4x4 back) ? back.Packed() : default };

    internal static metal_grid_origin Parameters(this Point origin) => new() { x = uint.CreateSaturating(origin.X), y = uint.CreateSaturating(origin.Y) };

    private static film_stock_code Code(Option<FilmStock> stock) => stock.Map(static held => held.Code()).IfNone(film_stock_code.none);

    [UserMapping]
    private static float Micrometers(UnitsNet.Length value) => (float)value.Micrometers;

    [UserMapping]
    private static float Kelvins(UnitsNet.Temperature value) => (float)value.Kelvins;

    [UserMapping]
    private static float Kelvins(Option<UnitsNet.Temperature> value) => value.Map(Kelvins).IfNone(0f);
}
