using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime.Serialization.SystemTextJson;
using Rasm.Imaging.Pixels;
using Thinktecture.Text.Json.Serialization;
using UnitsNet.Serialization.SystemTextJson;
using UnitsNet.Serialization.SystemTextJson.Value;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectCatalog {
    private EffectCatalog(params Seq<EffectKind> kinds)
        => (Kinds, Initial) = (kinds, new EffectChain(kinds.Filter(static kind => kind.Initial).Map(static kind => kind.First), []));

    public Seq<EffectKind> Kinds { get; }
    public EffectChain Initial { get; }

    // --- [KINDS]

    public static EffectCatalog Standard { get; } = new(
        EffectKind.Of<Denoise>(new Guid(0x7465f313, 0x020e, 0x49ce, 0xac, 0xd3, 0x58, 0xad, 0xe3, 0x4c, 0x75, 0x0a), EffectStage.SceneLight, EffectFamily.Detail) with { Mixes = false },
        EffectKind.Of<Starfield>(new Guid(0x5bfb53d0, 0x6c96, 0x4fc2, 0xbf, 0x47, 0xfd, 0x76, 0x62, 0xe4, 0x18, 0x2b), EffectStage.SceneLight, EffectFamily.Atmosphere) with { Exposure = 0f, Where = Coverage.Sky },
        EffectKind.Of<Fog>(new Guid(0xa65107ea, 0xd4f1, 0x4b61, 0xac, 0x09, 0xb7, 0x4d, 0x67, 0xba, 0x89, 0x35), EffectStage.SceneLight, EffectFamily.Atmosphere, Effect.Setting(static (Fog effect) => effect.Amount)) with { Exposure = 0f },
        EffectKind.Of<NoiseTexture>(new Guid(0x77743df8, 0x86ad, 0x48bc, 0xb6, 0x0a, 0xa0, 0x8a, 0x5d, 0xc5, 0x18, 0x18), EffectStage.SceneLight, EffectFamily.Atmosphere) with { Exposure = 0f },
        EffectKind.Of<NoiseTexture>(new Guid(0x36ac0f92, 0xc557, 0x4d37, 0xa7, 0x28, 0xcb, 0x22, 0x49, 0x51, 0x0e, 0xfe), EffectStage.SceneLight, EffectFamily.Atmosphere) with { Exposure = 0f, Preset = nameof(NoiseTexture.Fire), State = NoiseTexture.Fire },
        EffectKind.Of<ParticleField>(new Guid(0x31555b4a, 0xff97, 0x4387, 0x94, 0x6f, 0xe7, 0xe9, 0xb0, 0xa1, 0x31, 0xe8), EffectStage.SceneLight, EffectFamily.Atmosphere) with { Exposure = 0f },
        EffectKind.Of<Lightning>(new Guid(0x60ad6377, 0x8592, 0x43dd, 0xac, 0xd2, 0xcc, 0x3e, 0xf0, 0x3f, 0x7b, 0x5f), EffectStage.SceneLight, EffectFamily.Atmosphere) with { Exposure = 3f },
        EffectKind.Of<LightRays>(new Guid(0xff29c5af, 0x33af, 0x4817, 0x90, 0xa1, 0x91, 0x0f, 0xdb, 0xb2, 0x19, 0x09), EffectStage.SceneLight, EffectFamily.Optics) with { Exposure = 0f },
        EffectKind.Of<LensFlare>(new Guid(0x05985670, 0xb6cb, 0x40da, 0x9e, 0x8e, 0x0f, 0x6a, 0xc2, 0xd3, 0x0a, 0x70), EffectStage.SceneLight, EffectFamily.Optics) with { Exposure = 0f },
        EffectKind.Of<SceneExposure>(new Guid(0x3213d575, 0x58cc, 0x4a78, 0xb1, 0x3a, 0xd1, 0x30, 0xc4, 0x37, 0xf0, 0x53), EffectStage.SceneLight, EffectFamily.Grading, Effect.Setting(static (SceneExposure effect) => effect.Stops)),
        EffectKind.Of<WhiteBalance>(new Guid(0xc32e1536, 0xd129, 0x432d, 0xb5, 0xae, 0x6d, 0xa7, 0x15, 0x02, 0x4b, 0x02), EffectStage.SceneLight, EffectFamily.Grading, Effect.Setting(static (WhiteBalance effect) => effect.White.Cct)),
        EffectKind.Of<Defocus>(new Guid(0x7400690e, 0xf17b, 0x4539, 0xa8, 0x8a, 0x38, 0xb5, 0xbf, 0xa1, 0x54, 0xfd), EffectStage.SceneLight, EffectFamily.Optics, Effect.Setting(static (Defocus effect) => effect.Radius)),
        EffectKind.Of<LensProfile>(new Guid(0x944522ca, 0xdde2, 0x4e3e, 0x81, 0xb0, 0x82, 0x56, 0x57, 0x28, 0x95, 0x1b), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<AxialAberration>(new Guid(0x106bf35b, 0x4759, 0x4e08, 0xa0, 0xa3, 0x38, 0xf0, 0x2c, 0x7b, 0xe0, 0x61), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<Bloom>(new Guid(0xb8bf3b1d, 0x0d30, 0x4019, 0xb5, 0xd5, 0x41, 0x7d, 0xba, 0x79, 0x36, 0xdb), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<VeilingGlare>(new Guid(0x134e641a, 0x47aa, 0x4f42, 0x90, 0x84, 0x80, 0x40, 0xf3, 0x56, 0x8e, 0x94), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<StarGlare>(new Guid(0x166dcfdb, 0x9388, 0x4cde, 0xac, 0x2b, 0x2c, 0x5f, 0xe7, 0x6e, 0x46, 0x04), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<Ghosts>(new Guid(0xd3df8c60, 0x5cc3, 0x4c70, 0xbb, 0xf7, 0x29, 0x96, 0xbd, 0x2d, 0x7f, 0xd0), EffectStage.SceneLight, EffectFamily.Optics) with { Exposure = 0f },
        EffectKind.Of<Vignette>(new Guid(0xf4afa240, 0x2e97, 0x469d, 0x8f, 0x23, 0xce, 0x02, 0xaa, 0xb2, 0xf4, 0x99), EffectStage.SceneLight, EffectFamily.Optics),
        EffectKind.Of<Halation>(new Guid(0x6a47cbbf, 0xf6a2, 0x4b53, 0x9b, 0x6d, 0x6c, 0xcd, 0x6c, 0x5e, 0xde, 0x48), EffectStage.SceneLight, EffectFamily.Optics) with { Exposure = 0f },
        EffectKind.Of<Panorama>(new Guid(0xf7d32275, 0xfcbc, 0x4c8a, 0xad, 0x36, 0x88, 0x26, 0xd0, 0x96, 0x78, 0xa5), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<Twirl>(new Guid(0x30219496, 0xaff4, 0x482e, 0x91, 0xcc, 0x80, 0x59, 0xf0, 0xa1, 0x53, 0x2e), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<Bulge>(new Guid(0x44c0cd28, 0x8f52, 0x44c7, 0xb5, 0x08, 0x94, 0x6c, 0xf6, 0xcd, 0x29, 0xcc), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<WaveWarp>(new Guid(0x651cc9ac, 0xdb9d, 0x48b7, 0x93, 0x5b, 0x14, 0x29, 0x16, 0xa9, 0x4f, 0x16), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<Turbulence>(new Guid(0x3017b4d2, 0x68e3, 0x46f7, 0x98, 0x4e, 0xda, 0xaf, 0xec, 0xef, 0xe6, 0x85), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<MapDisplacement>(new Guid(0x3833180c, 0xa491, 0x44a2, 0x96, 0x1d, 0xa8, 0x75, 0xbc, 0x57, 0x87, 0x4b), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<Glass>(new Guid(0x52c0caf8, 0x262f, 0x49d1, 0x90, 0xd0, 0x0b, 0xac, 0x92, 0xce, 0xdb, 0xc8), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<Kaleidoscope>(new Guid(0xd21a93e6, 0x91f0, 0x497e, 0xb9, 0xf9, 0x21, 0xf0, 0x30, 0x03, 0x75, 0x64), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<PolarCoordinates>(new Guid(0x1f0dfd6b, 0xdb2d, 0x41e6, 0x8b, 0x94, 0x0b, 0xc1, 0x99, 0xd1, 0x8c, 0xab), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<AffineTransform>(new Guid(0x2840e7bd, 0x5137, 0x4e50, 0x99, 0xc2, 0x82, 0xef, 0xce, 0xa2, 0x76, 0xb7), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<CornerPin>(new Guid(0x106fb69d, 0x480f, 0x430a, 0x95, 0xf0, 0xcc, 0x9e, 0xe4, 0xbe, 0xa1, 0x76), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<CameraShake>(new Guid(0x4c2a5565, 0x2369, 0x462c, 0x91, 0xcf, 0x2b, 0x52, 0xce, 0x56, 0x50, 0x40), EffectStage.SceneLight, EffectFamily.Warping),
        EffectKind.Of<ChannelMixer>(new Guid(0x570b0a76, 0xa94d, 0x4749, 0xb0, 0xa7, 0xb9, 0xec, 0x2e, 0x1f, 0xc3, 0x6f), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ColorWheels>(new Guid(0x556b0475, 0x308d, 0x4a3d, 0xb3, 0x66, 0xf5, 0x41, 0xd6, 0x66, 0x6a, 0x00), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ColorDecisionList>(new Guid(0x8e3a41fa, 0x43cb, 0x4d27, 0xa4, 0x88, 0x92, 0x2a, 0x22, 0x6a, 0x0e, 0x8a), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ContrastGrade>(new Guid(0xc75e00ae, 0x77a6, 0x4a7f, 0x95, 0x56, 0xa2, 0xaa, 0x0d, 0x59, 0xa8, 0x83), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<Levels>(new Guid(0x485d8eb9, 0x7e34, 0x4c31, 0x99, 0xc7, 0x8c, 0x4a, 0xee, 0x27, 0x14, 0xdd), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ToneZones>(new Guid(0x7d5790aa, 0x72b9, 0x5bbc, 0x89, 0x89, 0x18, 0x26, 0xb7, 0x54, 0x0c, 0x84), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<PointCurveGrade>(new Guid(0xb10c1e89, 0x0353, 0x49ca, 0x9e, 0x6e, 0x5b, 0x9d, 0xc0, 0xc0, 0xc8, 0x2c), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<HueCurveGrade>(new Guid(0xc619d89b, 0x47ee, 0x4f89, 0xbf, 0x6d, 0x9a, 0x43, 0x71, 0x1a, 0xf3, 0x08), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<SelectiveColor>(new Guid(0xe330c3e8, 0xbff0, 0x452a, 0x87, 0xd7, 0xfb, 0x23, 0xa5, 0xec, 0x7f, 0xbe), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<HueIsolation>(new Guid(0x7d1e5a92, 0xc64b, 0x4f38, 0x9e, 0x07, 0xb3, 0xa2, 0x8c, 0x51, 0xd6, 0xf4), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<GradientMapping>(new Guid(0xb278e80b, 0x5018, 0x4dbc, 0x99, 0x10, 0xe4, 0x77, 0xe8, 0x52, 0xff, 0x02), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ReferenceGamutCompression>(new Guid(0x2f6b8d41, 0x93c7, 0x4e0a, 0xb5, 0xd2, 0x7a, 0x1c, 0x64, 0xe9, 0xf3, 0x08), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<ColorLut>(new Guid(0x91b7f223, 0xa7ab, 0x4cec, 0xaa, 0x60, 0x99, 0x75, 0x5b, 0xdd, 0x23, 0xd6), EffectStage.SceneLight, EffectFamily.Grading),
        EffectKind.Of<Sharpen>(new Guid(0xce14bc1b, 0x2e14, 0x41c0, 0x91, 0xd5, 0x54, 0xe4, 0x88, 0x6e, 0x3d, 0x1d), EffectStage.SceneLight, EffectFamily.Detail),
        EffectKind.Of<FilmGrain>(new Guid(0xb03f5ab9, 0xd399, 0x4e1e, 0x95, 0xac, 0xec, 0xe1, 0x3e, 0x44, 0x1c, 0xed), EffectStage.SceneLight, EffectFamily.Film),
        EffectKind.Of<SensorNoise>(new Guid(0xa9cab48c, 0x9612, 0x4712, 0x85, 0xf5, 0xea, 0xfd, 0x71, 0xbe, 0x51, 0xb6), EffectStage.SceneLight, EffectFamily.Film),
        EffectKind.Of<Clarity>(new Guid(0x49dd6485, 0x0396, 0x4b83, 0x87, 0x44, 0x51, 0x6a, 0xec, 0xbf, 0xfe, 0x53), EffectStage.SceneLight, EffectFamily.Detail),
        EffectKind.Of<FilmFlicker>(new Guid(0x72443a3b, 0xa5f1, 0x4018, 0x83, 0x68, 0x7a, 0xd5, 0x5d, 0x5f, 0x61, 0x27), EffectStage.SceneLight, EffectFamily.Film),
        EffectKind.Of<ImageFormation>(new Guid(0x72433230, 0x65e7, 0x4c28, 0xb1, 0xa9, 0x0a, 0xfa, 0x4e, 0x6f, 0x32, 0xe2), EffectStage.Formation, EffectFamily.Formation) with { Mixes = false, Initial = true },
        EffectKind.Of<ColorLut>(new Guid(0xd8948345, 0xe067, 0x46c3, 0x9e, 0x56, 0x52, 0x22, 0x9c, 0x54, 0x0f, 0x9c), EffectStage.Display, EffectFamily.Grading),
        EffectKind.Of<Mosaic>(new Guid(0x3f5e6947, 0xcf6e, 0x4623, 0xa6, 0x07, 0x5d, 0xdd, 0xa6, 0xe0, 0x54, 0x86), EffectStage.Display, EffectFamily.Print),
        EffectKind.Of<Posterize>(new Guid(0x6666a316, 0x3ff8, 0x49ce, 0xa5, 0x66, 0x34, 0xd9, 0x53, 0x13, 0x72, 0xea), EffectStage.Display, EffectFamily.Print, Effect.Setting(static (Posterize effect) => effect.Levels)),
        EffectKind.Of<PaletteReduction>(new Guid(0xb0fd305b, 0x80fb, 0x4726, 0xab, 0x16, 0xca, 0x42, 0x23, 0xc7, 0xd6, 0x1c), EffectStage.Display, EffectFamily.Print),
        EffectKind.Of<PaletteMapping>(new Guid(0xfc33be5b, 0xeb04, 0x4bb7, 0xb8, 0x90, 0x89, 0xe5, 0x77, 0x84, 0x51, 0xc9), EffectStage.Display, EffectFamily.Print),
        EffectKind.Of<Halftone>(new Guid(0xd0635c79, 0x6508, 0x4cc8, 0x85, 0xfc, 0x4f, 0xbc, 0x0a, 0xf5, 0x54, 0x05), EffectStage.Display, EffectFamily.Print),
        EffectKind.Of<GlyphCells>(new Guid(0x1aa387a7, 0x1493, 0x4d9f, 0xae, 0xb2, 0x0c, 0x9a, 0x1b, 0x57, 0x73, 0xb8), EffectStage.Display, EffectFamily.Print),
        EffectKind.Of<PixelSort>(new Guid(0xd9419256, 0xacc5, 0x4728, 0xb8, 0x74, 0xd9, 0xb5, 0x29, 0xd5, 0xca, 0xb4), EffectStage.Display, EffectFamily.Video),
        EffectKind.Of<Painterly>(new Guid(0xdbf0553d, 0x7010, 0x4f70, 0xb0, 0xc8, 0x1d, 0xf8, 0x2c, 0x2b, 0x72, 0x2b), EffectStage.Display, EffectFamily.Detail),
        EffectKind.Of<EdgeDetect>(new Guid(0x965adbbd, 0x2586, 0x4504, 0x8f, 0xc7, 0xef, 0xff, 0x82, 0xb7, 0x98, 0x3c), EffectStage.Display, EffectFamily.Detail) with { Exposure = 0f },
        EffectKind.Of<GeometryOutline>(new Guid(0x8a1307d8, 0xa9b1, 0x4d95, 0xb4, 0x4c, 0x64, 0xe8, 0xab, 0x72, 0xb3, 0xd4), EffectStage.Display, EffectFamily.Detail) with { Exposure = 0f },
        EffectKind.Of<FilmDamage>(new Guid(0x2c3dfe8b, 0x89b8, 0x42d4, 0x9b, 0xab, 0x7c, 0x1f, 0x92, 0x0b, 0x02, 0xe5), EffectStage.Display, EffectFamily.Film),
        EffectKind.Of<CodecDamage>(new Guid(0xde4f9efc, 0x1a2c, 0x4668, 0x81, 0x4f, 0x0f, 0x28, 0x0d, 0xed, 0x79, 0x17), EffectStage.Display, EffectFamily.Video),
        EffectKind.Of<Glitch>(new Guid(0x50657d74, 0x77ee, 0x4dc0, 0x99, 0xc9, 0x01, 0xb9, 0x4b, 0x4f, 0xf0, 0xd0), EffectStage.Display, EffectFamily.Video),
        EffectKind.Of<AnalogVideo>(new Guid(0xc33c6983, 0x8c08, 0x4ace, 0xb7, 0x68, 0xdd, 0x79, 0x88, 0xd9, 0x65, 0x00), EffectStage.Display, EffectFamily.Video),
        EffectKind.Of<CrtDisplay>(new Guid(0x0bfccb12, 0xf88d, 0x4843, 0x88, 0x36, 0xe9, 0x1a, 0xcf, 0xd4, 0x39, 0xa2), EffectStage.Display, EffectFamily.Video),
        EffectKind.Of<GradientFill>(new Guid(0x99007c9c, 0x22fe, 0x4569, 0xa2, 0x42, 0xae, 0x23, 0x92, 0xa3, 0xa0, 0x8d), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<CornerGradient>(new Guid(0xcd4ad9d9, 0x44cd, 0x49d1, 0xad, 0x8f, 0xa3, 0x32, 0xaa, 0xdd, 0x6d, 0x8d), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<Stripes>(new Guid(0x45ae93a8, 0x0400, 0x486a, 0xaf, 0x24, 0xb7, 0x0e, 0x9f, 0x05, 0x59, 0x8d), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<Grid>(new Guid(0xfc4fd80c, 0x73d9, 0x4184, 0xba, 0xd1, 0xa7, 0x59, 0xb4, 0x18, 0x2f, 0x60), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<Shapes>(new Guid(0xe7c2ca0d, 0xf654, 0x4980, 0xb5, 0x40, 0x23, 0x14, 0xd6, 0xc5, 0x8d, 0xe2), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<Letterbox>(new Guid(0x1f4355d5, 0x07b5, 0x417c, 0x8f, 0xf7, 0x43, 0x73, 0xe3, 0xef, 0xc6, 0x68), EffectStage.Display, EffectFamily.Patterns) with { Exposure = 0f },
        EffectKind.Of<OutputDither>(new Guid(0xf2d92349, 0xc684, 0x4276, 0x86, 0xdd, 0x58, 0x7c, 0x71, 0x63, 0x4a, 0xff), EffectStage.Display, EffectFamily.Formation) with { Initial = true });

    [MethodShape]
    public static Fin<EffectCatalog> Validated(params Seq<EffectKind> kinds)
        => toSeq(kinds.CountBy(static kind => kind.Id).Where(static held => held.Value > 1)) switch {
            [] => new EffectCatalog(kinds),
            [var repeated, ..] => Fault.Of(ImagingReason.Repeated, repeated.Key),
        };

    public Option<EffectKind> Find(Guid id) => Kinds.Find(kind => kind.Id == id);

    // --- [STORED_TEXT]

    private static readonly ConditionalWeakTable<EffectCatalog, JsonTypeInfo<EffectChain>> s_infos = [];

    public JsonTypeInfo<EffectChain> Info
        => s_infos.GetOrAdd(this, static catalog => (JsonTypeInfo<EffectChain>)new JsonSerializerOptions(JsonSerializerDefaults.Strict) {
            TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { Stated, Cased, Departed } },
            IncludeFields = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            AllowOutOfOrderMetadataProperties = true,
            UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip,
            Converters = {
                new ChainConverter(catalog), new VaryingConverterFactory(), new JsonStringEnumConverter(), new ThinktectureJsonConverterFactory(), new OptionConverterFactory(), new SeqConverterFactory(),
                new AbbreviatedQuantityConverter(new QuantityValueDecimalNotationConverter()), new HashMapConverterFactory(), new UnicolourConverter(),
            },
        }.ConfigureForNodaTime(NodaTime.DateTimeZoneProviders.Tzdb).GetTypeInfo(typeof(EffectChain)));

    private static void Stated(JsonTypeInfo info)
        => toSeq(info.Properties).Filter(static property => property.Set is null && property.AssociatedParameter is null).Strict().Iter(property => info.Properties.Remove(property));

    private static void Departed(JsonTypeInfo info)
        => toSeq(info.Properties).Filter(property => info.Type == typeof(EffectEntry) && property.AssociatedParameter is null)
            .Iter(static property => property.ShouldSerialize = (_, value) => !Equals(value, property.Get?.Invoke(EffectEntry.Plain)));

    private static void Cased(JsonTypeInfo info)
        => info.PolymorphismOptions ??= info is { Kind: JsonTypeInfoKind.Object, Type.IsAbstract: true }
            && toSeq(info.Type.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                .Map(nested => info.Type.IsGenericType ? nested.MakeGenericType(info.Type.GenericTypeArguments) : nested)
                .Filter(nested => nested.IsSealed && nested.IsAssignableTo(info.Type)).Strict() is { IsEmpty: false } cases
                ? cases.Fold(new JsonPolymorphismOptions(), static (held, nested) => {
                    held.DerivedTypes.Add(new JsonDerivedType(nested, nested.Name));
                    return held;
                })
                : null;
}

file sealed record EffectEntry(Guid Id, Guid Kind, JsonNode State) {
    public static EffectEntry Plain { get; } = new(Guid.Empty, Guid.Empty, new JsonObject());

    public bool On { get; init; } = true;
    public float Mix { get; init; } = 1f;
    public Option<float> Exposure { get; init; }
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Coverage Where { get; init; } = Coverage.Whole;
    public Seq<Motion> Motions { get; init; }

    public static EffectEntry Of(Effect effect, JsonSerializerOptions options)
        => new(effect.Id, effect.Kind.Id, effect.Kind.Encoded(effect, options)) {
            On = effect.On,
            Mix = effect.Mix,
            Exposure = effect.Kind.Exposure.Map(_ => effect.Exposure),
            Blend = effect.Blend,
            Where = effect.Where,
            Motions = effect.Motions,
        };

    public Fin<Effect> Read(EffectCatalog catalog, JsonSerializerOptions options)
        => from kind in catalog.Find(Kind).ToFin(Fault.Of(ImagingReason.Missing, Kind))
           from effect in kind.Decoded(Id, State, options)
           from supported in (effect with { On = On, Mix = Mix, Exposure = Exposure.IfNone(effect.Exposure), Blend = Blend, Where = Where, Motions = Motions }).Supported
           select supported;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ChainConverter(EffectCatalog catalog) : JsonConverter<EffectChain> {
    public override EffectChain Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        Seq<Either<StoredEffect, Effect>> entries = JsonElement.ParseValue(ref reader) is { ValueKind: JsonValueKind.Array } rows
            ? toSeq(rows.EnumerateArray()).Map((row, at) => Entry(row, at, options)).Strict()
            : throw new JsonException($"{nameof(EffectChain)} holds no array of entries");
        Seq<Guid> ids = entries.Map(static entry => entry.Match(Left: static stored => stored.Id, Right: static effect => effect.Id)).Strict();
        Seq<Either<StoredEffect, Effect>> kept = entries.Map((entry, at) => ids.Take(at).Exists(id => id == ids[at])
            ? entry.Match(
                Left: static stored => Left<StoredEffect, Effect>(stored with { Id = Guid.CreateVersion7() }),
                Right: static effect => Right<StoredEffect, Effect>(effect with { Id = Guid.CreateVersion7() }))
            : entry).Strict();
        return EffectChain.Validated(kept.Choose(static entry => entry.ToOption()), kept.Choose(static entry => entry.Swap().ToOption()))
            .IfFail(static error => throw new JsonException(error.Message, error.ToException()));
    }

    public override void Write(Utf8JsonWriter writer, EffectChain value, JsonSerializerOptions options)
        => new JsonArray([.. toSeq(value.Unread.OrderBy(static stored => stored.At)).Fold(
            value.Effects.Map(effect => JsonSerializer.SerializeToNode(EffectEntry.Of(effect, options), options)),
            (rows, stored) => rows.Take(stored.At) + Seq(JsonSerializer.SerializeToNode(stored.Entry, options)) + rows.Skip(stored.At))])
            .WriteTo(writer, options);

    private Either<StoredEffect, Effect> Entry(JsonElement row, int at, JsonSerializerOptions options) {
        Fin<EffectEntry> read = Try.lift(() => Optional(row.Deserialize<EffectEntry>(options))).Run()
            .Bind(found => found.ToFin(Errors.ParseError(nameof(EffectEntry))))
            .MapFail(error => Fault.Of(ImagingReason.Malformed, at, inner: error));
        return read.Bind(entry => entry.Read(catalog, options)).Match(
            Succ: Right<StoredEffect, Effect>,
            Fail: error => Left<StoredEffect, Effect>(read.Match(
                Succ: entry => new StoredEffect(entry.Id, at, entry.On, entry.Mix, row, error),
                Fail: _ => new StoredEffect(Guid.CreateVersion7(), at, On: true, Mix: 1f, row, error))));
    }
}

file sealed class VaryingConverterFactory : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(Varying<>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(VaryingConverter<>).MakeGenericType(typeToConvert.GetGenericArguments()));
}

file sealed class VaryingConverter<T> : JsonConverter<Varying<T>> where T : notnull {
    public override Varying<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonNode.Parse(ref reader) switch {
            JsonObject held => new Varying<T>(Member<T>(held, nameof(Varying<>.Value), options)) {
                Follows = Member<Option<Coverage>>(held, nameof(Varying<>.Follows), options), Least = Member<float>(held, nameof(Varying<>.Least), options),
            },
            var number => new Varying<T>(Present(number.Deserialize<T>(options))),
        };

    public override void Write(Utf8JsonWriter writer, Varying<T> value, JsonSerializerOptions options)
        => (value is { Follows.IsNone: true, Least: 0f }
                ? JsonSerializer.SerializeToNode(value.Value, options)
                : new JsonObject {
                    [nameof(value.Value)] = JsonSerializer.SerializeToNode(value.Value, options),
                    [nameof(value.Follows)] = JsonSerializer.SerializeToNode(value.Follows, options),
                    [nameof(value.Least)] = value.Least,
                })
            ?.WriteTo(writer, options);

    private static TMember Member<TMember>(JsonObject held, string name, JsonSerializerOptions options) => Present(held[name].Deserialize<TMember>(options));

    private static TMember Present<TMember>(TMember? read) => read ?? throw new JsonException($"{nameof(Varying<>)} holds no {typeof(TMember).Name}");
}

file sealed class HashMapConverterFactory : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(HashMap<,>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(HashMapConverter<,>).MakeGenericType(typeToConvert.GetGenericArguments()));
}

file sealed class HashMapConverter<TKey, TValue> : JsonConverter<HashMap<TKey, TValue>> where TKey : notnull {
    public override bool HandleNull => false;

    public override HashMap<TKey, TValue> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => HashMap<TKey, TValue>().AddOrUpdateRange(JsonSerializer.Deserialize<Dictionary<TKey, TValue>>(ref reader, options) ?? []);

    public override void Write(Utf8JsonWriter writer, HashMap<TKey, TValue> value, JsonSerializerOptions options)
        => JsonSerializer.Serialize<IReadOnlyDictionary<TKey, TValue>>(writer, value, options);
}

file sealed class UnicolourConverter : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new[] { value.RgbLinear.R, value.RgbLinear.G, value.RgbLinear.B, value.Alpha.A }, options);
}
