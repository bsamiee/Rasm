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
using Rasm.Metal.Pipelines;
using Riok.Mapperly.Abstractions;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShaderTypes {

    // --- [FLAGS]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
    }

    // --- [ITEMS]

    extension(WrapMode item) {
        internal WrapModeCode Code => item.Map(black: WrapModeCode.Black, clamp: WrapModeCode.Clamp, periodic: WrapModeCode.Periodic, mirror: WrapModeCode.Mirror);
    }

    extension(Sampling item) {
        internal SamplingCode Code => item.Map(nearest: SamplingCode.Nearest, linear: SamplingCode.Linear, cubic: SamplingCode.Cubic, lanczos: SamplingCode.Lanczos);
    }

    extension(JpegColor item) {
        internal JpegColorCode Code => item.Map(
            luminance: JpegColorCode.Luminance, ratio444: JpegColorCode.Ratio444, ratio422: JpegColorCode.Ratio422, ratio420: JpegColorCode.Ratio420,
            ratio411: JpegColorCode.Ratio411, ratio410: JpegColorCode.Ratio410, rgb: JpegColorCode.Rgb, cmyk: JpegColorCode.Cmyk, ycck: JpegColorCode.Ycck);
    }

    extension(MaskOperation item) {
        internal MaskOperationCode Code => item.Map(add: MaskOperationCode.Add, subtract: MaskOperationCode.Subtract, multiply: MaskOperationCode.Multiply);
    }

    extension(BlendingMode item) {
        internal BlendingModeCode Code => item.Map(
            normal: BlendingModeCode.Normal, multiply: BlendingModeCode.Multiply, screen: BlendingModeCode.Screen, overlay: BlendingModeCode.Overlay, darken: BlendingModeCode.Darken,
            lighten: BlendingModeCode.Lighten, colorDodge: BlendingModeCode.ColorDodge, colorBurn: BlendingModeCode.ColorBurn, hardLight: BlendingModeCode.HardLight,
            softLight: BlendingModeCode.SoftLight, difference: BlendingModeCode.Difference, exclusion: BlendingModeCode.Exclusion, hue: BlendingModeCode.Hue,
            saturation: BlendingModeCode.Saturation, color: BlendingModeCode.Color, luminosity: BlendingModeCode.Luminosity, add: BlendingModeCode.Add,
            subtract: BlendingModeCode.Subtract, divide: BlendingModeCode.Divide, linearLight: BlendingModeCode.LinearLight, dissolve: BlendingModeCode.Dissolve,
            linearBurn: BlendingModeCode.LinearBurn, darkerColor: BlendingModeCode.DarkerColor, lighterColor: BlendingModeCode.LighterColor, vividLight: BlendingModeCode.VividLight,
            pinLight: BlendingModeCode.PinLight, hardMix: BlendingModeCode.HardMix);
    }

    extension(ChannelSource item) {
        internal ChannelSourceCode Code => (ChannelSourceCode)item.Key;
    }

    extension(GradingStyle item) {
        internal GradingStyleCode Code => item.Map(log: GradingStyleCode.Log, linear: GradingStyleCode.Linear, video: GradingStyleCode.Video);
    }

    extension(HueCurveKind item) {
        internal HueCurveKindCode Code => item.Map(
            hueHue: HueCurveKindCode.HueHue, hueSat: HueCurveKindCode.HueSat, hueLum: HueCurveKindCode.HueLum, lumSat: HueCurveKindCode.LumSat,
            satSat: HueCurveKindCode.SatSat, lumLum: HueCurveKindCode.LumLum, satLum: HueCurveKindCode.SatLum, hueFx: HueCurveKindCode.HueFx);
    }

    extension(Fractal item) {
        internal FractalCode Code => item.Map(
            fbm: FractalCode.Fbm, multifractal: FractalCode.Multifractal, heteroTerrain: FractalCode.HeteroTerrain,
            hybridMultifractal: FractalCode.HybridMultifractal, ridgedMultifractal: FractalCode.RidgedMultifractal);
    }

    extension(VoronoiFeature item) {
        internal VoronoiFeatureCode Code => item.Map(
            f1: VoronoiFeatureCode.F1, f2: VoronoiFeatureCode.F2, distanceToEdge: VoronoiFeatureCode.DistanceToEdge, nSphereRadius: VoronoiFeatureCode.NSphereRadius);
    }

    extension(WaveType item) {
        internal WaveTypeCode Code => item.Map(bands: WaveTypeCode.Bands, rings: WaveTypeCode.Rings);
    }

    extension(WaveProfile item) {
        public WaveProfileCode Code => item.Map(sine: WaveProfileCode.Sine, saw: WaveProfileCode.Saw, triangle: WaveProfileCode.Triangle, square: WaveProfileCode.Square);
    }

    extension(SpotFunction item) {
        public SpotFunctionCode Code => item.Map(
            round: SpotFunctionCode.Round, ellipse: SpotFunctionCode.Ellipse, diamond: SpotFunctionCode.Diamond, square: SpotFunctionCode.Square,
            line: SpotFunctionCode.Line, wavyLine: SpotFunctionCode.WavyLine, cross: SpotFunctionCode.Cross);
    }

    // --- [CASES]

    extension(MaskKey value) {
        internal MaskKeyCode Code => value.Map(alpha: MaskKeyCode.Alpha, lightness: MaskKeyCode.Lightness, luminance: MaskKeyCode.Luminance, clipping: MaskKeyCode.Clipping);
    }

    extension(ZoneCurve value) {
        internal ZoneCurveCode Code => value.Map(identity: ZoneCurveCode.Identity, forward: ZoneCurveCode.Forward, inverse: ZoneCurveCode.Inverse, tailed: ZoneCurveCode.Tailed);
    }

    extension(LowerSegment value) {
        internal LowerSegmentCode Code => value.Map(logarithmic: LowerSegmentCode.Logarithmic, power: LowerSegmentCode.Power);
    }

    extension(Projection value) {
        internal ProjectionCode Code => value.Map(
            rectilinear: ProjectionCode.Rectilinear, fitted: ProjectionCode.Fitted, orthographic: ProjectionCode.Orthographic, equirectangular: ProjectionCode.Equirectangular,
            cylindrical: ProjectionCode.Cylindrical, equidistant: ProjectionCode.Equidistant, equisolid: ProjectionCode.Equisolid,
            stereographic: ProjectionCode.Stereographic, panini: ProjectionCode.Panini);
    }

    extension(NoiseBasis value) {
        internal NoiseBasisCode Code => value.Map(
            perlin: NoiseBasisCode.Perlin, voronoi: NoiseBasisCode.Voronoi, gabor: NoiseBasisCode.Gabor,
            magic: NoiseBasisCode.Magic, wave: NoiseBasisCode.Wave, white: NoiseBasisCode.White);
    }

    extension(CoordinateMap value) {
        internal CoordinateMapCode Code => value.Map(
            stMap: CoordinateMapCode.STMap, offsets: CoordinateMapCode.Offsets, gradient: CoordinateMapCode.Gradient, composed: CoordinateMapCode.Composed,
            planar: CoordinateMapCode.Planar, reprojection: CoordinateMapCode.Reprojection, displacement: CoordinateMapCode.Displacement,
            polar: CoordinateMapCode.Polar, shaken: CoordinateMapCode.Shaken);
    }

    extension(Displacement value) {
        internal DisplacementCode Code => value.Map(
            twirl: DisplacementCode.Twirl, bulge: DisplacementCode.Bulge, wave: DisplacementCode.Wave,
            turbulence: DisplacementCode.Turbulence, kaleidoscope: DisplacementCode.Kaleidoscope);
    }

    extension(DistanceField value) {
        internal DistanceFieldCode Code => value.Map(
            empty: DistanceFieldCode.Empty, ellipse: DistanceFieldCode.Ellipse, box: DistanceFieldCode.Box, polygon: DistanceFieldCode.Polygon, ring: DistanceFieldCode.Ring,
            cross: DistanceFieldCode.Cross, heart: DistanceFieldCode.Heart, triangle: DistanceFieldCode.Triangle, capsule: DistanceFieldCode.Capsule, placed: DistanceFieldCode.Placed,
            inverted: DistanceFieldCode.Inverted, union: DistanceFieldCode.Union, difference: DistanceFieldCode.Difference,
            intersection: DistanceFieldCode.Intersection, morph: DistanceFieldCode.Morph);
    }

    // --- [RECORDS]

    extension(HashSeed seed) {
        public SeedParameters Parameters => ParameterMaps.Map(seed);
    }

    extension(Octaves octaves) {
        public OctavesParameters Parameters => ParameterMaps.Map(octaves);
    }

    extension(Iris iris) {
        public IrisParameters Parameters => ParameterMaps.Map(iris) with { Rotation = (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades) };
    }

    extension(NoiseSource source) {
        public Fin<NoiseSourceParameters> Parameters(double time) {
            NoiseSourceParameters basis = source.Basis.Parameters;
            bool wave = source.Basis is NoiseBasis.Wave;
            bool rings = source.Basis is NoiseBasis.Wave { Noise.WaveType: var waveType } && waveType == WaveType.Rings;
            bool bands = wave && !rings && basis.Distortion is 0f;
            bool usesY = rings || (basis.Dimensions > 1 && !bands);
            float scaleX = source.ScaleX;
            float scaleY = usesY ? (float)source.ScaleY : 1f;
            float driftX = bands ? Turns(source.DriftX, time, scaleX) : (float)(source.DriftX * time);
            float driftY = usesY ? (float)(source.DriftY * time) : 0f;
            float evolution = wave ? Turns(source.Evolution, time, 1d) : basis.Dimensions > 2 ? (float)(source.Evolution * time) : 0f;
            return Fault.Unless(
                    double.IsFinite(time) && float.IsNormal(scaleX) && float.IsNormal(scaleY)
                    && float.IsFinite(source.DriftX) && float.IsFinite(source.DriftY) && float.IsFinite(source.Evolution)
                    && float.IsFinite(driftX) && float.IsFinite(driftY) && float.IsFinite(evolution),
                    ImagingReason.Range, (time, scaleX, scaleY, source.DriftX, source.DriftY, source.Evolution))
                .Map(_ => basis with { ScaleX = scaleX, ScaleY = scaleY, DriftX = driftX, DriftY = driftY, Evolution = evolution });

            static float Turns(float rate, double elapsed, double period) {
                double travel = rate * elapsed;
                double residual = double.FusedMultiplyAdd(rate, elapsed, -travel);
                double wrapped = ((travel % period) + (residual % period)) % period;
                return (float)(wrapped / period);
            }
        }
    }

    extension(NoiseBasis basis) {
        public NoiseSourceParameters Parameters =>
            basis.Switch(
                new NoiseSourceParameters { ScaleX = 1f, ScaleY = 1f, Basis = basis.Code },
                perlin: static (parameters, perlin) => parameters with {
                    Octaves = perlin.Noise.Octaves.Parameters,
                    Distortion = perlin.Noise.Distortion,
                    First = perlin.Noise.Offset,
                    Second = perlin.Noise.Gain,
                    Dimensions = perlin.Noise.Dimensions.Key,
                    Variant = (uint)perlin.Noise.Fractal.Code,
                },
                voronoi: static (parameters, voronoi) => parameters with {
                    Octaves = voronoi.Noise.Octaves.Parameters,
                    First = voronoi.Noise.Exponent,
                    Second = voronoi.Noise.Randomness,
                    Third = voronoi.Noise.Smoothness,
                    Dimensions = voronoi.Noise.Dimensions.Key,
                    Variant = (uint)voronoi.Noise.Feature.Code,
                },
                gabor: static (parameters, gabor) => parameters with {
                    First = gabor.Noise.Frequency,
                    Second = gabor.Noise.Anisotropy,
                    Third = (float)double.Ieee754Remainder(gabor.Noise.Orientation.Radians, double.Tau),
                    Dimensions = gabor.Noise.Dimensions.Key,
                },
                magic: static (parameters, magic) => parameters with { Distortion = magic.Noise.Distortion, Dimensions = NoiseDimensions.Three.Key, Variant = (uint)magic.Noise.Depth },
                wave: static (parameters, wave) => parameters with {
                    Octaves = wave.Noise.Octaves.Parameters,
                    Distortion = wave.Noise.Distortion,
                    First = (float)wave.Noise.Phase.Radians,
                    Second = wave.Noise.DetailScale,
                    Dimensions = wave.Noise.Dimensions.Key,
                    Variant = (uint)wave.Noise.WaveType.Code,
                    Profile = wave.Noise.Profile.Code,
                },
                white: static (parameters, white) => parameters with { Dimensions = white.Dimensions.Key });
    }

    extension(LogCurve curve) {
        internal LogCurveParameters Parameters =>
            ParameterMaps.Map(curve) with {
                HasCamera = curve.Camera.IsSome.Flag,
                LinSideBreak = curve.Camera.Map(static camera => camera.LinSideBreak).IfNone(Vector3.Zero),
                LinearSlope = curve.Camera.Map(static camera => camera.LinearSlope).IfNone(Vector3.Zero),
            };
    }

    extension(DynamicRange range) {
        internal DynamicRangeParameters Parameters => new() { White = (float)range.WhiteLuminance, Peak = (float)range.MaxLuminance };
    }

    extension(GradingStyle style) {
        internal GradingStyleParameters Parameters =>
            new() {
                SaturationScale = style.SaturationScale, Style = style.Code, Encoding = style.Encoding.Map(static encoding => encoding.Parameters).IfNone(new LogCurveParameters()),
            };
    }

    extension(Projection lens) {
        public ProjectionParameters Parameters =>
            lens.Switch(
                new ProjectionParameters {
                    Kind = lens.Code, Upright = lens.Upright.Flag, Width = (uint)lens.Extent.Width, Height = (uint)lens.Extent.Height, Across = lens.Wrap.Across.Code, Down = lens.Wrap.Down.Code,
                    Alpha = 1f,
                },
                rectilinear: static (parameters, rectilinear) => Windowed(parameters, rectilinear.Window, rectilinear.Distortion),
                fitted: static (parameters, fitted) => Windowed(parameters, fitted.Distorted.Window, fitted.Distorted.Distortion) with { Alpha = fitted.Alpha },
                orthographic: static (parameters, orthographic) => Windowed(parameters, orthographic.Window, None),
                equirectangular: static (parameters, _) => parameters,
                cylindrical: static (parameters, cylindrical) => Windowed(parameters, cylindrical.Window, None),
                equidistant: static (parameters, equidistant) => parameters with { Sweep = (float)equidistant.Sweep.Radians },
                equisolid: static (parameters, equisolid) => parameters with { Sweep = (float)equisolid.Sweep.Radians, FocalRatio = (float)equisolid.FocalRatio },
                stereographic: static (parameters, stereographic) => parameters with { Sweep = (float)stereographic.Sweep.Radians },
                panini: static (parameters, panini) => parameters with { Sweep = (float)panini.Field.Radians, Panini = new Vector2(panini.Distance, panini.Compression) });
    }

    extension(Camera camera) {
        public CameraParameters Parameters => new() { ViewToWorld = camera.ViewToWorld, Lens = camera.Lens.Parameters };
    }

    private static ProjectionParameters Windowed(ProjectionParameters parameters, ViewWindow window, Option<LensDistortion> distortion) =>
        parameters with {
            Center = window.Center,
            Size = window.Size,
            HasDistortion = distortion.IsSome.Flag,
            Distortion = distortion.Map(ParameterMaps.Map).IfNone(new LensDistortionParameters()),
        };
}

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target)]
internal static partial class ParameterMaps {
    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial PixelAlphaCompositionModeCode Code(this AlphaComposition value);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial LutInterpolationCode Code(this LutInterpolation value);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial MTLFXSpatialScalerColorProcessingMode Code(this UpscaleColorMode value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial rasm_metal_denoise_quality Code(this DenoiseQuality value);

    internal static partial SeedParameters Map(HashSeed source);

    internal static partial OctavesParameters Map(Octaves source);

    internal static partial IrisParameters Map(Iris source);

    internal static partial LensDistortionParameters Map(LensDistortion source);

    [MapperIgnoreTarget(nameof(LogCurveParameters.HasCamera), Justification = "Derived from Camera option in ShaderTypes")]
    [MapperIgnoreTarget(nameof(LogCurveParameters.LinSideBreak), Justification = "Derived from Camera option in ShaderTypes")]
    [MapperIgnoreTarget(nameof(LogCurveParameters.LinearSlope), Justification = "Derived from Camera option in ShaderTypes")]
    internal static partial LogCurveParameters Map(LogCurve source);

    internal static partial AffineParameters Map(ColorTransform.Affine source);

    [MapperIgnoreTarget(nameof(PrimaryParameters.Luminance), Justification = "Supplied by working gamut in ShaderCalls")]
    internal static partial PrimaryParameters Map(PrimaryCorrection source);

    [MapperIgnoreTarget(nameof(FilmParameters.HasBlackPoint), Justification = "Derived from BlackPoint option in ShaderCalls")]
    [MapperIgnoreTarget(nameof(FilmParameters.BlackPoint), Justification = "Derived from BlackPoint option in ShaderCalls")]
    [MapperIgnoreTarget(nameof(FilmParameters.Extension), Justification = "Supplied by ColorTransform.Film in ShaderCalls")]
    [MapperIgnoreTarget(nameof(FilmParameters.Back), Justification = "Supplied by ColorTransform.Film in ShaderCalls")]
    internal static partial FilmParameters Map(FilmStock source);

    [MapperIgnoreTarget(nameof(ToneCurveSegmentedParameters.ToneCurve), Justification = "Supplied by ToneCurve in ShaderCalls")]
    internal static partial ToneCurveSegmentedParameters Map(ToneCurveShape.Segmented source);

    internal static partial BrightPassParameters Map(PositionalOperation.BrightPass source);

    internal static partial SnowParameters Map(PositionalOperation.Snow source);

    internal static partial PoseShakeParameters Map(PoseShake source);

    [MapperIgnoreTarget(nameof(SurfaceRaindropsParameters.Surface), Justification = "Supplied by ProceduralField.Surface in ShaderCalls")]
    internal static partial SurfaceRaindropsParameters Map(GlassSurface.Raindrops source);

    internal static partial TwirlParameters Map(Displacement.Twirl source);

    internal static partial BulgeParameters Map(Displacement.Bulge source);

    internal static partial KaleidoscopeParameters Map(Displacement.Kaleidoscope source);

    internal static partial PhosphorMaskParameters Map(PhosphorMask source);

    internal static partial KuwaharaSectorsParameters Map(ImageFilter.KuwaharaSectors source);

    internal static partial LinesParameters Map(ImageFilter.Lines source);

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;
}
