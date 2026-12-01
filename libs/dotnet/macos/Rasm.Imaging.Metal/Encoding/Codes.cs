using System.Collections.Generic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Metal.Encoding;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Codes {

    // --- [ITEMS]

    private static readonly FrozenDictionary<WrapMode, uint> WrapModeCodes = Unrepeated(WrapMode.Items, static item => (uint)item.Map(black: WrapModeCode.Black, clamp: WrapModeCode.Clamp, periodic: WrapModeCode.Periodic, mirror: WrapModeCode.Mirror));

    private static readonly FrozenDictionary<Sampling, uint> SamplingCodes = Unrepeated(Sampling.Items, static item => (uint)item.Map(nearest: SamplingCode.Nearest, linear: SamplingCode.Linear, cubic: SamplingCode.Cubic, lanczos: SamplingCode.Lanczos));

    private static readonly FrozenDictionary<JpegColor, uint> JpegColorCodes = Unrepeated(JpegColor.Items, static item => (uint)item.Map(luminance: JpegColorCode.Luminance, ratio444: JpegColorCode.Ratio444, ratio422: JpegColorCode.Ratio422, ratio420: JpegColorCode.Ratio420, ratio411: JpegColorCode.Ratio411, ratio410: JpegColorCode.Ratio410, rgb: JpegColorCode.Rgb, cmyk: JpegColorCode.Cmyk, ycck: JpegColorCode.Ycck));

    private static readonly FrozenDictionary<MaskOperation, uint> MaskOperationCodes = Unrepeated(MaskOperation.Items, static item => (uint)item.Map(add: MaskOperationCode.Add, subtract: MaskOperationCode.Subtract, multiply: MaskOperationCode.Multiply));

    private static readonly FrozenDictionary<Fractal, uint> FractalCodes = Unrepeated(Fractal.Items, static item => (uint)item.Map(fbm: FractalCode.Fbm, multifractal: FractalCode.Multifractal, heteroTerrain: FractalCode.HeteroTerrain, hybridMultifractal: FractalCode.HybridMultifractal, ridgedMultifractal: FractalCode.RidgedMultifractal));

    private static readonly FrozenDictionary<VoronoiFeature, uint> VoronoiFeatureCodes = Unrepeated(VoronoiFeature.Items, static item => (uint)item.Map(f1: VoronoiFeatureCode.F1, f2: VoronoiFeatureCode.F2, distanceToEdge: VoronoiFeatureCode.DistanceToEdge, nSphereRadius: VoronoiFeatureCode.NSphereRadius));

    private static readonly FrozenDictionary<WaveForm, uint> WaveFormCodes = Unrepeated(WaveForm.Items, static item => (uint)item.Map(bands: WaveFormCode.Bands, rings: WaveFormCode.Rings));

    private static readonly FrozenDictionary<WaveProfile, uint> WaveProfileCodes = Unrepeated(WaveProfile.Items, static item => (uint)item.Map(sine: WaveProfileCode.Sine, saw: WaveProfileCode.Saw, triangle: WaveProfileCode.Triangle, square: WaveProfileCode.Square));

    extension(WrapMode item) {
        public uint Code => WrapModeCodes[item];
    }

    extension(Sampling item) {
        public uint Code => SamplingCodes[item];
    }

    extension(JpegColor item) {
        public uint Code => JpegColorCodes[item];
    }

    extension(MaskOperation item) {
        public uint Code => MaskOperationCodes[item];
    }

    extension(Fractal item) {
        public uint Code => FractalCodes[item];
    }

    extension(VoronoiFeature item) {
        public uint Code => VoronoiFeatureCodes[item];
    }

    extension(WaveForm item) {
        public uint Code => WaveFormCodes[item];
    }

    extension(WaveProfile item) {
        public uint Code => WaveProfileCodes[item];
    }

    private static FrozenDictionary<T, uint> Unrepeated<T>(IReadOnlyList<T> items, Func<T, uint> code) where T : class {
        _ = items.ToFrozenDictionary(code);
        return items.ToFrozenDictionary(static item => item, code);
    }

    // --- [CASES]

    extension(MaskKey value) {
        public uint Code => (uint)value.Map(alpha: MaskKeyCode.Alpha, lightness: MaskKeyCode.Lightness, luminance: MaskKeyCode.Luminance, clipping: MaskKeyCode.Clipping);
    }

    extension(ZoneCurve value) {
        public uint Code => (uint)value.Map(kept: ZoneCurveCode.Kept, forward: ZoneCurveCode.Forward, inverse: ZoneCurveCode.Inverse, tailed: ZoneCurveCode.Tailed);
    }

    extension(LowerSegment value) {
        public uint Code => (uint)value.Map(logarithmic: LowerSegmentCode.Logarithmic, power: LowerSegmentCode.Power);
    }

    extension(Projection value) {
        public uint Code => (uint)value.Map(rectilinear: ProjectionCode.Rectilinear, fitted: ProjectionCode.Fitted, orthographic: ProjectionCode.Orthographic, equirectangular: ProjectionCode.Equirectangular, cylindrical: ProjectionCode.Cylindrical, equidistant: ProjectionCode.Equidistant, equisolid: ProjectionCode.Equisolid, stereographic: ProjectionCode.Stereographic, panini: ProjectionCode.Panini);
    }

    extension(NoiseBasis value) {
        public uint Code => (uint)value.Map(perlin: NoiseBasisCode.Perlin, voronoi: NoiseBasisCode.Voronoi, gabor: NoiseBasisCode.Gabor, magic: NoiseBasisCode.Magic, wave: NoiseBasisCode.Wave, white: NoiseBasisCode.White);
    }

    extension(CoordinateMap value) {
        public uint Code => (uint)value.Map(stMap: CoordinateMapCode.STMap, offsets: CoordinateMapCode.Offsets, gradient: CoordinateMapCode.Gradient, composed: CoordinateMapCode.Composed, planar: CoordinateMapCode.Planar, reprojection: CoordinateMapCode.Reprojection, displacement: CoordinateMapCode.Displacement, polar: CoordinateMapCode.Polar, shaken: CoordinateMapCode.Shaken);
    }

    extension(Displacement value) {
        public uint Code => (uint)value.Map(twirl: DisplacementCode.Twirl, bulge: DisplacementCode.Bulge, wave: DisplacementCode.Wave, turbulence: DisplacementCode.Turbulence, kaleidoscope: DisplacementCode.Kaleidoscope);
    }

    extension(DistanceField value) {
        public uint Code => (uint)value.Map(empty: DistanceFieldCode.Empty, ellipse: DistanceFieldCode.Ellipse, box: DistanceFieldCode.Box, polygon: DistanceFieldCode.Polygon, ring: DistanceFieldCode.Ring, cross: DistanceFieldCode.Cross, heart: DistanceFieldCode.Heart, triangle: DistanceFieldCode.Triangle, capsule: DistanceFieldCode.Capsule, placed: DistanceFieldCode.Placed, inverted: DistanceFieldCode.Inverted, union: DistanceFieldCode.Union, difference: DistanceFieldCode.Difference, intersection: DistanceFieldCode.Intersection, morph: DistanceFieldCode.Morph);
    }
}
