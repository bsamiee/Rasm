using System.Collections.Generic;
using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rhino.Render.PostEffects;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class EffectKinds {

    // --- [ROWS]

    private static readonly Wacton.Unicolour.Temperature s_whitePoint = new Unicolour(Configuration.Default, Configuration.Default.Xyz.WhitePoint.Chromaticity).Temperature;

    private static EffectRow<Wacton.Unicolour.Temperature> WhiteBalance { get; } = new(s_whitePoint, static (state, input, context) => EqualityComparer<Wacton.Unicolour.Temperature>.Default.Equals(state, s_whitePoint) ? None
        : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Affine(context.Working.Adapting(state.WhitePoint))))) {
        Name = nameof(WhiteBalance), StatePath = ["White"],
        Looks = StandardObserver.Illuminants.Map(static illuminant => {
            Wacton.Unicolour.Temperature white = new Unicolour(Configuration.Default, illuminant.GetWhitePoint(Observer.Degree2).Chromaticity).Temperature;
            return (illuminant.Name, (Func<Wacton.Unicolour.Temperature, Wacton.Unicolour.Temperature>)(_ => white));
        }),
    };

    private static EffectRow<float> VeilingGlare { get; } = new(0.5f,
        static (state, input, context) => Glare.Spread(input, 0f, 0f,
            light => new PointSpread.Veiling(double.Lerp(180d, 10d, double.Cbrt(state)) / int.Max(context.Extent.Width, context.Extent.Height)).Convolved(light, context.Extent, WrapMode.Black),
            BlendingMode.Normal, 1f, [])) {
        Name = nameof(VeilingGlare), StatePath = ["Size"],
    };

    private static readonly GradingRgbm s_unitGain = new(1f, 1f, 1f, 1f);

    private static EffectRow<GradingWheels> ColorWheels { get; } = new(new GradingWheels(s_unitGain, s_unitGain, s_unitGain, s_unitGain, 0.333f, 0.55f, 0.45f),
        static (state, input, context) => state.Graded(context.Working).Map(PixelPass (wheels) => new PixelPass.Point(input, wheels))) {
        Name = nameof(ColorWheels),
    };

    private static readonly ColorTransform.Cdl s_identityCdl = new(CdlStyle.FwdNoClamp, Vector3.One, Vector3.Zero, Vector3.One, 1f);

    private static EffectRow<ColorTransform.Cdl> ColorDecisionList { get; } = new(s_identityCdl, static (state, input, context) => state == s_identityCdl ? Option<PixelPass>.None
        : AgXBase.Log.Map(space => Some<PixelPass>(new PixelPass.Point(input, space.Around(new ColorEncoding(context.Working, context.Signal), state))))) {
        Name = nameof(ColorDecisionList), StatePath = ["Correction"],
    };

    private static EffectRow<GradingTone> ToneZones { get; } = new(GradingTone.Neutral(GradingStyle.Linear),
        static (state, input, _) => state.Graded(GradingStyle.Linear).Map(PixelPass (zones) => new PixelPass.Point(input, zones))) {
        Name = nameof(ToneZones), StatePath = ["Zones"],
    };

    private static EffectRow<GradingHueCurve> HueCurveGrade { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear),
        static (state, input, context) => state.Graded(GradingStyle.Linear, context.Working).Map(PixelPass (curves) => new PixelPass.Point(input, curves))) {
        Name = nameof(HueCurveGrade), StatePath = ["Curves"],
    };

    private static EffectRow<HueRange> HueIsolation { get; } =
        new(HueRange.Open, static (state, input, context) => state.Isolated(GradingStyle.Linear, context.Working).Map(PixelPass (isolated) => new PixelPass.Point(input, isolated))) {
            Name = nameof(HueIsolation), StatePath = ["Range"],
        };

    private static EffectRow<Seq<RampStop>> GradientMapping { get; } = new(
        Presets.Sampled(static level => new Vector4(new Vector3(level), 1f), 0f, 1f),
        static (state, input, context) => RampTables.Of(state, context.Working)
            .Map(ramp => Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Ramp(ramp, context.Working, context.Signal.Encode))))) {
        Name = nameof(GradientMapping), StatePath = ["Ramp"],
    };

    private static EffectRow<float> Sharpen { get; } = new(0f, static (state, input, context) => state is 0f ? None : Some(LocalContrast.Sharpened(input, state, context.Exposure, context.Working))) {
        Name = nameof(Sharpen), StatePath = ["Sharpness"],
    };

    // --- [REGISTRATION]

    internal static readonly EffectKind s_lens = EffectKind.Of(new Guid(0x944522ca, 0xdde2, 0x4e3e, 0x81, 0xb0, 0x82, 0x56, 0x57, 0x28, 0x95, 0x1b), PostEffectType.Early, EffectRow.Of<LensProfile>());

    internal static readonly EffectKind s_imageFormation =
        EffectKind.Of(new Guid(0x72433230, 0x65e7, 0x4c28, 0xb1, 0xa9, 0x0a, 0xfa, 0x4e, 0x6f, 0x32, 0xe2), PostEffectType.ToneMapping, EffectRow.Of<ImageFormation>() with { Mix = None, Listed = true });

    public static Seq<EffectKind> Ordered { get; } = [
        EffectKind.Of(new Guid(0x7465f313, 0x020e, 0x49ce, 0xac, 0xd3, 0x58, 0xad, 0xe3, 0x4c, 0x75, 0x0a), PostEffectType.Early, EffectRow.Of<Denoise>() with { Mix = None }),
        EffectKind.Of(new Guid(0x5bfb53d0, 0x6c96, 0x4fc2, 0xbf, 0x47, 0xfd, 0x76, 0x62, 0xe4, 0x18, 0x2b), PostEffectType.Early, EffectRow.Of<Starfield>()),
        EffectKind.Of(new Guid(0xa65107ea, 0xd4f1, 0x4b61, 0xac, 0x09, 0xb7, 0x4d, 0x67, 0xba, 0x89, 0x35), PostEffectType.Early, EffectRow.Of<Fog>()),
        EffectKind.Of(new Guid(0x77743df8, 0x86ad, 0x48bc, 0xb6, 0x0a, 0xa0, 0x8a, 0x5d, 0xc5, 0x18, 0x18), PostEffectType.Early, EffectRow.Of<NoiseTexture>()),
        EffectKind.Of(new Guid(0x36ac0f92, 0xc557, 0x4d37, 0xa7, 0x28, 0xcb, 0x22, 0x49, 0x51, 0x0e, 0xfe), PostEffectType.Early, EffectRow.Of<NoiseTexture>() with { Name = nameof(NoiseTexture.Fire), Default = NoiseTexture.Fire }),
        EffectKind.Of(new Guid(0x31555b4a, 0xff97, 0x4387, 0x94, 0x6f, 0xe7, 0xe9, 0xb0, 0xa1, 0x31, 0xe8), PostEffectType.Early, EffectRow.Of<ParticleField>()),
        EffectKind.Of(new Guid(0x60ad6377, 0x8592, 0x43dd, 0xac, 0xd2, 0xcc, 0x3e, 0xf0, 0x3f, 0x7b, 0x5f), PostEffectType.Early, EffectRow.Of<Lightning>()),
        EffectKind.Of(new Guid(0xff29c5af, 0x33af, 0x4817, 0x90, 0xa1, 0x91, 0x0f, 0xdb, 0xb2, 0x19, 0x09), PostEffectType.Early, EffectRow.Of<LightRays>()),
        EffectKind.Of(new Guid(0x05985670, 0xb6cb, 0x40da, 0x9e, 0x8e, 0x0f, 0x6a, 0xc2, 0xd3, 0x0a, 0x70), PostEffectType.Early, EffectRow.Of<LensFlare>()),
        EffectKind.Of(new Guid(0x3213d575, 0x58cc, 0x4a78, 0xb1, 0x3a, 0xd1, 0x30, 0xc4, 0x37, 0xf0, 0x53), PostEffectType.Early, EffectRow.Of<SceneExposure>()),
        EffectKind.Of(new Guid(0xc32e1536, 0xd129, 0x432d, 0xb5, 0xae, 0x6d, 0xa7, 0x15, 0x02, 0x4b, 0x02), PostEffectType.Early, WhiteBalance),
        EffectKind.Of(new Guid(0x7400690e, 0xf17b, 0x4539, 0xa8, 0x8a, 0x38, 0xb5, 0xbf, 0xa1, 0x54, 0xfd), PostEffectType.Early, EffectRow.Of<Defocus>()),
        s_lens,
        EffectKind.Of(new Guid(0x106bf35b, 0x4759, 0x4e08, 0xa0, 0xa3, 0x38, 0xf0, 0x2c, 0x7b, 0xe0, 0x61), PostEffectType.Early, EffectRow.Of<AxialAberration>()),
        EffectKind.Of(new Guid(0xb8bf3b1d, 0x0d30, 0x4019, 0xb5, 0xd5, 0x41, 0x7d, 0xba, 0x79, 0x36, 0xdb), PostEffectType.Early, EffectRow.Of<Bloom>()),
        EffectKind.Of(new Guid(0x134e641a, 0x47aa, 0x4f42, 0x90, 0x84, 0x80, 0x40, 0xf3, 0x56, 0x8e, 0x94), PostEffectType.Early, VeilingGlare),
        EffectKind.Of(new Guid(0x166dcfdb, 0x9388, 0x4cde, 0xac, 0x2b, 0x2c, 0x5f, 0xe7, 0x6e, 0x46, 0x04), PostEffectType.Early, EffectRow.Of<StarGlare>()),
        EffectKind.Of(new Guid(0xd3df8c60, 0x5cc3, 0x4c70, 0xbb, 0xf7, 0x29, 0x96, 0xbd, 0x2d, 0x7f, 0xd0), PostEffectType.Early, EffectRow.Of<Ghosts>()),
        EffectKind.Of(new Guid(0xf4afa240, 0x2e97, 0x469d, 0x8f, 0x23, 0xce, 0x02, 0xaa, 0xb2, 0xf4, 0x99), PostEffectType.Early, EffectRow.Of<Vignette>()),
        EffectKind.Of(new Guid(0x6a47cbbf, 0xf6a2, 0x4b53, 0x9b, 0x6d, 0x6c, 0xcd, 0x6c, 0x5e, 0xde, 0x48), PostEffectType.Early, EffectRow.Of<Halation>()),
        EffectKind.Of(new Guid(0xf7d32275, 0xfcbc, 0x4c8a, 0xad, 0x36, 0x88, 0x26, 0xd0, 0x96, 0x78, 0xa5), PostEffectType.Early, EffectRow.Of<Panorama>()),
        EffectKind.Of(new Guid(0x30219496, 0xaff4, 0x482e, 0x91, 0xcc, 0x80, 0x59, 0xf0, 0xa1, 0x53, 0x2e), PostEffectType.Early, EffectRow.Of<Twirl>()),
        EffectKind.Of(new Guid(0x44c0cd28, 0x8f52, 0x44c7, 0xb5, 0x08, 0x94, 0x6c, 0xf6, 0xcd, 0x29, 0xcc), PostEffectType.Early, EffectRow.Of<Bulge>()),
        EffectKind.Of(new Guid(0x651cc9ac, 0xdb9d, 0x48b7, 0x93, 0x5b, 0x14, 0x29, 0x16, 0xa9, 0x4f, 0x16), PostEffectType.Early, EffectRow.Of<WaveWarp>()),
        EffectKind.Of(new Guid(0x3017b4d2, 0x68e3, 0x46f7, 0x98, 0x4e, 0xda, 0xaf, 0xec, 0xef, 0xe6, 0x85), PostEffectType.Early, EffectRow.Of<Turbulence>()),
        EffectKind.Of(new Guid(0x3833180c, 0xa491, 0x44a2, 0x96, 0x1d, 0xa8, 0x75, 0xbc, 0x57, 0x87, 0x4b), PostEffectType.Early, EffectRow.Of<MapDisplacement>()),
        EffectKind.Of(new Guid(0x52c0caf8, 0x262f, 0x49d1, 0x90, 0xd0, 0x0b, 0xac, 0x92, 0xce, 0xdb, 0xc8), PostEffectType.Early, EffectRow.Of<Glass>()),
        EffectKind.Of(new Guid(0xd21a93e6, 0x91f0, 0x497e, 0xb9, 0xf9, 0x21, 0xf0, 0x30, 0x03, 0x75, 0x64), PostEffectType.Early, EffectRow.Of<Kaleidoscope>()),
        EffectKind.Of(new Guid(0x1f0dfd6b, 0xdb2d, 0x41e6, 0x8b, 0x94, 0x0b, 0xc1, 0x99, 0xd1, 0x8c, 0xab), PostEffectType.Early, EffectRow.Of<PolarCoordinates>()),
        EffectKind.Of(new Guid(0x2840e7bd, 0x5137, 0x4e50, 0x99, 0xc2, 0x82, 0xef, 0xce, 0xa2, 0x76, 0xb7), PostEffectType.Early, EffectRow.Of<AffineTransform>()),
        EffectKind.Of(new Guid(0x106fb69d, 0x480f, 0x430a, 0x95, 0xf0, 0xcc, 0x9e, 0xe4, 0xbe, 0xa1, 0x76), PostEffectType.Early, EffectRow.Of<CornerPin>()),
        EffectKind.Of(new Guid(0x4c2a5565, 0x2369, 0x462c, 0x91, 0xcf, 0x2b, 0x52, 0xce, 0x56, 0x50, 0x40), PostEffectType.Early, EffectRow.Of<CameraShake>()),
        EffectKind.Of(new Guid(0x570b0a76, 0xa94d, 0x4749, 0xb0, 0xa7, 0xb9, 0xec, 0x2e, 0x1f, 0xc3, 0x6f), PostEffectType.Early, EffectRow.Of<ChannelMixer>()),
        EffectKind.Of(new Guid(0x556b0475, 0x308d, 0x4a3d, 0xb3, 0x66, 0xf5, 0x41, 0xd6, 0x66, 0x6a, 0x00), PostEffectType.Early, ColorWheels),
        EffectKind.Of(new Guid(0x8e3a41fa, 0x43cb, 0x4d27, 0xa4, 0x88, 0x92, 0x2a, 0x22, 0x6a, 0x0e, 0x8a), PostEffectType.Early, ColorDecisionList),
        EffectKind.Of(new Guid(0xc75e00ae, 0x77a6, 0x4a7f, 0x95, 0x56, 0xa2, 0xaa, 0x0d, 0x59, 0xa8, 0x83), PostEffectType.Early, EffectRow.Of<ContrastGrade>()),
        EffectKind.Of(new Guid(0x485d8eb9, 0x7e34, 0x4c31, 0x99, 0xc7, 0x8c, 0x4a, 0xee, 0x27, 0x14, 0xdd), PostEffectType.Early, EffectRow.Of<Levels>()),
        EffectKind.Of(new Guid(0x7d5790aa, 0x72b9, 0x5bbc, 0x89, 0x89, 0x18, 0x26, 0xb7, 0x54, 0x0c, 0x84), PostEffectType.Early, ToneZones),
        EffectKind.Of(new Guid(0xb10c1e89, 0x0353, 0x49ca, 0x9e, 0x6e, 0x5b, 0x9d, 0xc0, 0xc0, 0xc8, 0x2c), PostEffectType.Early, EffectRow.Of<PointCurveGrade>()),
        EffectKind.Of(new Guid(0xc619d89b, 0x47ee, 0x4f89, 0xbf, 0x6d, 0x9a, 0x43, 0x71, 0x1a, 0xf3, 0x08), PostEffectType.Early, HueCurveGrade),
        EffectKind.Of(new Guid(0xe330c3e8, 0xbff0, 0x452a, 0x87, 0xd7, 0xfb, 0x23, 0xa5, 0xec, 0x7f, 0xbe), PostEffectType.Early, EffectRow.Of<SelectiveColor>()),
        EffectKind.Of(new Guid(0x7d1e5a92, 0xc64b, 0x4f38, 0x9e, 0x07, 0xb3, 0xa2, 0x8c, 0x51, 0xd6, 0xf4), PostEffectType.Early, HueIsolation),
        EffectKind.Of(new Guid(0xb278e80b, 0x5018, 0x4dbc, 0x99, 0x10, 0xe4, 0x77, 0xe8, 0x52, 0xff, 0x02), PostEffectType.Early, GradientMapping),
        EffectKind.Of(new Guid(0x2f6b8d41, 0x93c7, 0x4e0a, 0xb5, 0xd2, 0x7a, 0x1c, 0x64, 0xe9, 0xf3, 0x08), PostEffectType.Early, EffectRow.Of<ReferenceGamutCompression>()),
        EffectKind.Of(new Guid(0x91b7f223, 0xa7ab, 0x4cec, 0xaa, 0x60, 0x99, 0x75, 0x5b, 0xdd, 0x23, 0xd6), PostEffectType.Early, EffectRow.Of<ColorLut>()),
        EffectKind.Of(new Guid(0xce14bc1b, 0x2e14, 0x41c0, 0x91, 0xd5, 0x54, 0xe4, 0x88, 0x6e, 0x3d, 0x1d), PostEffectType.Early, Sharpen),
        EffectKind.Of(new Guid(0xb03f5ab9, 0xd399, 0x4e1e, 0x95, 0xac, 0xec, 0xe1, 0x3e, 0x44, 0x1c, 0xed), PostEffectType.Early, EffectRow.Of<FilmGrain>()),
        EffectKind.Of(new Guid(0xa9cab48c, 0x9612, 0x4712, 0x85, 0xf5, 0xea, 0xfd, 0x71, 0xbe, 0x51, 0xb6), PostEffectType.Early, EffectRow.Of<SensorNoise>()),
        EffectKind.Of(new Guid(0x49dd6485, 0x0396, 0x4b83, 0x87, 0x44, 0x51, 0x6a, 0xec, 0xbf, 0xfe, 0x53), PostEffectType.Early, EffectRow.Of<Clarity>()),
        EffectKind.Of(new Guid(0x72443a3b, 0xa5f1, 0x4018, 0x83, 0x68, 0x7a, 0xd5, 0x5d, 0x5f, 0x61, 0x27), PostEffectType.Early, EffectRow.Of<FilmFlicker>()),
        s_imageFormation,
        EffectKind.Of(new Guid(0xd8948345, 0xe067, 0x46c3, 0x9e, 0x56, 0x52, 0x22, 0x9c, 0x54, 0x0f, 0x9c), PostEffectType.Late, EffectRow.Of<ColorLut>()),
        EffectKind.Of(new Guid(0x3f5e6947, 0xcf6e, 0x4623, 0xa6, 0x07, 0x5d, 0xdd, 0xa6, 0xe0, 0x54, 0x86), PostEffectType.Late, EffectRow.Of<Mosaic>()),
        EffectKind.Of(new Guid(0x6666a316, 0x3ff8, 0x49ce, 0xa5, 0x66, 0x34, 0xd9, 0x53, 0x13, 0x72, 0xea), PostEffectType.Late, EffectRow.Of<Posterize>()),
        EffectKind.Of(new Guid(0xb0fd305b, 0x80fb, 0x4726, 0xab, 0x16, 0xca, 0x42, 0x23, 0xc7, 0xd6, 0x1c), PostEffectType.Late, EffectRow.Of<PaletteReduction>()),
        EffectKind.Of(new Guid(0xfc33be5b, 0xeb04, 0x4bb7, 0xb8, 0x90, 0x89, 0xe5, 0x77, 0x84, 0x51, 0xc9), PostEffectType.Late, EffectRow.Of<PaletteMapping>()),
        EffectKind.Of(new Guid(0xd0635c79, 0x6508, 0x4cc8, 0x85, 0xfc, 0x4f, 0xbc, 0x0a, 0xf5, 0x54, 0x05), PostEffectType.Late, EffectRow.Of<Halftone>()),
        EffectKind.Of(new Guid(0x1aa387a7, 0x1493, 0x4d9f, 0xae, 0xb2, 0x0c, 0x9a, 0x1b, 0x57, 0x73, 0xb8), PostEffectType.Late, EffectRow.Of<GlyphCells>()),
        EffectKind.Of(new Guid(0xd9419256, 0xacc5, 0x4728, 0xb8, 0x74, 0xd9, 0xb5, 0x29, 0xd5, 0xca, 0xb4), PostEffectType.Late, EffectRow.Of<PixelSort>()),
        EffectKind.Of(new Guid(0xdbf0553d, 0x7010, 0x4f70, 0xb0, 0xc8, 0x1d, 0xf8, 0x2c, 0x2b, 0x72, 0x2b), PostEffectType.Late, EffectRow.Of<Painterly>()),
        EffectKind.Of(new Guid(0x965adbbd, 0x2586, 0x4504, 0x8f, 0xc7, 0xef, 0xff, 0x82, 0xb7, 0x98, 0x3c), PostEffectType.Late, EffectRow.Of<EdgeDetect>()),
        EffectKind.Of(new Guid(0x8a1307d8, 0xa9b1, 0x4d95, 0xb4, 0x4c, 0x64, 0xe8, 0xab, 0x72, 0xb3, 0xd4), PostEffectType.Late, EffectRow.Of<GeometryOutline>()),
        EffectKind.Of(new Guid(0x2c3dfe8b, 0x89b8, 0x42d4, 0x9b, 0xab, 0x7c, 0x1f, 0x92, 0x0b, 0x02, 0xe5), PostEffectType.Late, EffectRow.Of<FilmDamage>()),
        EffectKind.Of(new Guid(0xde4f9efc, 0x1a2c, 0x4668, 0x81, 0x4f, 0x0f, 0x28, 0x0d, 0xed, 0x79, 0x17), PostEffectType.Late, EffectRow.Of<CodecDamage>()),
        EffectKind.Of(new Guid(0x50657d74, 0x77ee, 0x4dc0, 0x99, 0xc9, 0x01, 0xb9, 0x4b, 0x4f, 0xf0, 0xd0), PostEffectType.Late, EffectRow.Of<Glitch>()),
        EffectKind.Of(new Guid(0xc33c6983, 0x8c08, 0x4ace, 0xb7, 0x68, 0xdd, 0x79, 0x88, 0xd9, 0x65, 0x00), PostEffectType.Late, EffectRow.Of<AnalogVideo>()),
        EffectKind.Of(new Guid(0x0bfccb12, 0xf88d, 0x4843, 0x88, 0x36, 0xe9, 0x1a, 0xcf, 0xd4, 0x39, 0xa2), PostEffectType.Late, EffectRow.Of<CrtDisplay>()),
        EffectKind.Of(new Guid(0x99007c9c, 0x22fe, 0x4569, 0xa2, 0x42, 0xae, 0x23, 0x92, 0xa3, 0xa0, 0x8d), PostEffectType.Late, EffectRow.Of<GradientFill>()),
        EffectKind.Of(new Guid(0xcd4ad9d9, 0x44cd, 0x49d1, 0xad, 0x8f, 0xa3, 0x32, 0xaa, 0xdd, 0x6d, 0x8d), PostEffectType.Late, EffectRow.Of<CornerGradient>()),
        EffectKind.Of(new Guid(0x45ae93a8, 0x0400, 0x486a, 0xaf, 0x24, 0xb7, 0x0e, 0x9f, 0x05, 0x59, 0x8d), PostEffectType.Late, EffectRow.Of<Stripes>()),
        EffectKind.Of(new Guid(0xfc4fd80c, 0x73d9, 0x4184, 0xba, 0xd1, 0xa7, 0x59, 0xb4, 0x18, 0x2f, 0x60), PostEffectType.Late, EffectRow.Of<Grid>()),
        EffectKind.Of(new Guid(0xe7c2ca0d, 0xf654, 0x4980, 0xb5, 0x40, 0x23, 0x14, 0xd6, 0xc5, 0x8d, 0xe2), PostEffectType.Late, EffectRow.Of<Shapes>()),
        EffectKind.Of(new Guid(0x1f4355d5, 0x07b5, 0x417c, 0x8f, 0xf7, 0x43, 0x73, 0xe3, 0xef, 0xc6, 0x68), PostEffectType.Late, EffectRow.Of<Letterbox>()),
        EffectKind.Of(new Guid(0xf2d92349, 0xc684, 0x4276, 0x86, 0xdd, 0x58, 0x7c, 0x71, 0x63, 0x4a, 0xff), PostEffectType.Late, EffectRow.Of<OutputDither>() with { Listed = true }),
    ];
}
