using System.Linq.Expressions;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Effects.Video;
using Rasm.Imaging.Print;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EffectCatalog {
    private readonly FrozenDictionary<Guid, EffectKind> _byId;
    private readonly Lazy<JsonTypeInfo<EffectChain>> _info;

    private EffectCatalog(Seq<EffectKind> kinds, EffectChain initial) {
        (Kinds, Initial) = (kinds, initial);
        _byId = kinds.ToFrozenDictionary(static kind => kind.Id);
        _info = new(() => EffectChainJson.TypeInfo(this));
    }

    public Seq<EffectKind> Kinds { get; }
    public EffectChain Initial { get; }
    public JsonTypeInfo<EffectChain> Info => _info.Value;

    public static EffectCatalog Standard { get; } = Validated(
        Registered<Denoise>("7465f313-020e-49ce-acd3-58ade34c750a", EffectStage.SceneLight, EffectFamily.Detail, ["clean", "smooth", "fireflies", "oidn"]) with { Mixes = false },
        Registered("5bfb53d0-6c96-4fc2-bf47-fd7662e4182b", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["stars", "night sky", "nebula", "cosmos"], static (Starfield state) => state.StarExposure) with { Exposure = 0f, Where = Coverage.Sky },
        Registered("a65107ea-d4f1-4b61-ac09-b74d67ba8935", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["haze", "mist", "atmosphere", "aerial"], static (Fog state) => state.Amount) with { Exposure = 0f },
        Registered("02b3f7af-ac4c-4df2-a65c-9ace3c5e2af8", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["sun", "clouds", "horizon", "daylight", "aerial perspective"], static (Sky state) => state.Haze),
        Registered("77743df8-86ad-48bc-b60a-a08a5dc51818", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["clouds", "smoke", "perlin", "voronoi"], static (NoiseTexture state) => state.Warp) with { Exposure = 0f },
        Registered("36ac0f92-c557-4d37-a728-cb2249510efe", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["flames", "embers", "fire"], static (NoiseTexture state) => state.Warp) with { Exposure = 0f, Preset = nameof(NoiseTexture.Fire), State = NoiseTexture.Fire },
        Registered("31555b4a-ff97-4387-946f-e7e9b0a131e8", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["rain", "snow", "sparks", "dust", "flakes"], static (ParticleField state) => state.Elements.Density.Value) with { Exposure = 0f },
        Registered<Lightning>("60ad6377-8592-43dd-acd2-cc3ef03f7b5f", EffectStage.SceneLight, EffectFamily.Atmosphere, ["bolt", "storm", "arc", "electric"]) with { Exposure = 0f },
        Registered<LightRays>("ff29c5af-33af-4817-90a1-910fdbb21909", EffectStage.SceneLight, EffectFamily.Optics, ["god rays", "sunbeams", "crepuscular"]) with { Exposure = 0f },
        Registered<LensFlare>("05985670-b6cb-40da-9e8e-0f6ac2d30a70", EffectStage.SceneLight, EffectFamily.Optics, ["flare", "anamorphic", "starburst"]) with { Exposure = 0f },
        Registered("3213d575-58cc-4a78-b13a-d130c437f053", EffectStage.SceneLight, EffectFamily.Grading,
            ["exposure", "brightness", "light", "ev"], static (SceneExposure state) => state.Stops),
        Registered("c32e1536-d129-432d-b5ae-6da715024b02", EffectStage.SceneLight, EffectFamily.Grading,
            ["warmth", "temperature", "kelvin", "tint"], static (WhiteBalance state) => state.White.Cct),
        Registered("7400690e-f17b-4539-a88a-38b5bfa154fd", EffectStage.SceneLight, EffectFamily.Optics,
            ["blur", "depth of field", "dof", "bokeh"], static (Defocus state) => state.Radius.Value),
        Registered("944522ca-dde2-4e3e-81b0-82565728951b", EffectStage.SceneLight, EffectFamily.Optics,
            ["distortion", "barrel", "chromatic"], static (LensProfile state) => state.Dispersion),
        Registered("106bf35b-4759-4e08-a0a3-38f02c7be061", EffectStage.SceneLight, EffectFamily.Optics,
            ["color fringe", "purple fringe", "ca"], static (AxialAberration state) => state.Radius.Value),
        Registered("b8bf3b1d-0d30-4019-b5d5-417dba7936db", EffectStage.SceneLight, EffectFamily.Optics, ["glow", "glare", "soft light", "diffusion"], static (Bloom state) => state.Strength),
        Registered("134e641a-47aa-4f42-9084-8040f3568e94", EffectStage.SceneLight, EffectFamily.Optics, ["glare", "scatter", "wash", "haze"], static (VeilingGlare state) => state.Size),
        Registered("166dcfdb-9388-4cde-ac2b-2c5fe76e4604", EffectStage.SceneLight, EffectFamily.Optics, ["starburst", "diffraction", "sunstar"], static (StarGlare state) => state.Radius),
        Registered("d3df8c60-5cc3-4c70-bbf7-2996bd2d7fd0", EffectStage.SceneLight, EffectFamily.Optics,
            ["lens ghosts", "reflections", "flare"], static (Ghosts state) => state.Modulation) with { Exposure = 0f },
        Registered<Vignette>("f4afa240-2e97-469d-8f23-ce02aab2f499", EffectStage.SceneLight, EffectFamily.Optics, ["dark corners", "edge falloff", "frame"]),
        Registered("6a47cbbf-f6a2-4b53-9b6d-6ccd6c5ede48", EffectStage.SceneLight, EffectFamily.Optics,
            ["film glow", "red fringe", "cinestill"], static (Halation state) => state.Radius) with { Exposure = 0f },
        Registered("f7d32275-fcbc-4c8a-ad36-8826d09678a5", EffectStage.SceneLight, EffectFamily.Warping,
            ["fisheye", "panini", "projection", "360"], static (Panorama state) => state.Heading),
        Registered("30219496-aff4-482e-91cc-8059f0a1532e", EffectStage.SceneLight, EffectFamily.Warping, ["swirl", "vortex", "spiral", "twist"], static (Twirl state) => state.Angle),
        Registered("44c0cd28-8f52-44c7-b508-946cf6cd29cc", EffectStage.SceneLight, EffectFamily.Warping, ["pinch", "bloat", "magnify", "swell", "spherize"], static (Bulge state) => state.Amount),
        Registered("651cc9ac-db9d-48b7-935b-142916a94f16", EffectStage.SceneLight, EffectFamily.Warping,
            ["ripple", "waves", "water", "wobble", "zigzag", "pond"], static (WaveWarp state) => state.MaxAmplitude),
        Registered("3017b4d2-68e3-46f7-984e-daafecefe685", EffectStage.SceneLight, EffectFamily.Warping,
            ["heat haze", "shimmer", "distort", "wavy"], static (Turbulence state) => state.Noise.DriftY),
        Registered<Liquify>("0f6c2f0e-52a1-4d0b-8f0c-6d1b7e2f9a34", EffectStage.SceneLight, EffectFamily.Warping, ["push", "smudge", "forward warp", "brush"]),
        Registered("b7d4a9c1-3e58-4f27-9c6a-15e0d8b2f743", EffectStage.SceneLight, EffectFamily.Warping,
            ["scroll", "roll", "curled paper"], static (EdgeCurl state) => state.Curl),
        Registered<MapDisplacement>("3833180c-a491-44a2-961d-a875bc57874b", EffectStage.SceneLight, EffectFamily.Warping, ["displace", "stmap", "uv map", "refract"]),
        Registered("52c0caf8-262f-49d1-90d0-0bac92cedbc8", EffectStage.SceneLight, EffectFamily.Warping,
            ["raindrops", "frosted", "refraction", "wet"], static (Glass state) => state.Strength),
        Registered("d21a93e6-91f0-497e-b9f9-21f030037564", EffectStage.SceneLight, EffectFamily.Warping, ["mirror", "symmetry", "prism"], static (Kaleidoscope state) => state.Mirrors),
        Registered<PolarCoordinates>("1f0dfd6b-db2d-41e6-8b94-0bc199d18cab", EffectStage.SceneLight, EffectFamily.Warping, ["little planet", "polar", "wrap"]),
        Registered("2840e7bd-5137-4e50-99c2-82efcea276b7", EffectStage.SceneLight, EffectFamily.Warping,
            ["scale", "rotate", "pan", "skew", "crop", "handheld", "jitter", "tremor"], static (AffineTransform state) => state.Zoom),
        Registered<CornerPin>("106fb69d-480f-430a-95f0-cc9ee4bea176", EffectStage.SceneLight, EffectFamily.Warping, ["perspective", "keystone", "quad", "tilt"]),
        Registered<ChannelMixer>("570b0a76-a94d-4749-b0a7-b9ec2e1fc36f", EffectStage.SceneLight, EffectFamily.Grading, ["rgb mixer", "monochrome", "black and white"]),
        Registered("556b0475-308d-4a3d-b366-f541d6666a00", EffectStage.SceneLight, EffectFamily.Grading,
            ["lift gamma gain", "shadows", "grade"], static (ColorWheels state) => state.Wheels.Global.Master),
        Registered("8e3a41fa-43cb-4d27-a488-922a226a0e8a", EffectStage.SceneLight, EffectFamily.Grading,
            ["cdl", "asc cdl", "slope offset power"], static (ColorDecisionList state) => state.Correction.Saturation),
        Registered("c75e00ae-77a6-4a7f-9556-a2aa0d59a883", EffectStage.SceneLight, EffectFamily.Grading,
            ["contrast", "punch", "saturation", "vibrance"], static (ContrastGrade state) => state.Amount),
        Registered("485d8eb9-7e34-4c31-99c7-8c4aee2714dd", EffectStage.SceneLight, EffectFamily.Grading, ["black point", "white point", "clipping"], static (Levels state) => state.White),
        Registered("7d5790aa-72b9-5bbc-8989-1826b7540c84", EffectStage.SceneLight, EffectFamily.Grading,
            ["highlights", "shadows", "blacks", "whites"], static (ToneZones state) => state.Zones.SContrast),
        Registered("b10c1e89-0353-49ca-9e6e-5b9dc0c0c82c", EffectStage.SceneLight, EffectFamily.Grading,
            ["curves", "rgb curve", "s-curve"], static (PointCurveGrade state) => state.PreserveHue),
        Registered<HueCurveGrade>("c619d89b-47ee-4f89-bf6d-9a43711af308", EffectStage.SceneLight, EffectFamily.Grading, ["hsl", "hue vs sat", "color curves"]),
        Registered("e330c3e8-bff0-452a-87d7-fb23a5ec7fbe", EffectStage.SceneLight, EffectFamily.Grading,
            ["qualifier", "key color", "recolor"], static (SelectiveColor state) => state.Saturation),
        Registered<HueIsolation>("7d1e5a92-c64b-4f38-9e07-b3a28c51d6f4", EffectStage.SceneLight, EffectFamily.Grading, ["color splash", "spot color", "isolate hue"]),
        Registered<GradientMapping>("b278e80b-5018-4dbc-9910-e477e852ff02", EffectStage.SceneLight, EffectFamily.Grading, ["duotone", "false color", "split tone"]),
        Registered<ReferenceGamutCompression>("2f6b8d41-93c7-4e0a-b5d2-7a1c64e9f308", EffectStage.SceneLight, EffectFamily.Grading, ["gamut", "aces", "out of gamut"]),
        Registered<ColorLut>("91b7f223-a7ab-4cec-aa60-99755bdd23d6", EffectStage.SceneLight, EffectFamily.Grading, ["lut", "cube", "3dl", "film look"]),
        Registered("ce14bc1b-2e14-41c0-91d5-54e4886e3d1d", EffectStage.SceneLight, EffectFamily.Detail,
            ["crisp", "unsharp", "focus", "detail"], static (Sharpen state) => state.Sharpness) with { Scale = EffectScale.Fine },
        Registered("b03f5ab9-d399-4e1e-95ac-ece13e441ced", EffectStage.SceneLight, EffectFamily.Film,
            ["grain", "35mm", "analog", "film"], static (FilmGrain state) => state.Intensity) with { Scale = EffectScale.Fine },
        Registered("5d0c2f0e-7b1a-4c55-9a83-2f6e1d94b7c8", EffectStage.SceneLight, EffectFamily.Film,
            ["negative", "print", "halation", "stock", "push", "scan"], static (FilmPhotograph state) => state.Process.Exposure),
        Registered("a9cab48c-9612-4712-85f5-eafd71be51b6", EffectStage.SceneLight, EffectFamily.Film,
            ["iso", "noise", "low light", "photon"], static (SensorNoise state) => state.Shot) with { Scale = EffectScale.Fine },
        Registered("49dd6485-0396-4b83-8744-516aecbffe53", EffectStage.SceneLight, EffectFamily.Detail,
            ["clarity", "texture", "structure", "shadows", "highlights", "local contrast", "detail bands"], static (LocalTone state) => state.Clarity),
        Registered("f1e97ddb-45a5-43c4-ab51-a4cb4a507b1d", EffectStage.SceneLight, EffectFamily.Detail, ["clahe", "histogram", "adaptive contrast"], static (Equalize state) => state.Amount),
        Registered("2538f1c0-a815-4e38-b32e-3af9c49844c1", EffectStage.SceneLight, EffectFamily.Detail, ["denoise", "grain", "iso", "chroma noise"], static (NoiseRemoval state) => state.Luminance) with { Scale = EffectScale.Fine },
        Registered("29547332-4214-49ec-b8bc-aaed84e65797", EffectStage.SceneLight, EffectFamily.Detail, ["dust", "scratches", "spots", "restore"], static (DustRemoval state) => state.Threshold) with { Scale = EffectScale.Fine },
        Registered("5c59f410-c073-48ff-9d28-6da89a55b58a", EffectStage.SceneLight, EffectFamily.Detail, ["purple fringe", "chromatic aberration"], static (Defringe state) => state.Amount) with { Scale = EffectScale.Fine },
        Registered("4d2b0d58-91ed-42d1-92b6-95069c1583db", EffectStage.SceneLight, EffectFamily.Grading, ["cmyk", "ink", "hue families", "whites", "blacks"], static (InkAdjustment state) => state.Amount),
        Registered("e35b6cfa-8fd1-4d46-a51d-05278acb9116", EffectStage.SceneLight, EffectFamily.Grading, ["black and white", "red filter", "panchromatic"], static (Monochrome state) => state.Amount),
        Registered("4ab0aef0-b311-436f-a46e-e6680b944e65", EffectStage.SceneLight, EffectFamily.Grading, ["color blind", "protanopia", "deuteranopia", "tritanopia", "daltonize"], static (ColorVision state) => state.Severity),
        Registered("72443a3b-a5f1-4018-8368-7ad55d5f6127", EffectStage.SceneLight, EffectFamily.Film, ["projector", "strobe", "flutter"], static (FilmFlicker state) => state.Depth),
        Registered<GuidedFilter>("78583ecf-148b-49aa-ae25-f666a8f2ee49", EffectStage.SceneLight, EffectFamily.Detail, ["edge preserving", "smooth"]),
        Registered("ebcda9dc-18e1-4391-a274-469a12543b8e", EffectStage.SceneLight, EffectFamily.Atmosphere, ["haze", "mist", "atmosphere"], static (Dehaze state) => state.Strength),
        Registered("e1e862f2-10ae-4f1f-86a3-edf854b27801", EffectStage.SceneLight, EffectFamily.Grading,
            ["relight", "fill light", "rim light", "depth", "normal"], static (DepthRelight state) => state.Light.Intensity),
        Registered("d323925f-9e10-4496-b185-02663837db49", EffectStage.SceneLight, EffectFamily.Optics,
            ["shutter", "motion blur", "walkthrough", "camera movement"], static (CameraMotionBlur state) => state.Shutter.Exposure),
        Registered("6de846df-4a38-4cf5-8b8d-f3884f176d88", EffectStage.SceneLight, EffectFamily.Patterns,
            ["ambient", "ao", "contact", "clay"], static (AmbientOcclusion state) => state.Strength),
        Registered("6d887074-44a2-4631-99b1-d376dd72728e", EffectStage.SceneLight, EffectFamily.Patterns, ["sunlight", "shade", "daylight"], static (SunShadow state) => state.Strength),
        Registered<GainMap>("33fe646e-a6f8-4eae-ab74-a4844fd7051a", EffectStage.SceneLight, EffectFamily.Formation, ["HDR", "headroom", "ISO 21496"]),
        Registered("1e0ef07a-e1e0-4f21-b450-3e462d9f659e", EffectStage.SceneLight, EffectFamily.Film, ["light leak", "film burn", "flare"], static (LightLeak state) => state.Strength),
        Registered<ImageFormation>("72433230-65e7-4c28-b1a9-0afa4e6f32e2", EffectStage.Formation, EffectFamily.Formation,
            ["tone map", "agx", "aces", "filmic"]) with { Mixes = false, Initial = true },
        Registered<ColorLut>("d8948345-e067-46c3-9e56-52229c540f9c", EffectStage.Display, EffectFamily.Grading, ["display lut", "cube", "print lut"]),
        Registered<GradientMapping>("a6ed1fc0-61f1-416d-91a9-0a618b178d9a", EffectStage.Display, EffectFamily.Print,
            ["paper", "inking", "cyanotype", "duotone", "luminance ramp"]) with { Preset = "Print Toning" },
        Registered("3f5e6947-cf6e-4623-a607-5ddda6e05486", EffectStage.Display, EffectFamily.Print, ["pixelate", "pixels", "stained glass"], static (Mosaic state) => state.Size),
        Registered("6666a316-3ff8-49ce-a566-34d9531372ea", EffectStage.Display, EffectFamily.Print, ["bands", "quantize", "screenprint"], static (Posterize state) => state.Levels),
        Registered("b0fd305b-80fb-4726-ab16-ca4223c7d61c", EffectStage.Display, EffectFamily.Print,
            ["indexed", "gif", "retro", "quantize"], static (PaletteReduction state) => state.DitherStrength),
        Registered("fc33be5b-eb04-4bb7-b890-89e5778451c9", EffectStage.Display, EffectFamily.Print,
            ["gameboy", "cga", "recolor", "palette"], static (PaletteMapping state) => state.DitherStrength),
        Registered("d0635c79-6508-4cc8-85fc-4fbc0af55405", EffectStage.Display, EffectFamily.Print, ["newspaper", "cmyk", "dots", "risograph"], static (Halftone state) => state.Size),
        Registered<InkPrint>("068d01cd-667a-48a7-8b79-ce40828da589", EffectStage.Display, EffectFamily.Print,
            ["newsprint", "offset", "risograph", "letterpress", "linocut", "engraving", "photocopy", "scan", "torn", "crumpled", "poster"]),
        Registered("1aa387a7-1493-4d9f-aeb2-0c9a1b5773b8", EffectStage.Display, EffectFamily.Print, ["ascii", "text art", "typewriter", "matrix"], static (GlyphCells state) => state.Size),
        Registered("d9419256-acc5-4728-b874-d9b529d5cab4", EffectStage.Display, EffectFamily.Video, ["smear", "streak", "glitch sort", "melt"], static (PixelSort state) => state.High),
        Registered("dbf0553d-7010-4f70-b0c8-1df82c2b722b", EffectStage.Display, EffectFamily.Detail,
            ["kuwahara", "oil paint", "brush", "paint"], static (Painterly state) => state.Size.Value),
        Registered<EdgeDetect>("965adbbd-2586-4504-8fc7-efff82b7983c", EffectStage.Display, EffectFamily.Detail, ["sketch", "sobel", "ink", "line art"]) with { Exposure = 0f },
        Registered("8a1307d8-a9b1-4d95-b44c-64e8ab72b3d4", EffectStage.Display, EffectFamily.Detail,
            ["wireframe", "toon", "cel", "contour", "pen"], static (GeometryOutline state) => state.Outer.Width.Value) with { Exposure = 0f },
        Registered("2c3dfe8b-89b8-42d4-9bab-7c1f920b02e5", EffectStage.Display, EffectFamily.Film,
            ["dust", "scratches", "hairs", "vintage"], static (FilmDamage state) => state.Wear.Amount),
        Registered("de4f9efc-1a2c-4668-814f-0f280ded7917", EffectStage.Display, EffectFamily.Video,
            ["jpeg", "compression", "artifacts", "lowres"], static (CodecDamage state) => state.Quality) with { Scale = EffectScale.Fine },
        Registered("50657d74-77ee-4dc0-99c9-01b94b4ff0d0", EffectStage.Display, EffectFamily.Video,
            ["datamosh", "rgb split", "tear", "corrupt"], static (Glitch state) => state.Blocks.Density.Value),
        Registered("c33c6983-8c08-4ace-b768-dd7988d96500", EffectStage.Display, EffectFamily.Video,
            ["vhs", "tape", "ntsc", "pal", "secam", "tracking", "static", "antenna"], static (AnalogVideo state) => state.Copies),
        Registered("0bfccb12-f88d-4843-8836-e91acfd439a2", EffectStage.Display, EffectFamily.Video,
            ["crt", "scanlines", "phosphor", "tv", "retro", "monitor", "terminal", "lcd", "oled", "led wall", "e-ink", "dot matrix", "handheld", "segment digits", "subpixels"],
            static (ScreenDisplay state) => state.View.zoom),
        Registered("99007c9c-22fe-4569-a242-ae2392a3a08d", EffectStage.Display, EffectFamily.Patterns,
            ["gradient", "ramp", "wash", "backdrop"], static (GradientFill state) => state.Width) with { Exposure = 0f },
        Registered<CornerGradient>("cd4ad9d9-44cd-49d1-ad8f-a332aadd6d8d", EffectStage.Display, EffectFamily.Patterns, ["4-color", "mesh gradient", "corners"]) with { Exposure = 0f },
        Registered("5f038b25-23a2-4811-a299-2b16aab19fdc", EffectStage.Display, EffectFamily.Patterns,
            ["wash", "color points", "gradient"], static (ColorField state) => state.Falloff) with { Exposure = 0f },
        Registered("45ae93a8-0400-486a-af24-b70e9f05598d", EffectStage.Display, EffectFamily.Patterns,
            ["bars", "chevron", "herringbone", "lines"], static (Stripes state) => state.Wavelength) with { Exposure = 0f },
        Registered("fc4fd80c-73d9-4184-bad1-a759b4182f60", EffectStage.Display, EffectFamily.Patterns,
            ["checkerboard", "bricks", "tile", "lattice"], static (Grid state) => state.Cell) with { Exposure = 0f },
        Registered("e7c2ca0d-f654-4980-b540-2314d6c58de2", EffectStage.Display, EffectFamily.Patterns,
            ["circle", "box", "polygon", "mask", "stamp"], static (Shapes state) => state.First.Width) with { Exposure = 0f },
        Registered("0c9d5e47-3b1f-4d86-9a52-7e64f1b8c2ad", EffectStage.Display, EffectFamily.Patterns,
            ["petals", "leaves", "confetti", "glitter"], static (Flakes state) => state.Elements.Density.Value) with { Exposure = 0f },
        Registered<Letterbox>("1f4355d5-07b5-417c-8ff7-4373e3efc668", EffectStage.Display, EffectFamily.Patterns, ["cinema", "bars", "crop", "aspect", "matte"]) with { Exposure = 0f },
        Registered("73de6b15-5b06-4bf7-a87a-93d6474243ec", EffectStage.Display, EffectFamily.Detail,
            ["banding", "gradient", "sky", "quantization"], static (Deband state) => state.Threshold) with { Scale = EffectScale.Fine },
        Registered("404902df-30dc-4e61-88d7-9a50f9703ecd", EffectStage.Display, EffectFamily.Detail,
            ["jaggies", "aliasing", "smoothing"], static (EdgeAntialias state) => state.Threshold) with { Scale = EffectScale.Fine },
        Registered("0661fd7b-dcb4-4694-8d12-643fd4ed858f", EffectStage.Display, EffectFamily.Print,
            ["etch", "banknote", "crosshatch"], static (LineEngraving state) => state.Spacing) with { Scale = EffectScale.Fine },
        Registered("f3aaefa0-4b5b-4022-8898-34dcf16a1244", EffectStage.Display, EffectFamily.Print,
            ["hatching", "crosshatch", "stipple", "dots", "pencil"], static (SurfacePrint state) => state.Spacing) with { Scale = EffectScale.Fine },
        Registered("5bdb4448-b04b-4ac4-bb6c-6860d2cd9c80", EffectStage.Display, EffectFamily.Print,
            ["topography", "elevation bands", "contour lines", "level lines"], static (Isolines state) => state.Interval),
        Registered("d07f65bd-5919-4b23-a2e5-fc2238993ff8", EffectStage.Display, EffectFamily.Grading,
            ["reference photo", "match palette", "color transfer", "colour match"], static (ColorMatch state) => state.Strength),
        Registered("f2d92349-c684-4276-86dd-587c71634aff", EffectStage.Display, EffectFamily.Formation,
            ["dither", "banding", "blue noise", "8-bit"], static (OutputDither state) => state.Amount) with { Initial = true, Scale = EffectScale.Fine }).ThrowIfFail();

    [MethodShape]
    public static Fin<EffectCatalog> Validated(params Seq<EffectKind> kinds)
        => from unique in toSeq(kinds.CountBy(static kind => kind.Id)).Find(static held => held.Value > 1)
               .Traverse(static repeated => Fin.Fail<Unit>(Fault.Of(ImagingReason.Repeated, repeated.Key))).As()
           from initial in EffectChain.Validated(kinds.Filter(static kind => kind.Initial).Map(static kind => kind.First))
           select new EffectCatalog(kinds, initial);

    public Option<EffectKind> Find(Guid id) => _byId.TryGetValue(id, out EffectKind? kind) ? Some(kind) : None;

    private static EffectKind<T> Registered<T>(string id, EffectStage stage, EffectFamily family, Seq<string> synonyms)
        where T : class, IEffect<T>
        => Guid.TryParse(id, out Guid key) ? EffectKind.Of<T>(key, stage, family) with { Synonyms = synonyms }
            : Fault.Of(ImagingReason.Malformed, id).Throw<EffectKind<T>>();

    private static EffectKind<T> Registered<T, TValue>(string id, EffectStage stage, EffectFamily family, Seq<string> synonyms, Expression<Func<T, TValue>> main)
        where T : class, IEffect<T> where TValue : notnull
        => Registered<T>(id, stage, family, synonyms) with { Main = Effect.Setting(main) };
}
