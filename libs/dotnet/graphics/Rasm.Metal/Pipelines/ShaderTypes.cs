using System.Numerics;
using MetalFX;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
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

public static class ShaderTypes {

    // --- [FLAGS]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
    }

    // --- [ITEMS]

    extension(WrapMode item) {
        internal metal_wrap_mode_code Code
            => item.Map(black: metal_wrap_mode_code.black, clamp: metal_wrap_mode_code.clamp, periodic: metal_wrap_mode_code.periodic, mirror: metal_wrap_mode_code.mirror);
    }

    extension(Sampling item) {
        internal metal_sampling_code Code
            => item.Map(nearest: metal_sampling_code.nearest, linear: metal_sampling_code.linear, cubic: metal_sampling_code.cubic, lanczos: metal_sampling_code.lanczos);
    }

    extension(JpegColor item) {
        internal Jpeg_color_code Code
            => item.Map(
            luminance: Jpeg_color_code.luminance, ratio444: Jpeg_color_code.ratio444, ratio422: Jpeg_color_code.ratio422, ratio420: Jpeg_color_code.ratio420,
            ratio411: Jpeg_color_code.ratio411, ratio410: Jpeg_color_code.ratio410, rgb: Jpeg_color_code.rgb, cmyk: Jpeg_color_code.cmyk, ycck: Jpeg_color_code.ycck);
    }

    extension(MaskOperation item) {
        internal Mask_operation_code Code => item.Map(add: Mask_operation_code.add, subtract: Mask_operation_code.subtract, multiply: Mask_operation_code.multiply);
    }

    extension(BlendingMode item) {
        internal Blending_mode_code Code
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
    }

    extension(ChannelSource item) {
        internal Channel_source_code Code => (Channel_source_code)item.Key;
    }

    extension(GradingStyle item) {
        internal Grading_style_code Code => item.Map(log: Grading_style_code.log, linear: Grading_style_code.linear, video: Grading_style_code.video);
    }

    extension(HueCurveKind item) {
        internal Hue_curve_kind_code Code
            => item.Map(
            hueHue: Hue_curve_kind_code.hue_hue, hueSat: Hue_curve_kind_code.hue_sat, hueLum: Hue_curve_kind_code.hue_lum, lumSat: Hue_curve_kind_code.lum_sat,
            satSat: Hue_curve_kind_code.sat_sat, lumLum: Hue_curve_kind_code.lum_lum, satLum: Hue_curve_kind_code.sat_lum, hueFx: Hue_curve_kind_code.hue_fx);
    }

    extension(Fractal item) {
        internal metal_fractal_code Code
            => item.Map(
            fbm: metal_fractal_code.fbm, multifractal: metal_fractal_code.multifractal, heteroTerrain: metal_fractal_code.hetero_terrain,
            hybridMultifractal: metal_fractal_code.hybrid_multifractal, ridgedMultifractal: metal_fractal_code.ridged_multifractal);
    }

    extension(VoronoiFeature item) {
        internal metal_voronoi_feature_code Code
            => item.Map(
            f1: metal_voronoi_feature_code.f1, f2: metal_voronoi_feature_code.f2,
            distanceToEdge: metal_voronoi_feature_code.distance_to_edge, nSphereRadius: metal_voronoi_feature_code.n_sphere_radius);
    }

    extension(WaveType item) {
        internal metal_wave_type_code Code => item.Map(bands: metal_wave_type_code.bands, rings: metal_wave_type_code.rings);
    }

    extension(WaveProfile item) {
        public metal_wave_profile_code Code
            => item.Map(sine: metal_wave_profile_code.sine, saw: metal_wave_profile_code.saw, triangle: metal_wave_profile_code.triangle, square: metal_wave_profile_code.square);
    }

    extension(Separation item) {
        internal Separation_code Code => item.Map(mono: Separation_code.mono, process: Separation_code.process);
    }

    extension(GlyphColoring item) {
        internal Glyph_coloring_code Code => item.Map(input: Glyph_coloring_code.input, text: Glyph_coloring_code.text, perCell: Glyph_coloring_code.per_cell);
    }

    extension(GradientKind item) {
        internal Gradient_kind_code Code
            => item.Map(linear: Gradient_kind_code.linear, radial: Gradient_kind_code.radial, angular: Gradient_kind_code.angular, box: Gradient_kind_code.box);
    }

    extension(GridPattern item) {
        internal Grid_pattern_code Code
            => item.Map(
                lines: Grid_pattern_code.lines, checker: Grid_pattern_code.checker, brick: Grid_pattern_code.brick, dots: Grid_pattern_code.dots,
                hexagon: Grid_pattern_code.hexagon, triangle: Grid_pattern_code.triangle);
    }

    extension(SpotFunction item) {
        public metal_spot_function_code Code
            => item.Map(
            round: metal_spot_function_code.round, ellipse: metal_spot_function_code.ellipse, diamond: metal_spot_function_code.diamond, square: metal_spot_function_code.square,
            line: metal_spot_function_code.line, wavyLine: metal_spot_function_code.wavy_line, cross: metal_spot_function_code.cross);
    }

    // --- [CASES]

    extension(MaskKey value) {
        internal Mask_key_code Code
            => value switch {
                MaskKey.Alpha => Mask_key_code.alpha,
                MaskKey.Lightness => Mask_key_code.lightness,
                MaskKey.Luminance => Mask_key_code.luminance,
                MaskKey.Clipping => Mask_key_code.clipping,
            };
    }

    extension(ZoneCurve value) {
        internal Zone_curve_code Code
            => value switch {
                ZoneCurve.Identity => Zone_curve_code.identity,
                ZoneCurve.Forward => Zone_curve_code.forward,
                ZoneCurve.Inverse => Zone_curve_code.inverse,
                ZoneCurve.Tailed => Zone_curve_code.tailed,
            };
    }

    extension(LowerSegment value) {
        internal Lower_segment_code Code
            => value switch {
                LowerSegment.Logarithmic => Lower_segment_code.logarithmic,
                LowerSegment.Power => Lower_segment_code.power,
            };
    }

    extension(Projection value) {
        internal metal_projection_code Code
            => value switch {
                Projection.Rectilinear => metal_projection_code.rectilinear,
                Projection.Fitted => metal_projection_code.fitted,
                Projection.Orthographic => metal_projection_code.orthographic,
                Projection.Equirectangular => metal_projection_code.equirectangular,
                Projection.Cylindrical => metal_projection_code.cylindrical,
                Projection.Equidistant => metal_projection_code.equidistant,
                Projection.Equisolid => metal_projection_code.equisolid,
                Projection.Stereographic => metal_projection_code.stereographic,
                Projection.Panini => metal_projection_code.panini,
            };
    }

    extension(NoiseBasis value) {
        internal metal_noise_basis_code Code
            => value switch {
                NoiseBasis.Perlin => metal_noise_basis_code.perlin,
                NoiseBasis.Voronoi => metal_noise_basis_code.voronoi,
                NoiseBasis.Gabor => metal_noise_basis_code.gabor,
                NoiseBasis.Magic => metal_noise_basis_code.magic,
                NoiseBasis.Wave => metal_noise_basis_code.wave,
                NoiseBasis.White => metal_noise_basis_code.white,
            };
    }

    extension(CoordinateMap value) {
        internal Coordinate_map_code Code
            => value switch {
                CoordinateMap.STMap => Coordinate_map_code.st_map,
                CoordinateMap.Offsets => Coordinate_map_code.offsets,
                CoordinateMap.Gradient => Coordinate_map_code.gradient,
                CoordinateMap.Composed => Coordinate_map_code.composed,
                CoordinateMap.Planar => Coordinate_map_code.planar,
                CoordinateMap.Reprojection => Coordinate_map_code.reprojection,
                CoordinateMap.Displacement => Coordinate_map_code.displacement,
                CoordinateMap.Polar => Coordinate_map_code.polar,
                CoordinateMap.Shaken => Coordinate_map_code.shaken,
            };
    }

    extension(Displacement value) {
        internal Displacement_code Code
            => value switch {
                Displacement.Twirl => Displacement_code.twirl,
                Displacement.Bulge => Displacement_code.bulge,
                Displacement.Wave => Displacement_code.wave,
                Displacement.Turbulence => Displacement_code.turbulence,
                Displacement.Kaleidoscope => Displacement_code.kaleidoscope,
            };
    }

    extension(DistanceField value) {
        internal metal_distance_field_code Code
            => value switch {
                DistanceField.Empty => metal_distance_field_code.empty,
                DistanceField.Ellipse => metal_distance_field_code.ellipse,
                DistanceField.Box => metal_distance_field_code.box,
                DistanceField.Polygon => metal_distance_field_code.polygon,
                DistanceField.Ring => metal_distance_field_code.ring,
                DistanceField.Cross => metal_distance_field_code.cross,
                DistanceField.Heart => metal_distance_field_code.heart,
                DistanceField.Triangle => metal_distance_field_code.triangle,
                DistanceField.Capsule => metal_distance_field_code.capsule,
                DistanceField.Placed => metal_distance_field_code.placed,
                DistanceField.Inverted => metal_distance_field_code.inverted,
                DistanceField.Union => metal_distance_field_code.union,
                DistanceField.Difference => metal_distance_field_code.difference,
                DistanceField.Intersection => metal_distance_field_code.intersection,
                DistanceField.Morph => metal_distance_field_code.morph,
            };
    }

    extension(EdgeSource value) {
        internal Level_channel_code Code
            => value switch {
                EdgeSource.Luma => Level_channel_code.luma,
                EdgeSource.Color => Level_channel_code.color,
                EdgeSource.Hue => Level_channel_code.hue,
                EdgeSource.Saturation => Level_channel_code.saturation,
                EdgeSource.Value => Level_channel_code.value,
                EdgeSource.Alpha => Level_channel_code.alpha,
            };
    }

    // --- [RECORDS]

    extension(HashSeed seed) {
        public metal_seed_parameters Parameters => ParameterMaps.Map(seed);
    }

    extension(Octaves octaves) {
        public metal_octaves_parameters Parameters => ParameterMaps.Map(octaves);
    }

    extension(Iris iris) {
        public metal_iris_parameters Parameters => ParameterMaps.Map(iris) with { rotation = (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades) };
    }

    extension(NoiseSource source) {
        public Fin<metal_noise_source_parameters> Parameters(double time) {
            metal_noise_source_parameters basis = source.Basis.Parameters;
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
                    && float.IsFinite(driftX) && float.IsFinite(driftY) && float.IsFinite(evolution),
                    ImagingReason.Range, (time, scaleX, scaleY, source.DriftX, source.DriftY, source.Evolution))
                .Map(_ => basis with { scale_x = scaleX, scale_y = scaleY, drift_x = driftX, drift_y = driftY, evolution = evolution });

            static float Turns(float rate, double elapsed, double period) {
                double travel = rate * elapsed;
                double residual = double.FusedMultiplyAdd(rate, elapsed, -travel);
                double wrapped = (travel % period + residual % period) % period;
                return (float)(wrapped / period);
            }
        }
    }

    extension(NoiseBasis basis) {
        public metal_noise_source_parameters Parameters
            => (basis switch {
                NoiseBasis.Perlin perlin => new metal_noise_source_parameters {
                    octaves = perlin.Noise.Octaves.Parameters,
                    distortion = perlin.Noise.Distortion,
                    dimensions = perlin.Noise.Dimensions.Key,
                    perlin = new() { fractal = perlin.Noise.Fractal.Code, offset = perlin.Noise.Offset, gain = perlin.Noise.Gain },
                },
                NoiseBasis.Voronoi voronoi => new metal_noise_source_parameters {
                    octaves = voronoi.Noise.Octaves.Parameters,
                    dimensions = voronoi.Noise.Dimensions.Key,
                    voronoi = new() {
                        feature = voronoi.Noise.Feature.Code, exponent = voronoi.Noise.Exponent, randomness = voronoi.Noise.Randomness, smoothness = voronoi.Noise.Smoothness,
                    },
                },
                NoiseBasis.Gabor gabor => new metal_noise_source_parameters {
                    dimensions = gabor.Noise.Dimensions.Key,
                    gabor = new() {
                        frequency = gabor.Noise.Frequency, anisotropy = gabor.Noise.Anisotropy,
                        orientation = (float)double.Ieee754Remainder(gabor.Noise.Orientation.Radians, double.Tau),
                    },
                },
                NoiseBasis.Magic magic => new metal_noise_source_parameters {
                    distortion = magic.Noise.Distortion, dimensions = NoiseDimensions.Three.Key, magic = new() { depth = (uint)magic.Noise.Depth },
                },
                NoiseBasis.Wave wave => new metal_noise_source_parameters {
                    octaves = wave.Noise.Octaves.Parameters,
                    distortion = wave.Noise.Distortion,
                    dimensions = wave.Noise.Dimensions.Key,
                    wave = new() {
                        type = wave.Noise.WaveType.Code, profile = wave.Noise.Profile.Code, phase = (float)wave.Noise.Phase.Radians, detail_scale = wave.Noise.DetailScale,
                    },
                },
                NoiseBasis.White white => new metal_noise_source_parameters { dimensions = white.Dimensions.Key },
            }) with { scale_x = 1f, scale_y = 1f, basis = basis.Code };
    }

    extension(LogCurve curve) {
        internal Log_curve_parameters Parameters
            => ParameterMaps.Map(curve) with {
                has_camera = curve.Camera.IsSome.Flag,
                lin_side_break = curve.Camera.Map(static camera => camera.LinSideBreak).IfNone(Vector3.Zero),
                linear_slope = curve.Camera.Map(static camera => camera.LinearSlope).IfNone(Vector3.Zero),
                log2_slope = curve.LogSideSlope / float.Log2(curve.Base),
            };
    }

    extension(DynamicRange range) {
        internal Dynamic_range_parameters Parameters => new() { white = (float)range.WhiteLuminance, peak = (float)range.MaxLuminance };
    }

    extension(GamutCompression compression) {
        internal Vector3 Scale {
            get {
                Vector3 headroom = Vector3.One - compression.Threshold;
                return headroom / Vector3.Exp(
                    Vector3.Log(Vector3.One - Vector3.Exp(Vector3.Log(headroom / (compression.Limit - compression.Threshold)) * compression.Power)) / compression.Power);
            }
        }
    }

    extension(GradingStyle style) {
        internal Grading_style_parameters Parameters
            => new() {
                saturation_scale = style.SaturationScale, style = style.Code,
                encoding = style.Encoding.Map(static encoding => encoding.Parameters).IfNone(new Log_curve_parameters()),
            };
    }

    extension(Projection lens) {
        public metal_projection_parameters Parameters
            => (lens, new metal_projection_parameters {
                kind = lens.Code, upright = lens.Upright.Flag, width = (uint)lens.Extent.Width, height = (uint)lens.Extent.Height,
                across = lens.Wrap.Across.Code, down = lens.Wrap.Down.Code,
                alpha = 1f,
            }) switch {
                (Projection.Rectilinear rectilinear, var header) => Windowed(header, rectilinear.Window, rectilinear.Distortion),
                (Projection.Fitted fitted, var header) => Windowed(header, fitted.Distorted.Window, fitted.Distorted.Distortion) with { alpha = fitted.Alpha },
                (Projection.Orthographic orthographic, var header) => Windowed(header, orthographic.Window, None),
                (Projection.Equirectangular, var header) => header,
                (Projection.Cylindrical cylindrical, var header) => Windowed(header, cylindrical.Window, None),
                (Projection.Equidistant equidistant, var header) => header with { sweep = (float)equidistant.Sweep.Radians },
                (Projection.Equisolid equisolid, var header) => header with { sweep = (float)equisolid.Sweep.Radians, focal_ratio = (float)equisolid.FocalRatio },
                (Projection.Stereographic stereographic, var header) => header with { sweep = (float)stereographic.Sweep.Radians },
                (Projection.Panini panini, var header) => header with { sweep = (float)panini.Field.Radians, panini = new Vector2(panini.Distance, panini.Compression) },
            };
    }

    extension(VaryingNumber number) {
        internal float Magnitude => float.Abs(float.MaxMagnitude(number.Value, number.Value * number.Least));

        internal metal_varying_parameters Parameters(Func<PixelPass, metal_table_texture> bind)
            => new() { coverage = number.Coverage.Map(bind).IfNone(default(metal_table_texture)), value = number.Value, least = number.Least };
    }

    extension(Camera camera) {
        public metal_camera_parameters Parameters => new() { view_to_world = camera.ViewToWorld, lens = camera.Lens.Parameters };
    }

    private static metal_projection_parameters Windowed(metal_projection_parameters parameters, ViewWindow window, Option<LensDistortion> distortion)
        => parameters with {
            center = window.Center,
            size = window.Size,
            has_distortion = distortion.IsSome.Flag,
            distortion = distortion.Map(ParameterMaps.Map).IfNone(new metal_lens_distortion_parameters()),
        };
}

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseInsensitive)]
internal static partial class ParameterMaps {
    [MapEnum(EnumMappingStrategy.ByValueCheckDefined)]
    internal static partial Pixel_alpha_composition_mode_code Code(this AlphaComposition value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial Lut_interpolation_code Code(this LutInterpolation value);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial MTLFXSpatialScalerColorProcessingMode Code(this UpscaleColorMode value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial metal_denoise_quality Code(this DenoiseQuality value);

    internal static partial metal_seed_parameters Map(HashSeed source);

    internal static partial metal_octaves_parameters Map(Octaves source);

    internal static partial metal_iris_parameters Map(Iris source);

    internal static partial metal_lens_distortion_parameters Map(LensDistortion source);

    [MapperIgnoreTarget(nameof(Log_curve_parameters.has_camera), Justification = "Derived from Camera option in ShaderTypes")]
    [MapperIgnoreTarget(nameof(Log_curve_parameters.lin_side_break), Justification = "Derived from Camera option in ShaderTypes")]
    [MapperIgnoreTarget(nameof(Log_curve_parameters.linear_slope), Justification = "Derived from Camera option in ShaderTypes")]
    [MapperIgnoreTarget(nameof(Log_curve_parameters.log2_slope), Justification = "Derived from LogSideSlope and Base in ShaderTypes")]
    [MapProperty(nameof(LogCurve.LogSideOffset), nameof(Log_curve_parameters.log_side_offset))]
    [MapProperty(nameof(LogCurve.LinSideSlope), nameof(Log_curve_parameters.lin_side_slope))]
    [MapProperty(nameof(LogCurve.LinSideOffset), nameof(Log_curve_parameters.lin_side_offset))]
    internal static partial Log_curve_parameters Map(LogCurve source);

    internal static partial Affine_parameters Map(ColorTransform.Affine source);

    internal static Range_parameters Map(ColorTransform.Range range)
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

    [MapperIgnoreTarget(nameof(Primary_parameters.luminance), Justification = "Supplied by working gamut in ShaderCalls")]
    [MapProperty(nameof(PrimaryCorrection.ClampBlack), nameof(Primary_parameters.clamp_black))]
    [MapProperty(nameof(PrimaryCorrection.ClampWhite), nameof(Primary_parameters.clamp_white))]
    internal static partial Primary_parameters Map(PrimaryCorrection source);

    [MapperIgnoreTarget(nameof(Film_parameters.has_black_point), Justification = "Derived from BlackPoint option in ShaderCalls")]
    [MapperIgnoreTarget(nameof(Film_parameters.black_point), Justification = "Derived from BlackPoint option in ShaderCalls")]
    [MapperIgnoreTarget(nameof(Film_parameters.extension), Justification = "Supplied by ColorTransform.Film in ShaderCalls")]
    [MapperIgnoreTarget(nameof(Film_parameters.back), Justification = "Supplied by ColorTransform.Film in ShaderCalls")]
    [MapProperty(nameof(FilmStock.PreExposure), nameof(Film_parameters.pre_exposure))]
    [MapProperty(nameof(FilmStock.PreFilter), nameof(Film_parameters.pre_filter))]
    [MapProperty(nameof(FilmStock.LogRange), nameof(Film_parameters.log_range))]
    [MapProperty(nameof(FilmStock.NegativeExposure), nameof(Film_parameters.negative_exposure))]
    [MapProperty(nameof(FilmStock.NegativeDensity), nameof(Film_parameters.negative_density))]
    [MapProperty(nameof(FilmStock.PrintExposure), nameof(Film_parameters.print_exposure))]
    [MapProperty(nameof(FilmStock.PrintDensity), nameof(Film_parameters.print_density))]
    [MapProperty(nameof(FilmStock.PostFilter), nameof(Film_parameters.post_filter))]
    [MapProperty(nameof(FilmStock.MidtoneSaturation), nameof(Film_parameters.midtone_saturation))]
    [MapProperty(nameof(FilmStock.MidtoneWindow), nameof(Film_parameters.midtone_window))]
    internal static partial Film_parameters Map(FilmStock source);

    [MapperIgnoreTarget(nameof(Tone_curve_segmented_parameters.tone_curve), Justification = "Supplied by ToneCurve in ShaderCalls")]
    internal static partial Tone_curve_segmented_parameters Map(ToneCurveShape.Segmented source);

    internal static partial Bright_pass_parameters Map(PositionalOperation.BrightPass source);

    internal static partial Mark_parameters Map(FilmMark source);

    [MapProperty(nameof(ProceduralField.Bolt.BranchAngle), nameof(Bolt_path.spread))]
    internal static partial Bolt_path Map(ProceduralField.Bolt source);

    [MapProperty(nameof(ProceduralField.GlitchOffsets.TearPeriod), nameof(Glitch_offsets.tear_period))]
    internal static partial Glitch_offsets Map(ProceduralField.GlitchOffsets source, metal_scatter_parameters blocks);

    internal static partial Glitch_corruption Map(ProceduralField.GlitchCorruption source, metal_scatter_parameters blocks);

    [MapProperty(nameof(ProceduralField.VideoSync.WrinkleBand), nameof(Video_sync.wrinkle_band))]
    [MapProperty(nameof(ProceduralField.VideoSync.SwitchBand), nameof(Video_sync.switch_band))]
    [MapProperty(nameof(ProceduralField.VideoSync.HeadPeak), nameof(Video_sync.head_peak))]
    internal static partial Video_sync Map(ProceduralField.VideoSync source);

    internal static partial Reference_scene Map(ReferenceLighting source);

    [MapProperty(nameof(PositionalOperation.Snow.HumPhase), nameof(Snow_parameters.hum_phase))]
    internal static partial Snow_parameters Map(PositionalOperation.Snow source, metal_varying_parameters density);

    internal static partial Pose_shake_parameters Map(PoseShake source);

    [MapProperty(nameof(Displacement.Twirl.ArmOffset), nameof(Twirl_parameters.arm_offset))]
    internal static partial Twirl_parameters Map(Displacement.Twirl source);

    internal static partial Bulge_parameters Map(Displacement.Bulge source);

    internal static partial Kaleidoscope_parameters Map(Displacement.Kaleidoscope source);

    internal static partial Phosphor_mask_parameters Map(PhosphorMask source);

    [MapProperty(nameof(ImageFilter.Lines.WidthByStrength), nameof(Lines_parameters.width_by_strength))]
    internal static partial Lines_parameters Map(ImageFilter.Lines source, metal_varying_parameters width);

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;
}
