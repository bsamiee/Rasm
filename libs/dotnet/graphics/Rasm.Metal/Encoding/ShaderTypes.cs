using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using SixLabors.ImageSharp.PixelFormats;
using Riok.Mapperly.Abstractions;
using TinyEXR;
using Wacton.Unicolour;

namespace Rasm.Metal.Encoding;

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
        internal JpegColorCode Code =>
            item.Map(
                luminance: JpegColorCode.Luminance, ratio444: JpegColorCode.Ratio444, ratio422: JpegColorCode.Ratio422, ratio420: JpegColorCode.Ratio420, ratio411: JpegColorCode.Ratio411,
                ratio410: JpegColorCode.Ratio410, rgb: JpegColorCode.Rgb, cmyk: JpegColorCode.Cmyk, ycck: JpegColorCode.Ycck);
    }

    extension(MaskOperation item) {
        internal MaskOperationCode Code => item.Map(add: MaskOperationCode.Add, subtract: MaskOperationCode.Subtract, multiply: MaskOperationCode.Multiply);
    }

    extension(BlendingMode item) {
        internal BlendingModeCode Code =>
            item.Map(
                normal: BlendingModeCode.Normal, multiply: BlendingModeCode.Multiply, screen: BlendingModeCode.Screen, overlay: BlendingModeCode.Overlay, darken: BlendingModeCode.Darken,
                lighten: BlendingModeCode.Lighten, colorDodge: BlendingModeCode.ColorDodge, colorBurn: BlendingModeCode.ColorBurn, hardLight: BlendingModeCode.HardLight,
                softLight: BlendingModeCode.SoftLight, difference: BlendingModeCode.Difference, exclusion: BlendingModeCode.Exclusion, hue: BlendingModeCode.Hue,
                saturation: BlendingModeCode.Saturation, color: BlendingModeCode.Color, luminosity: BlendingModeCode.Luminosity, add: BlendingModeCode.Add,
                subtract: BlendingModeCode.Subtract, divide: BlendingModeCode.Divide, linearLight: BlendingModeCode.LinearLight, dissolve: BlendingModeCode.Dissolve,
                linearBurn: BlendingModeCode.LinearBurn, darkerColor: BlendingModeCode.DarkerColor, lighterColor: BlendingModeCode.LighterColor, vividLight: BlendingModeCode.VividLight,
                pinLight: BlendingModeCode.PinLight, hardMix: BlendingModeCode.HardMix);
    }

    extension(ChannelSource item) {
        internal ChannelSourceCode Code =>
            item.Map(
                inputRed: ChannelSourceCode.InputRed, inputGreen: ChannelSourceCode.InputGreen, inputBlue: ChannelSourceCode.InputBlue, inputAlpha: ChannelSourceCode.InputAlpha,
                sourceRed: ChannelSourceCode.SourceRed, sourceGreen: ChannelSourceCode.SourceGreen, sourceBlue: ChannelSourceCode.SourceBlue, sourceAlpha: ChannelSourceCode.SourceAlpha);
    }

    extension(GradingStyle item) {
        internal GradingStyleCode Code => item.Map(log: GradingStyleCode.Log, linear: GradingStyleCode.Linear, video: GradingStyleCode.Video);
    }

    extension(HueCurveKind item) {
        internal HueCurveKindCode Code =>
            item.Map(
                hueHue: HueCurveKindCode.HueHue, hueSat: HueCurveKindCode.HueSat, hueLum: HueCurveKindCode.HueLum, lumSat: HueCurveKindCode.LumSat, satSat: HueCurveKindCode.SatSat,
                lumLum: HueCurveKindCode.LumLum, satLum: HueCurveKindCode.SatLum, hueFx: HueCurveKindCode.HueFx);
    }

    extension(Fractal item) {
        internal FractalCode Code =>
            item.Map(
                fbm: FractalCode.Fbm, multifractal: FractalCode.Multifractal, heteroTerrain: FractalCode.HeteroTerrain, hybridMultifractal: FractalCode.HybridMultifractal,
                ridgedMultifractal: FractalCode.RidgedMultifractal);
    }

    extension(VoronoiFeature item) {
        internal VoronoiFeatureCode Code =>
            item.Map(f1: VoronoiFeatureCode.F1, f2: VoronoiFeatureCode.F2, distanceToEdge: VoronoiFeatureCode.DistanceToEdge, nSphereRadius: VoronoiFeatureCode.NSphereRadius);
    }

    extension(WaveForm item) {
        internal WaveFormCode Code => item.Map(bands: WaveFormCode.Bands, rings: WaveFormCode.Rings);
    }

    extension(WaveProfile item) {
        public WaveProfileCode Code => item.Map(sine: WaveProfileCode.Sine, saw: WaveProfileCode.Saw, triangle: WaveProfileCode.Triangle, square: WaveProfileCode.Square);
    }

    extension(SpotFunction item) {
        public SpotFunctionCode Code =>
            item.Map(
                round: SpotFunctionCode.Round, ellipse: SpotFunctionCode.Ellipse, diamond: SpotFunctionCode.Diamond, square: SpotFunctionCode.Square, line: SpotFunctionCode.Line,
                wavyLine: SpotFunctionCode.WavyLine, cross: SpotFunctionCode.Cross);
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
        internal ProjectionCode Code =>
            value.Map(
                rectilinear: ProjectionCode.Rectilinear, fitted: ProjectionCode.Fitted, orthographic: ProjectionCode.Orthographic, equirectangular: ProjectionCode.Equirectangular,
                cylindrical: ProjectionCode.Cylindrical, equidistant: ProjectionCode.Equidistant, equisolid: ProjectionCode.Equisolid, stereographic: ProjectionCode.Stereographic,
                panini: ProjectionCode.Panini);
    }

    extension(NoiseBasis value) {
        internal NoiseBasisCode Code =>
            value.Map(perlin: NoiseBasisCode.Perlin, voronoi: NoiseBasisCode.Voronoi, gabor: NoiseBasisCode.Gabor, magic: NoiseBasisCode.Magic, wave: NoiseBasisCode.Wave, white: NoiseBasisCode.White);
    }

    extension(CoordinateMap value) {
        internal CoordinateMapCode Code =>
            value.Map(
                stMap: CoordinateMapCode.STMap, offsets: CoordinateMapCode.Offsets, gradient: CoordinateMapCode.Gradient, composed: CoordinateMapCode.Composed, planar: CoordinateMapCode.Planar,
                reprojection: CoordinateMapCode.Reprojection, displacement: CoordinateMapCode.Displacement, polar: CoordinateMapCode.Polar, shaken: CoordinateMapCode.Shaken);
    }

    extension(Displacement value) {
        internal DisplacementCode Code =>
            value.Map(twirl: DisplacementCode.Twirl, bulge: DisplacementCode.Bulge, wave: DisplacementCode.Wave, turbulence: DisplacementCode.Turbulence, kaleidoscope: DisplacementCode.Kaleidoscope);
    }

    extension(DistanceField value) {
        internal DistanceFieldCode Code =>
            value.Map(
                empty: DistanceFieldCode.Empty, ellipse: DistanceFieldCode.Ellipse, box: DistanceFieldCode.Box, polygon: DistanceFieldCode.Polygon, ring: DistanceFieldCode.Ring,
                cross: DistanceFieldCode.Cross, heart: DistanceFieldCode.Heart, triangle: DistanceFieldCode.Triangle, capsule: DistanceFieldCode.Capsule, placed: DistanceFieldCode.Placed,
                inverted: DistanceFieldCode.Inverted, union: DistanceFieldCode.Union, difference: DistanceFieldCode.Difference, intersection: DistanceFieldCode.Intersection,
                morph: DistanceFieldCode.Morph);
    }

    // --- [RECORDS]

    extension(HashSeed seed) {
        public SeedTerms Terms => new() { Seed = seed.Seed, Period = seed.Period, Stream = seed.Stream };
    }

    extension(Octaves octaves) {
        public OctavesTerms Terms => new() { Detail = octaves.Detail, Roughness = octaves.Roughness, Lacunarity = octaves.Lacunarity };
    }

    extension(Iris iris) {
        public IrisTerms Terms =>
            new() {
                Blades = iris.Blades, Rotation = (float)double.Ieee754Remainder(iris.Rotation, double.Tau / iris.Blades), Roundness = (float)iris.Roundness, Obstruction = (float)iris.Obstruction,
                Squeeze = (float)iris.Squeeze, Circumradius = (float)iris.Circumradius,
            };
    }

    extension(NoiseSource source) {
        public NoiseSourceTerms Terms(float time) =>
            source.Basis.Terms with { ScaleX = source.ScaleX, ScaleY = source.ScaleY, DriftX = source.DriftX * time, DriftY = source.DriftY * time, Evolution = source.Evolution * time };
    }

    extension(NoiseBasis basis) {
        public NoiseSourceTerms Terms =>
            basis.Switch(
                new NoiseSourceTerms { ScaleX = 1f, ScaleY = 1f, Basis = basis.Code },
                perlin: static (terms, perlin) => terms with {
                    Octaves = perlin.Noise.Octaves.Terms,
                    Distortion = perlin.Noise.Distortion,
                    First = perlin.Noise.Offset,
                    Second = perlin.Noise.Gain,
                    Dimensions = perlin.Noise.Dimensions.Key,
                    Variant = (uint)perlin.Noise.Fractal.Code,
                },
                voronoi: static (terms, voronoi) => terms with {
                    Octaves = voronoi.Noise.Octaves.Terms,
                    First = voronoi.Noise.Exponent,
                    Second = voronoi.Noise.Randomness,
                    Third = voronoi.Noise.Smoothness,
                    Dimensions = voronoi.Noise.Dimensions.Key,
                    Variant = (uint)voronoi.Noise.Feature.Code,
                },
                gabor: static (terms, gabor) => terms with {
                    First = gabor.Noise.Frequency,
                    Second = gabor.Noise.Anisotropy,
                    Third = (float)gabor.Noise.Orientation.Radians,
                    Dimensions = gabor.Noise.Dimensions.Key,
                },
                magic: static (terms, magic) => terms with { Distortion = magic.Noise.Distortion, Dimensions = NoiseDimensions.Three.Key, Variant = (uint)magic.Noise.Depth },
                wave: static (terms, wave) => terms with {
                    Octaves = wave.Noise.Octaves.Terms,
                    Distortion = wave.Noise.Distortion,
                    First = (float)wave.Noise.Phase.Radians,
                    Second = wave.Noise.DetailScale,
                    Dimensions = wave.Noise.Dimensions.Key,
                    Variant = (uint)wave.Noise.Form.Code,
                    Profile = wave.Noise.Profile.Code,
                },
                white: static (terms, white) => terms with { Dimensions = white.Dimensions.Key });
    }

    extension(LogCurve curve) {
        internal LogCurveTerms Terms =>
            new() {
                Base = curve.Base, LogSideSlope = curve.LogSideSlope, LogSideOffset = curve.LogSideOffset, LinSideSlope = curve.LinSideSlope, LinSideOffset = curve.LinSideOffset,
                HasCamera = curve.Camera.IsSome.Flag, LinSideBreak = curve.Camera.Map(static camera => camera.LinSideBreak).IfNone(Vector3.Zero),
                LinearSlope = curve.Camera.Map(static camera => camera.LinearSlope).IfNone(Vector3.Zero),
            };
    }

    extension(DynamicRange range) {
        internal DynamicRangeTerms Terms => new() { White = (float)range.WhiteLuminance, Peak = (float)range.MaxLuminance };
    }

    extension(GradingStyle style) {
        internal GradingStyleTerms Terms =>
            new() {
                SaturationScale = style.SaturationScale, Style = style.Code, Encoding = style.Encoding.Map(static encoding => encoding.Terms).IfNone(new LogCurveTerms()),
            };
    }

    extension(Projection lens) {
        public ProjectionTerms Terms =>
            lens.Switch(
                new ProjectionTerms {
                    Kind = lens.Code, Upright = lens.Upright.Flag, Width = (uint)lens.Extent.Width, Height = (uint)lens.Extent.Height, Across = lens.Wrap.Across.Code, Down = lens.Wrap.Down.Code,
                    Alpha = 1f,
                },
                rectilinear: static (terms, rectilinear) => Windowed(terms, rectilinear.Window, rectilinear.Distortion),
                fitted: static (terms, fitted) => Windowed(terms, fitted.Distorted.Window, fitted.Distorted.Distortion) with { Alpha = fitted.Alpha },
                orthographic: static (terms, orthographic) => Windowed(terms, orthographic.Window, None),
                equirectangular: static (terms, _) => terms,
                cylindrical: static (terms, cylindrical) => Windowed(terms, cylindrical.Window, None),
                equidistant: static (terms, equidistant) => terms with { Sweep = (float)equidistant.Sweep.Radians },
                equisolid: static (terms, equisolid) => terms with { Sweep = (float)equisolid.Sweep.Radians, FocalRatio = (float)equisolid.FocalRatio },
                stereographic: static (terms, stereographic) => terms with { Sweep = (float)stereographic.Sweep.Radians },
                panini: static (terms, panini) => terms with { Sweep = (float)panini.Field.Radians, Panini = new Vector2(panini.Distance, panini.Compression) });
    }

    extension(Camera camera) {
        public CameraTerms Terms => new() { ViewToWorld = camera.ViewToWorld, Lens = camera.Lens.Terms };
    }

    private static ProjectionTerms Windowed(ProjectionTerms terms, ViewWindow window, Option<LensDistortion> distortion) =>
        terms with {
            Center = window.Center,
            Size = window.Size,
            HasDistortion = distortion.IsSome.Flag,
            Distortion = distortion
                .Map(static lens => new LensDistortionTerms { K1 = (float)lens.K1, K2 = (float)lens.K2, P1 = (float)lens.P1, P2 = (float)lens.P2, K3 = (float)lens.K3, Fold = (float)lens.Fold })
                .IfNone(new LensDistortionTerms()),
        };
}

[Mapper]
internal static partial class Enumerations {
    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial PixelAlphaCompositionModeCode Code(this PixelAlphaCompositionMode value);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial LutInterpolationCode Code(this LutInterpolation value);
}
