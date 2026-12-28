using System.Linq.Expressions;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Print;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Volumes;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EffectCatalog {
    private readonly FrozenDictionary<string, EffectKind> _byKey;
    private readonly FrozenDictionary<Type, EffectKind> _firstByType;
    private readonly Lazy<JsonTypeInfo<EffectChain>> _info;

    private EffectCatalog(Seq<EffectKind> kinds, EffectChain initial) {
        (Kinds, Initial) = (kinds, initial);
        _byKey = kinds.ToFrozenDictionary(static kind => kind.Key, StringComparer.Ordinal);
        _firstByType = kinds.AsEnumerable().DistinctBy(static kind => kind.StateType).ToFrozenDictionary(static kind => kind.StateType);
        _info = new(() => EffectChainJson.TypeInfo(this));
    }

    public Seq<EffectKind> Kinds { get; }
    public EffectChain Initial { get; }
    public JsonTypeInfo<EffectChain> Info => _info.Value;

    public static EffectCatalog Standard { get; } = Validated(
        Registered("retiming", EffectStage.SceneLight, EffectFamily.Video, ["speed", "slow motion", "optical flow", "interpolation", "reverse"], static (Retiming state) => state.Speed),
        Registered("deflicker", EffectStage.SceneLight, EffectFamily.Video, ["flicker removal", "exposure", "timelapse"], static (Deflicker state) => state.Amount),
        Registered<Denoise>("denoise", EffectStage.SceneLight, EffectFamily.Detail, ["clean", "smooth", "fireflies", "oidn"]) with { Mixes = false },
        Registered("starfield", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["stars", "night sky", "nebula", "cosmos"], static (Starfield state) => state.StarExposure) with { Exposure = 0f, Where = Coverage.Sky },
        Registered("fog", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["haze", "mist", "atmosphere", "aerial"], static (Fog state) => state.Amount) with { Exposure = 0f },
        Registered("sky", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["sun", "clouds", "horizon", "daylight", "aerial perspective"], static (Sky state) => state.White),
        Registered<VolumeScene>("volumes", EffectStage.SceneLight, EffectFamily.Atmosphere, ["fog", "smoke", "fire", "steam", "shafts", "god rays"]) with { Exposure = 0f },
        Registered("fire", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["flames", "campfire", "candle", "torch", "embers", "sparks", "gas"], static (FlatFire state) => state.Side) with { Exposure = 0f },
        Registered("noise-texture", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["clouds", "smoke", "perlin", "voronoi"], static (NoiseTexture state) => state.Warp) with { Exposure = 0f },
        Registered("particle-field", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["motes", "dust", "bokeh", "floating lights"], static (ParticleField state) => state.Elements.Density.Value) with { Exposure = 0f },
        Registered<Weather>("weather", EffectStage.SceneLight, EffectFamily.Atmosphere, ["rain", "snow", "sleet", "storm", "blizzard"]) with { Exposure = 0f },
        Registered<GroundWeather>("ground-weather", EffectStage.SceneLight, EffectFamily.Atmosphere, ["wet street", "puddles", "snow", "ice", "thaw", "flood"]) with { Exposure = 0f },
        Registered<Sea>("sea", EffectStage.SceneLight, EffectFamily.Atmosphere, ["ocean", "water", "lake", "harbor", "waves", "foam"]) with { Exposure = 0f },
        Registered("light-net", EffectStage.SceneLight, EffectFamily.Atmosphere,
            ["caustics", "pool", "underwater", "water light", "seabed"], static (LightNet state) => state.Gain) with { Exposure = 0f },
        Registered<WetPane>("wet-pane", EffectStage.SceneLight, EffectFamily.Optics, ["raindrops", "window", "fogged glass", "wiper", "condensation"]) with { Exposure = 0f },
        Registered<Lightning>("lightning", EffectStage.SceneLight, EffectFamily.Atmosphere, ["bolt", "storm", "arc", "electric"]) with { Exposure = 0f },
        Registered<FlareScene>("lens-flare", EffectStage.SceneLight, EffectFamily.Optics, ["flare", "anamorphic", "starburst", "double gauss"]) with {
            Exposure = 0f,
            Preset = "Lens Flare",
            Controls = [
                Effect.Setting(static (FlareScene state) => state.Lamps), Effect.Setting(static (FlareScene state) => state.Size),
                Effect.Setting(static (FlareScene state) => state.Glass), Effect.Setting(static (FlareScene state) => state.Flare.Lens.Focus.FNumber),
            ],
        },
        Registered<FlareScene>("light-rays", EffectStage.SceneLight, EffectFamily.Optics, ["god rays", "sunbeams", "crepuscular"]) with {
            Exposure = 0f,
            Preset = "Light Rays",
            State = FlareScene.Beams,
            Controls = [
                Effect.Setting(static (FlareScene state) => state.Lamps), Effect.Setting(static (FlareScene state) => state.Shafts.Reach), Effect.Setting(static (FlareScene state) => state.Threshold),
            ],
        },
        Registered("scene-exposure", EffectStage.SceneLight, EffectFamily.Grading,
            ["exposure", "brightness", "light", "ev"], static (SceneExposure state) => state.Stops),
        Registered("white-balance", EffectStage.SceneLight, EffectFamily.Grading,
            ["warmth", "temperature", "kelvin", "tint"], static (WhiteBalance state) => state.White.Cct),
        Registered("defocus", EffectStage.SceneLight, EffectFamily.Optics,
            ["blur", "depth of field", "dof", "bokeh"], static (Defocus state) => state.Radius.Value),
        Registered("lens-profile", EffectStage.SceneLight, EffectFamily.Optics,
            ["distortion", "barrel", "chromatic"], static (LensProfile state) => state.Dispersion),
        Registered("axial-aberration", EffectStage.SceneLight, EffectFamily.Optics,
            ["color fringe", "purple fringe", "ca"], static (AxialAberration state) => state.Radius.Value),
        Registered("indirect-light", EffectStage.SceneLight, EffectFamily.Optics,
            ["neon", "light spill", "bounce light", "radiosity", "global illumination"], static (IndirectLight state) => state.Reach) with { Exposure = 0f },
        Registered<GlareScene>("bloom", EffectStage.SceneLight, EffectFamily.Optics, ["glow", "glare", "soft light", "diffusion", "wet lens"]) with { Preset = nameof(GlareScene.Bloom), Controls = Spreading },
        Registered<GlareScene>("veiling-glare", EffectStage.SceneLight, EffectFamily.Optics, ["glare", "scatter", "wash", "haze", "eye"]) with { Preset = "Veiling Glare", State = GlareScene.Veil, Controls = Spreading },
        Registered<GlareScene>("star-glare", EffectStage.SceneLight, EffectFamily.Optics, ["starburst", "diffraction", "sunstar"]) with {
            Preset = "Star Glare",
            State = GlareScene.Starburst,
            Controls = [
                Effect.Setting(Property.Of(static (Diffraction star) => star.Radius).Under<GlareScene>(static glare => glare.Star, static (glare, star) => glare with { Star = star })),
                Effect.Setting(static (GlareScene state) => state.Glare.Highlights), Effect.Setting(static (GlareScene state) => state.Glare.Threshold),
            ],
        },
        Registered<FlareScene>("ghosts", EffectStage.SceneLight, EffectFamily.Optics, ["lens ghosts", "reflections", "flare"]) with {
            Exposure = 0f,
            Preset = "Ghosts",
            State = FlareScene.Images,
            Controls = [Effect.Setting(static (FlareScene state) => state.Ghosts.Count), Effect.Setting(static (FlareScene state) => state.Threshold)],
        },
        Registered<Vignette>("vignette", EffectStage.SceneLight, EffectFamily.Optics, ["dark corners", "edge falloff", "frame"]),
        Registered<GlareScene>("halation", EffectStage.SceneLight, EffectFamily.Optics, ["film glow", "red fringe", "cinestill"]) with {
            Preset = nameof(GlareScene.Halation),
            State = GlareScene.Halation,
            Controls = Spreading,
        },
        Registered("panorama", EffectStage.SceneLight, EffectFamily.Warping,
            ["fisheye", "panini", "projection", "360"], static (Panorama state) => state.Heading),
        Registered("twirl", EffectStage.SceneLight, EffectFamily.Warping,
            ["swirl", "vortex", "spiral", "twist", "zoom"], static (RadialWarp state) => state.Turn) with { Preset = "Twirl" },
        Registered("bulge", EffectStage.SceneLight, EffectFamily.Warping,
            ["pinch", "bloat", "magnify", "swell", "spherize"], static (RadialWarp state) => state.Swell) with { Preset = nameof(RadialWarp.Bulge), State = RadialWarp.Bulge },
        Registered("wave-warp", EffectStage.SceneLight, EffectFamily.Warping,
            ["ripple", "waves", "water", "wobble", "zigzag", "pond"], static (WaveWarp state) => state.MaxAmplitude),
        Registered<RippleWarp>("ripples", EffectStage.SceneLight, EffectFamily.Warping, ["raindrop", "touch", "still water", "rings", "shock wave"]),
        Registered<PoleWarp>("poles", EffectStage.SceneLight, EffectFamily.Warping, ["attract", "repel", "magnet", "whirlpool", "vortex", "black hole", "gravity"]),
        Registered<LatticeWarp>("lattice", EffectStage.SceneLight, EffectFamily.Warping, ["mesh warp", "grid warp", "cage", "bend", "free transform", "puppet"]),
        Registered("turbulence", EffectStage.SceneLight, EffectFamily.Warping,
            ["heat haze", "shimmer", "distort", "wavy"], static (Turbulence state) => state.Noise.DriftY),
        Registered<Liquify>("liquify", EffectStage.SceneLight, EffectFamily.Warping, ["push", "smudge", "forward warp", "brush"]),
        Registered("edge-curl", EffectStage.SceneLight, EffectFamily.Warping,
            ["scroll", "roll", "curled paper"], static (EdgeCurl state) => state.Curl),
        Registered<MapDisplacement>("map-displacement", EffectStage.SceneLight, EffectFamily.Warping, ["displace", "stmap", "uv map", "refract", "motion", "optical flow"]),
        Registered("color-offset", EffectStage.SceneLight, EffectFamily.Warping, ["color separation", "chromatic", "focus", "motion trail"], static (ColorOffset state) => state.Limit),
        Registered<PoseHold>("pose-hold", EffectStage.SceneLight, EffectFamily.Warping, ["pose", "hold", "on twos", "object", "camera"]) with { Exposure = 0f },
        Registered("slit-scan", EffectStage.SceneLight, EffectFamily.Warping, ["slit scan", "time", "strips", "streak"], static (SlitScan state) => state.Speed),
        Registered("echo", EffectStage.SceneLight, EffectFamily.Warping, ["copies", "trails", "feedback", "delay"], static (Echo state) => state.Decay),
        Registered("glass", EffectStage.SceneLight, EffectFamily.Warping,
            ["fluted", "reeded", "frosted", "pressed", "blocks", "refraction", "window"], static (Glass state) => state.Distance),
        Registered("kaleidoscope", EffectStage.SceneLight, EffectFamily.Warping, ["mirror", "symmetry", "prism"], static (RadialWarp state) => state.Mirrors) with {
            Preset = nameof(RadialWarp.Kaleidoscope),
            State = RadialWarp.Kaleidoscope,
        },
        Registered("polar-coordinates", EffectStage.SceneLight, EffectFamily.Warping, ["little planet", "polar", "wrap", "tunnel"], static (RadialWarp state) => state.Unrolling) with {
            Preset = nameof(RadialWarp.PolarCoordinates),
            State = RadialWarp.PolarCoordinates,
        },
        Registered("droste", EffectStage.SceneLight, EffectFamily.Warping, ["picture in picture", "recursive", "infinite zoom", "escher", "spiral"], static (RadialWarp state) => state.Repeat) with {
            Preset = nameof(RadialWarp.Droste),
            State = RadialWarp.Droste,
        },
        Registered("affine-transform", EffectStage.SceneLight, EffectFamily.Warping,
            ["scale", "rotate", "pan", "skew", "crop", "handheld", "jitter", "tremor"], static (AffineTransform state) => state.Zoom),
        Registered<CornerPin>("corner-pin", EffectStage.SceneLight, EffectFamily.Warping, ["perspective", "keystone", "quad", "tilt", "mural", "anamorphosis"]),
        Registered("color-moves", EffectStage.SceneLight, EffectFamily.Grading, ["replace color", "anchors", "oklab", "palette"], static (ColorMoves state) => state.Share),
        Registered("gamut-mapping", EffectStage.SceneLight, EffectFamily.Grading, ["fit primaries", "constant hue", "chroma compression"], static (GamutMapping state) => state.Onset),
        Registered<ChannelMixer>("channel-mixer", EffectStage.SceneLight, EffectFamily.Grading, ["rgb mixer", "monochrome", "black and white"]),
        Registered("color-wheels", EffectStage.SceneLight, EffectFamily.Grading,
            ["lift gamma gain", "shadows", "grade"], static (ColorWheels state) => state.Global.Master),
        Registered("color-decision-list", EffectStage.SceneLight, EffectFamily.Grading,
            ["cdl", "asc cdl", "slope offset power"], static (ColorDecisionList state) => state.Correction.Saturation),
        Registered<GradingPrimary>("primary-grade", EffectStage.SceneLight, EffectFamily.Grading,
            ["contrast", "punch", "saturation", "vibrance", "levels", "black point", "white point", "clipping"]) with {
            Preset = "Contrast and Saturation",
            State = new GradingPrimary.Linear(),
            Main = Graded(static light => light.Contrast.Master),
            Controls = [
                Graded(static light => light.Contrast.Master), Graded(static light => light.Pivot), Graded(static light => light.Saturation), Graded(static light => light.Vibrance),
                Graded(static light => light.Offset.Master), Graded(static light => light.Lift.Master),
            ],
        },
        Registered("grading-primary", EffectStage.SceneLight, EffectFamily.Grading,
            ["lift gamma gain", "offset", "printer points", "opencolorio", "primaries"], static (GradingPrimary state) => state.Saturation) with { Preset = "Lift, Gamma and Gain" },
        Registered("tone-zones", EffectStage.SceneLight, EffectFamily.Grading,
            ["highlights", "shadows", "blacks", "whites"], static (ToneZones state) => state.Contrast),
        Registered("night-sight", EffectStage.SceneLight, EffectFamily.Grading, ["night vision", "moonlight", "scotopic", "purkinje"], static (NightSight state) => state.Share),
        Registered("point-curve-grade", EffectStage.SceneLight, EffectFamily.Grading,
            ["rgb curve", "s-curve", "tone curve"], static (ColorCurves state) => state.PreserveHue) with {
            Preset = "Curves",
            Controls = [
                Effect.Setting(static (ColorCurves state) => state.Master), Effect.Setting(static (ColorCurves state) => state.Red),
                Effect.Setting(static (ColorCurves state) => state.Green), Effect.Setting(static (ColorCurves state) => state.Blue),
            ],
        },
        Registered<ColorCurves>("hue-curve-grade", EffectStage.SceneLight, EffectFamily.Grading, ["hsl", "hue vs sat", "color curves"]) with { Preset = "Hue Curves" },
        Registered("selective-color", EffectStage.SceneLight, EffectFamily.Grading,
            ["qualifier", "key color", "recolor"], static (SelectiveColor state) => state.Saturation),
        Registered<SelectiveColor>("hue-isolation", EffectStage.SceneLight, EffectFamily.Grading, ["color splash", "spot color", "isolate hue"]) with {
            Preset = nameof(SelectiveColor.HueIsolation),
            State = SelectiveColor.HueIsolation,
        },
        Registered<GradientMapping>("gradient-mapping", EffectStage.SceneLight, EffectFamily.Grading, ["duotone", "false color", "split tone"]),
        Registered<ReferenceGamutCompression>("reference-gamut-compression", EffectStage.SceneLight, EffectFamily.Grading, ["gamut", "aces", "out of gamut"]),
        Registered<ColorLut>("color-lut", EffectStage.SceneLight, EffectFamily.Grading, ["lut", "cube", "3dl", "film look"]),
        Registered("sharpen", EffectStage.SceneLight, EffectFamily.Detail,
            ["crisp", "unsharp", "focus", "detail"], static (Sharpen state) => state.Sharpness) with { Fine = true },
        Registered("film-grain", EffectStage.SceneLight, EffectFamily.Film,
            ["grain", "35mm", "analog", "film"], static (FilmGrain state) => state.Intensity) with { Fine = true },
        Registered("film-photograph", EffectStage.SceneLight, EffectFamily.Film,
            ["negative", "print", "halation", "stock", "push", "scan", "dodge", "burn in"], static (FilmPhotograph state) => state.Process.Camera.Stops),
        Registered("sensor-noise", EffectStage.SceneLight, EffectFamily.Optics,
            ["iso", "noise", "low light", "photon", "infrared", "night vision", "thermal", "digicam"], static (SensorCapture state) => state.Exposure.Sensitivity) with {
            Fine = true,
            Preset = "Camera Sensor",
        },
        Registered("local-tone", EffectStage.SceneLight, EffectFamily.Detail,
            ["clarity", "texture", "structure", "shadows", "highlights", "local contrast", "detail bands"], static (LocalTone state) => state.Clarity),
        Registered("equalize", EffectStage.SceneLight, EffectFamily.Detail, ["clahe", "histogram", "adaptive contrast"], static (Equalize state) => state.Amount),
        Registered("noise-removal", EffectStage.SceneLight, EffectFamily.Detail, ["denoise", "grain", "iso", "chroma noise", "night", "high iso"], static (NoiseRemoval state) => state.Luminance) with {
            Fine = true,
            Controls = [Effect.Setting(static (NoiseRemoval state) => state.Luminance), Effect.Setting(static (NoiseRemoval state) => state.Chroma)],
        },
        Registered<Healing>("healing", EffectStage.SceneLight, EffectFamily.Detail,
            ["dust", "scratches", "spots", "hair", "restore", "remove object", "retouch", "clone stamp", "content-aware fill", "spot healing", "inpaint", "wire removal"]) with {
            Fine = true,
            Main = Dusted(static dust => dust.Threshold),
            Controls = [Dusted(static dust => dust.Threshold), Dusted(static dust => dust.Radius), Effect.Setting(static (Healing state) => state.Holes)],
        },
        Registered<Deblurring>("deblurring", EffectStage.SceneLight, EffectFamily.Detail, ["deconvolution", "refocus", "shake", "camera shake", "out of focus", "sharpen"]) with {
            Fine = true,
            Main = Lens(static focus => focus.Radius),
            Controls = [Lens(static focus => focus.Radius), Shaken(static shake => shake.Length), Shaken(static shake => shake.Direction), Effect.Setting(static (Deblurring state) => state.Overshoot)],
        },
        Registered("screen-key", EffectStage.SceneLight, EffectFamily.Detail, ["chroma key", "green screen", "blue screen", "spill"], static (ScreenKey state) => state.Balance),
        Registered("brightness-key", EffectStage.SceneLight, EffectFamily.Detail, ["luma key", "threshold", "edge matte"], static (BrightnessKey state) => state.Threshold),
        Registered<Cutout>("cutout", EffectStage.SceneLight, EffectFamily.Detail, ["hair", "matte", "replace background", "replace sky", "decontaminate", "spill", "edge color", "backdrop", "relight subject"]) with { Exposure = 0f },
        Registered("defringe", EffectStage.SceneLight, EffectFamily.Detail, ["purple fringe", "chromatic aberration"], static (Defringe state) => state.Amount) with { Fine = true },
        Registered("ink-adjustment", EffectStage.SceneLight, EffectFamily.Grading, ["cmyk", "ink", "hue families", "whites", "blacks"], static (InkAdjustment state) => state.Amount),
        Registered("monochrome", EffectStage.SceneLight, EffectFamily.Grading, ["black and white", "red filter", "panchromatic"], static (Monochrome state) => state.Amount),
        Registered("color-vision", EffectStage.SceneLight, EffectFamily.Grading, ["color blind", "protanopia", "deuteranopia", "tritanopia", "daltonize"], static (ColorVision state) => state.Severity),
        Registered<GuidedFilter>("guided-filter", EffectStage.SceneLight, EffectFamily.Detail, ["edge preserving", "smooth"]),
        Registered("dehaze", EffectStage.SceneLight, EffectFamily.Atmosphere, ["haze", "mist", "atmosphere"], static (Dehaze state) => state.Strength),
        Registered<DepthRelight>("depth-relight", EffectStage.SceneLight, EffectFamily.Grading, ["relight", "fill light", "rim light", "bounced light", "depth", "normal"]) with {
            Main = Effect.Setting(Property.Of(static (RelightLamp lamp) => lamp.Intensity).Under<DepthRelight>(
                static relight => relight.Lamps.Head, static (relight, lamp) => relight with { Lamps = lamp.Cons(relight.Lamps.Tail).Strict() })),
        },
        Registered("camera-motion-blur", EffectStage.SceneLight, EffectFamily.Optics,
            ["shutter", "motion blur", "walkthrough", "camera movement"], static (CameraMotionBlur state) => state.Shutter.Seconds),
        Registered<PathBlur>("path-blur", EffectStage.SceneLight, EffectFamily.Optics, ["motion blur", "spin blur", "zoom blur", "radial blur", "directional blur", "speed", "wheel"]),
        Registered("ambient-occlusion", EffectStage.SceneLight, EffectFamily.Patterns,
            ["ambient", "ao", "contact", "clay"], static (AmbientOcclusion state) => state.Strength),
        Registered("sun-shadow", EffectStage.SceneLight, EffectFamily.Patterns, ["sunlight", "shade", "daylight"], static (SunShadow state) => state.Strength),
        Registered("surface-reflection", EffectStage.SceneLight, EffectFamily.Optics,
            ["mirror", "polished floor", "wet floor", "puddle", "water"], static (SurfaceReflection state) => state.Reflectance) with { Exposure = 0f },
        Registered("surface-relief", EffectStage.SceneLight, EffectFamily.Detail,
            ["cavity", "ridges", "creases", "eye-dome lighting", "point cloud", "scan"], static (SurfaceRelief state) => state.Valley),
        Registered("surface-tones", EffectStage.SceneLight, EffectFamily.Patterns,
            ["clay", "matcap", "gooch", "depth map", "study model"], static (SurfaceTones state) => state.Kept) with { Exposure = 0f },
        Registered<GainMap>("gain-map", EffectStage.SceneLight, EffectFamily.Formation, ["HDR", "headroom", "ISO 21496"]),
        Registered<ImageFormation>("image-formation", EffectStage.Formation, EffectFamily.Formation,
            ["tone map", "agx", "aces", "filmic"]) with { Mixes = false, Initial = true },
        Registered<ColorLut>("display-lut", EffectStage.Display, EffectFamily.Grading, ["display lut", "cube", "print lut"]),
        Registered<GradientMapping>("print-toning", EffectStage.Display, EffectFamily.Print,
            ["paper", "inking", "cyanotype", "duotone", "luminance ramp"]) with { Preset = "Print Toning" },
        Registered("mosaic", EffectStage.Display, EffectFamily.Print, ["pixelate", "pixels", "stained glass"], static (Mosaic state) => state.Size),
        Registered("posterize", EffectStage.Display, EffectFamily.Print, ["bands", "quantize", "screenprint"], static (Posterize state) => state.Levels),
        Registered("palette-reduction", EffectStage.Display, EffectFamily.Print,
            ["indexed", "gif", "retro", "quantize", "gameboy", "cga", "recolor", "palette"], static (PaletteReduction state) => state.DitherStrength),
        Registered("halftone", EffectStage.Display, EffectFamily.Print, ["newspaper", "cmyk", "dots", "risograph"], static (Halftone state) => state.Size),
        Registered<InkPrint>("ink-print", EffectStage.Display, EffectFamily.Print,
            ["newsprint", "offset", "risograph", "letterpress", "linocut", "engraving", "photocopy", "scan", "torn", "crumpled", "poster"]),
        Registered("glyph-cells", EffectStage.Display, EffectFamily.Print, ["ascii", "text art", "typewriter", "matrix"], static (GlyphPage state) => state.Size),
        Registered("luma-chroma", EffectStage.Display, EffectFamily.Video, ["luminance", "saturation", "color difference", "planes", "ypbpr"], static (LumaChroma state) => state.Chroma),
        Registered("pixel-sort", EffectStage.Display, EffectFamily.Video, ["smear", "streak", "glitch sort", "melt"], static (PixelSort state) => state.High),
        Registered("painterly", EffectStage.Display, EffectFamily.Detail, ["kuwahara", "flat patches", "brush", "paint"], static (Kuwahara state) => state.Radius),
        Registered<PaintedSheet>("painted-sheet", EffectStage.Display, EffectFamily.Print, ["watercolor", "oil paint", "wash", "brush strokes", "impasto", "canvas"]),
        Registered("stipple", EffectStage.Display, EffectFamily.Print, ["pointillism", "ink dots", "pen"], static (Stipple state) => state.Dots) with { Fine = true },
        Registered("ink-lines", EffectStage.Display, EffectFamily.Detail, ["coherent lines", "inking", "sketch", "line art"], static (InkLines state) => state.Width),
        Registered<EdgeDetect>("edge-detect", EffectStage.Display, EffectFamily.Detail, ["sketch", "sobel", "ink", "line art"]) with { Exposure = 0f },
        Registered("geometry-outline", EffectStage.Display, EffectFamily.Detail,
            ["wireframe", "toon", "cel", "contour", "pen"], static (GeometryOutline state) => state.Outer.Width.Value) with { Exposure = 0f },
        Registered("film-damage", EffectStage.Display, EffectFamily.Film,
            ["dust", "scratches", "hairs", "vintage", "gate weave", "splice"], static (WornFilm state) => state.Wear.Damage.Marking.Amount),
        Registered<WornFilm>("film-flicker", EffectStage.Display, EffectFamily.Film, ["projector", "strobe", "flutter"]) with {
            Preset = "Film Flicker",
            State = WornFilm.Flicker,
            Main = Effect.Setting(Property.Of(static (FilmGate gate) => gate.Flicker).Under(Property.Of(static (WornFilm film) => film.Wear.Gate).Inside())),
        },
        Registered<WornFilm>("light-leak", EffectStage.Display, EffectFamily.Film, ["light leak", "flare", "fogged film", "roll end"]) with {
            Preset = "Light Leak",
            State = WornFilm.Leaking,
            Main = Effect.Setting(Property.Of(static (LightLeak leak) => leak.Exposure).Under<WornFilm>(
                static film => film.Leaks.Head, static (film, leak) => film with { Leaks = leak.Cons(film.Leaks.Tail).Strict() })),
        },
        Registered("film-burn", EffectStage.Display, EffectFamily.Film,
            ["burning", "projector", "stuck film", "melt", "blisters", "hole"], static (FilmBurn state) => state.Lamp.Pace),
        Registered("codec-damage", EffectStage.Display, EffectFamily.Video,
            ["jpeg", "compression", "artifacts", "lowres"], static (CodedVideo state) => state.Correction.Quality) with { Fine = true, Preset = nameof(CodecDamage), State = CodedVideo.SavedAgain },
        Registered("datamosh", EffectStage.Display, EffectFamily.Video,
            ["torn clip", "motion", "packet loss", "video codec", "pixel bleeding"], static (CodedVideo state) => state.Damage.CorrectionsLight) with { Preset = nameof(CodedVideo.Datamosh), State = CodedVideo.Datamosh },
        Registered("glitch", EffectStage.Display, EffectFamily.Video,
            ["rgb split", "tear", "corrupt"], static (Glitch state) => state.Blocks.Density.Value),
        Registered<PlayedVideo>("video-playback", EffectStage.Display, EffectFamily.Video,
            ["vhs", "tape", "analog video", "ntsc", "pal", "secam", "tracking", "static", "antenna", "crt", "scanlines", "phosphor", "tv", "retro", "monitor", "terminal",
                "lcd", "oled", "led wall", "e-ink", "dot matrix", "handheld", "segment digits", "subpixels", "filmed screen"]) with {
            Preset = "Video Playback",
            Main = Effect.Setting(Property.Of(static (DisplayView view) => view.Zoom).Under<PlayedVideo>(
                static video => video.View || video.Display.Map(DisplayView.Straight.For), static (video, view) => video with { View = view })),
        },
        Registered("gradient-fill", EffectStage.Display, EffectFamily.Patterns,
            ["gradient", "ramp", "wash", "backdrop"], static (GradientFill state) => state.Width) with { Exposure = 0f },
        Registered<CornerGradient>("corner-gradient", EffectStage.Display, EffectFamily.Patterns, ["4-color", "mesh gradient", "corners"]) with { Exposure = 0f },
        Registered("color-field", EffectStage.Display, EffectFamily.Patterns,
            ["wash", "color points", "gradient"], static (ColorField state) => state.Falloff) with { Exposure = 0f },
        Registered("stripes", EffectStage.Display, EffectFamily.Patterns,
            ["bars", "chevron", "herringbone", "lines"], static (Stripes state) => state.Wavelength) with { Exposure = 0f },
        Registered("grid", EffectStage.Display, EffectFamily.Patterns,
            ["checkerboard", "bricks", "tile", "lattice"], static (Grid state) => state.Cell) with { Exposure = 0f },
        Registered("shapes", EffectStage.Display, EffectFamily.Patterns,
            ["circle", "box", "polygon", "mask", "stamp"], static (Shapes state) => state.First.Width) with { Exposure = 0f },
        Registered("flakes", EffectStage.Display, EffectFamily.Patterns,
            ["petals", "leaves", "confetti", "glitter"], static (Flakes state) => state.Elements.Density.Value) with { Exposure = 0f },
        Registered<Letterbox>("letterbox", EffectStage.Display, EffectFamily.Patterns, ["cinema", "bars", "crop", "aspect", "matte"]) with { Exposure = 0f },
        Registered("deband", EffectStage.Display, EffectFamily.Detail,
            ["banding", "gradient", "sky", "quantization"], static (Deband state) => state.Threshold) with { Fine = true },
        Registered("edge-antialias", EffectStage.Display, EffectFamily.Detail,
            ["jaggies", "aliasing", "smoothing"], static (EdgeAntialias state) => state.Threshold) with { Fine = true },
        Registered("hatching", EffectStage.Display, EffectFamily.Print,
            ["pen", "engraving", "etch", "banknote", "crosshatch", "woodcut", "scraperboard"], static (HatchedDrawing state) => state.Spacing) with { Fine = true },
        Registered("surface-print", EffectStage.Display, EffectFamily.Print,
            ["hatching", "crosshatch", "stipple", "dots", "pencil"], static (SurfacePrint state) => state.Spacing) with { Fine = true },
        Registered("isolines", EffectStage.Display, EffectFamily.Print,
            ["topography", "elevation bands", "contour lines", "level lines"], static (Isolines state) => state.Interval),
        Registered("color-match", EffectStage.Display, EffectFamily.Grading,
            ["reference photo", "match palette", "color transfer", "colour match"], static (ColorMatch state) => state.Strength),
        Registered("output-dither", EffectStage.Display, EffectFamily.Formation,
            ["dither", "banding", "blue noise", "8-bit"], static (OutputDither state) => state.Amount) with { Initial = true, Fine = true }).ThrowIfFail();

    [MethodShape]
    public static Fin<EffectCatalog> Validated(params Seq<EffectKind> kinds)
        => from named in Fault.Unless(kinds.ForAll(static kind => kind.Key.Length > 0), ImagingReason.Missing, nameof(EffectKind.Key))
           from unique in toSeq(kinds.CountBy(static kind => kind.Key, StringComparer.Ordinal)).Find(static held => held.Value > 1)
               .Traverse(static repeated => Fin.Fail<Unit>(Fault.Of(ImagingReason.Repeated, repeated.Key))).As()
           from initial in EffectChain.Validated(kinds.Filter(static kind => kind.Initial).Map(static kind => kind.First))
           select new EffectCatalog(kinds, initial);

    public Fin<EffectCatalog> With(params Seq<EffectKind> kinds) => Validated(Kinds + kinds);

    public Fin<EffectChain> Chain(params Seq<IEffect> effects)
        => effects.Map(static (effect, index) => (Effect: effect, Id: new Guid(index + 1, 0, 0, new byte[8])))
            .Traverse(row => row.Effect.Placed(this, row.Id).ToFin(Fault.Of(ImagingReason.Missing, row.Effect.GetType()))).As()
            .Bind(static placed => EffectChain.Validated(placed));

    public Option<EffectKind> Find(string key) => _byKey.TryGetValue(key, out EffectKind? kind) ? Some(kind) : None;

    internal Option<EffectKind<T>> Find<T>() where T : class, IEffect<T>
        => _firstByType.TryGetValue(typeof(T), out EffectKind? kind) && kind is EffectKind<T> typed ? Some(typed) : None;

    private static Property<Effect> Dusted<T>(Expression<Func<CoverageSource.Dust, T>> setting) where T : notnull
        => Effect.Setting(Property.Of(setting).Under<Healing>(
            static healing => healing.Holes.Layers.Choose(static layer => layer.Source is CoverageSource.Dust dust ? Some(dust) : None).Head,
            static (healing, dust) => healing with { Holes = healing.Holes.Edited(dust, layer => layer.Map(held => held with { Source = dust })) }));

    private static Property<Effect> Graded<T>(Expression<Func<GradingPrimary.Linear, T>> setting) where T : notnull
        => Effect.Setting(Property.Of(setting).Under<GradingPrimary>(static grade => grade is GradingPrimary.Linear light ? Some(light) : None, static (_, light) => light));

    private static Property<Effect> Lens<T>(Expression<Func<Deblurring.Focus, T>> setting) where T : notnull
        => Effect.Setting(Property.Of(setting).Under<Deblurring>(static held => held is Deblurring.Focus focus ? Some(focus) : None, static (_, focus) => focus));

    private static Property<Effect> Shaken<T>(Expression<Func<Deblurring.Shake, T>> setting) where T : notnull
        => Effect.Setting(Property.Of(setting).Under<Deblurring>(static held => held is Deblurring.Shake shake ? Some(shake) : None, static (_, shake) => shake));

    private static Seq<Property<Effect>> Spreading
        => [Effect.Setting(static (GlareScene state) => state.Strength), Effect.Setting(static (GlareScene state) => state.Size), Effect.Setting(static (GlareScene state) => state.Glare.Threshold)];

    private static EffectKind<T> Registered<T>(string key, EffectStage stage, EffectFamily family, Seq<string> synonyms)
        where T : class, IEffect<T>
        => EffectKind.Of<T>(key, stage, family) with { Synonyms = synonyms };

    private static EffectKind<T> Registered<T, TValue>(string key, EffectStage stage, EffectFamily family, Seq<string> synonyms, Expression<Func<T, TValue>> main)
        where T : class, IEffect<T> where TValue : notnull
        => Registered<T>(key, stage, family, synonyms) with { Main = Effect.Setting(main) };
}
