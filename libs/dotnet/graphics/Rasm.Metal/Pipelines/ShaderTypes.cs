using System.Numerics;
using MetalFX;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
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

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseInsensitive)]
public static partial class ShaderTypes {

    // --- [FLAGS]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
    }

    // --- [ITEMS]

    internal static metal_wrap_mode_code Code(this WrapMode item)
        => item.Map(black: metal_wrap_mode_code.black, clamp: metal_wrap_mode_code.clamp, periodic: metal_wrap_mode_code.periodic, mirror: metal_wrap_mode_code.mirror);

    internal static Blending_mode_code Code(this BlendingMode item)
        => item.Map(
            normal: Blending_mode_code.normal, multiply: Blending_mode_code.multiply, screen: Blending_mode_code.screen, overlay: Blending_mode_code.overlay,
            darken: Blending_mode_code.darken,
            lighten: Blending_mode_code.lighten, colorDodge: Blending_mode_code.color_dodge, colorBurn: Blending_mode_code.color_burn, hardLight: Blending_mode_code.hard_light,
            softLight: Blending_mode_code.soft_light, difference: Blending_mode_code.difference, exclusion: Blending_mode_code.exclusion, hue: Blending_mode_code.hue,
            saturation: Blending_mode_code.saturation, color: Blending_mode_code.color, luminosity: Blending_mode_code.luminosity, add: Blending_mode_code.add,
            subtract: Blending_mode_code.subtract, divide: Blending_mode_code.divide, linearLight: Blending_mode_code.linear_light, dissolve: Blending_mode_code.dissolve,
            linearBurn: Blending_mode_code.linear_burn, darkerColor: Blending_mode_code.darker_color, lighterColor: Blending_mode_code.lighter_color,
            vividLight: Blending_mode_code.vivid_light,
            pinLight: Blending_mode_code.pin_light, hardMix: Blending_mode_code.hard_mix);

    internal static Channel_source_code Code(this ChannelSource item) => (Channel_source_code)item.Key;

    internal static Hue_curve_kind_code Code(this HueCurveKind item)
        => item.Map(
            hueHue: Hue_curve_kind_code.hue_hue, hueSat: Hue_curve_kind_code.hue_sat, hueLum: Hue_curve_kind_code.hue_lum, lumSat: Hue_curve_kind_code.lum_sat,
            satSat: Hue_curve_kind_code.sat_sat, lumLum: Hue_curve_kind_code.lum_lum, satLum: Hue_curve_kind_code.sat_lum, hueFx: Hue_curve_kind_code.hue_fx);

    public static metal_wave_profile_code Code(this WaveProfile item)
        => item.Map(sine: metal_wave_profile_code.sine, saw: metal_wave_profile_code.saw, triangle: metal_wave_profile_code.triangle, square: metal_wave_profile_code.square);

    public static metal_spot_function_code Code(this SpotFunction item)
        => item.Map(
            round: metal_spot_function_code.round, ellipse: metal_spot_function_code.ellipse, diamond: metal_spot_function_code.diamond, square: metal_spot_function_code.square,
            line: metal_spot_function_code.line, wavyLine: metal_spot_function_code.wavy_line, cross: metal_spot_function_code.cross);

    // --- [CASES]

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

    public static metal_iris_parameters Parameters(this Iris iris) => Map(iris) with { rotation = (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades) };

    public static Fin<metal_noise_source_parameters> Parameters(this NoiseSource source, double time, float fourthCoordinate = 0f) {
        metal_noise_source_parameters basis = source.Basis.Parameters();
        bool wave = source.Basis is NoiseBasis.Wave;
        bool rings = source.Basis is NoiseBasis.Wave { Noise.WaveType: var waveType } && waveType == WaveType.Rings;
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
                && (fourthCoordinate is 0f || (basis.dimensions == NoiseDimensions.Four.Key && float.IsFinite(fourthCoordinate))),
                ImagingReason.Range, (time, scaleX, scaleY, source.DriftX, source.DriftY, source.Evolution, fourthCoordinate))
            .Map(_ => basis with { scale_x = scaleX, scale_y = scaleY, drift_x = driftX, drift_y = driftY, evolution = evolution });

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
                    fractal = perlin.Noise.Fractal.Map(
                        fbm: metal_fractal_code.fbm, multifractal: metal_fractal_code.multifractal, heteroTerrain: metal_fractal_code.hetero_terrain,
                        hybridMultifractal: metal_fractal_code.hybrid_multifractal, ridgedMultifractal: metal_fractal_code.ridged_multifractal),
                    offset = perlin.Noise.Offset, gain = perlin.Noise.Gain,
                },
            },
            NoiseBasis.Voronoi voronoi => new metal_noise_source_parameters {
                basis = metal_noise_basis_code.voronoi,
                octaves = voronoi.Noise.Octaves.Parameters(),
                dimensions = voronoi.Noise.Dimensions.Key,
                voronoi = new() {
                    feature = voronoi.Noise.Feature.Map(
                        f1: metal_voronoi_feature_code.f1, f2: metal_voronoi_feature_code.f2,
                        distanceToEdge: metal_voronoi_feature_code.distance_to_edge, nSphereRadius: metal_voronoi_feature_code.n_sphere_radius),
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
                    type = wave.Noise.WaveType.Map(
                        bands: metal_wave_type_code.bands, rings: metal_wave_type_code.rings),
                    profile = wave.Noise.Profile.Code(), phase = (float)wave.Noise.Phase.Radians, detail_scale = wave.Noise.DetailScale,
                },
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
            across = lens.Wrap.Across.Code(), down = lens.Wrap.Down.Code(),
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

    extension(VaryingNumber number) {
        internal float Magnitude => float.Abs(float.MaxMagnitude(number.Value, number.Value * number.Least));

        internal metal_varying_parameters Parameters(Func<PixelPass, metal_table_texture> bind)
            => new() { coverage = number.Coverage.Map(bind).IfNone(default(metal_table_texture)), value = number.Value, least = number.Least };
    }

    public static metal_camera_parameters Parameters(this Camera camera) => new() { view_to_world = camera.ViewToWorld, lens = camera.Lens.Parameters() };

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

    public static partial metal_octaves_parameters Parameters(this Octaves source);

    private static partial metal_iris_parameters Map(Iris source);

    internal static partial metal_lens_distortion_parameters Parameters(this LensDistortion source);

    internal static partial Affine_parameters Parameters(this ColorTransform.Affine source);

    internal static Range_parameters Parameters(this ColorTransform.Range range)
        => range.Minimum.Match(
            Some: bottom => range.Maximum.Match(
                Some: top => {
                    float gain = top.In == bottom.In ? 0f : (top.Out - bottom.Out) / (top.In - bottom.In);
                    return new Range_parameters {
                        gain = gain, offset = bottom.Out - bottom.In * gain, low = range.Clamps ? float.MinNumber(bottom.Out, top.Out) : float.NegativeInfinity,
                        high = range.Clamps ? float.MaxNumber(bottom.Out, top.Out) : float.PositiveInfinity,
                    };
                },
                None: () => new Range_parameters { gain = 1f, offset = bottom.Out - bottom.In, low = bottom.Out, high = float.PositiveInfinity }),
            None: () => range.Maximum.Match(
                Some: static top => new Range_parameters { gain = 1f, offset = top.Out - top.In, low = float.NegativeInfinity, high = top.Out },
                None: static () => new Range_parameters { gain = 1f, low = float.NegativeInfinity, high = float.PositiveInfinity }));

    [MapProperty(nameof(PrimaryCorrection.ClampBlack), nameof(Primary_parameters.clamp_black))]
    [MapProperty(nameof(PrimaryCorrection.ClampWhite), nameof(Primary_parameters.clamp_white))]
    internal static partial Primary_parameters Parameters(this PrimaryCorrection source, Vector3 luminance);

    internal static partial Tone_curve_segmented_parameters Parameters(this ToneCurveShape.Segmented source, Tone_curve_parameters tone_curve);

    internal static partial Bright_pass_parameters Parameters(this PositionalOperation.BrightPass source);

    internal static partial Mark_parameters Parameters(this FilmMark source);

    [MapProperty(nameof(ProceduralField.Bolt.BranchAngle), nameof(Bolt_path.spread))]
    internal static partial Bolt_path Parameters(this ProceduralField.Bolt source);

    [MapProperty(nameof(ProceduralField.GlitchOffsets.TearPeriod), nameof(Glitch_offsets.tear_period))]
    internal static partial Glitch_offsets Parameters(this ProceduralField.GlitchOffsets source, metal_scatter_parameters blocks);

    internal static partial Glitch_corruption Parameters(this ProceduralField.GlitchCorruption source, metal_scatter_parameters blocks);

    [MapProperty(nameof(ProceduralField.VideoSync.WrinkleBand), nameof(Video_sync.wrinkle_band))]
    [MapProperty(nameof(ProceduralField.VideoSync.SwitchBand), nameof(Video_sync.switch_band))]
    [MapProperty(nameof(ProceduralField.VideoSync.HeadPeak), nameof(Video_sync.head_peak))]
    internal static partial Video_sync Parameters(this ProceduralField.VideoSync source);

    internal static partial Reference_scene Parameters(this ReferenceLighting source);

    [MapProperty(nameof(PositionalOperation.Snow.HumPhase), nameof(Snow_parameters.hum_phase))]
    internal static partial Snow_parameters Parameters(this PositionalOperation.Snow source, metal_varying_parameters density);

    internal static partial Pose_shake_parameters Parameters(this PoseShake source);

    [MapProperty(nameof(Displacement.Twirl.ArmOffset), nameof(Twirl_parameters.arm_offset))]
    internal static partial Twirl_parameters Parameters(this Displacement.Twirl source);

    internal static partial Bulge_parameters Parameters(this Displacement.Bulge source);

    internal static partial Kaleidoscope_parameters Parameters(this Displacement.Kaleidoscope source);

    internal static partial Phosphor_mask_parameters Parameters(this PhosphorMask source);

    [MapProperty(nameof(ImageFilter.Lines.WidthByStrength), nameof(Lines_parameters.width_by_strength))]
    internal static partial Lines_parameters Parameters(this ImageFilter.Lines source, metal_varying_parameters width);

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;
}
