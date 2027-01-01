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
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Volumes;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EffectCatalog {
    public static EffectCatalog Standard { get; } = Validated(
        Registered(EffectFamily.Video, ["speed", "slow motion", "optical flow", "interpolation", "reverse"], static (Retiming state) => state.Speed),
        Registered(EffectFamily.Video, ["flicker removal", "exposure", "timelapse"], static (Deflicker state) => state.Amount),
        Registered<Denoise>(EffectFamily.Detail, ["clean", "smooth", "fireflies", "oidn"]) with { Mixes = false },
        Registered(EffectFamily.Atmosphere,
            ["stars", "night sky", "nebula", "cosmos"], static (Starfield state) => state.StarExposure) with { Exposure = 0f, Where = Coverage.Sky },
        Registered(EffectFamily.Atmosphere,
            ["haze", "mist", "atmosphere", "aerial"], static (Fog state) => state.Amount) with { Exposure = 0f },
        Registered(EffectFamily.Atmosphere,
            ["sun", "clouds", "horizon", "daylight", "aerial perspective"], static (Sky state) => state.White),
        Registered<VolumeScene>(EffectFamily.Atmosphere, ["fog", "smoke", "fire", "steam", "shafts", "god rays"], key: "volumes") with { Exposure = 0f },
        Registered(EffectFamily.Atmosphere,
            ["flames", "campfire", "candle", "torch", "embers", "sparks", "gas"], static (FlatFire state) => state.Side, key: "fire") with { Exposure = 0f },
        Registered(EffectFamily.Atmosphere,
            ["clouds", "smoke", "perlin", "voronoi"], static (NoiseTexture state) => state.Warp) with { Exposure = 0f },
        Registered(EffectFamily.Atmosphere,
            ["motes", "dust", "bokeh", "floating lights"], static (ParticleField state) => state.Elements.Density.Value) with { Exposure = 0f },
        Registered<Weather>(EffectFamily.Atmosphere, ["rain", "snow", "sleet", "storm", "blizzard"]) with { Exposure = 0f },
        Registered<GroundWeather>(EffectFamily.Atmosphere, ["wet street", "puddles", "snow", "ice", "thaw", "flood"]) with { Exposure = 0f },
        Registered<Sea>(EffectFamily.Atmosphere, ["ocean", "water", "lake", "harbor", "waves", "foam"]) with { Exposure = 0f },
        Registered(EffectFamily.Atmosphere,
            ["caustics", "pool", "underwater", "water light", "seabed"], static (LightNet state) => state.Gain) with { Exposure = 0f },
        Registered<WetPane>(EffectFamily.Optics, ["raindrops", "window", "fogged glass", "wiper", "condensation"]) with { Exposure = 0f },
        Registered<Lightning>(EffectFamily.Atmosphere, ["bolt", "storm", "arc", "electric"]) with { Exposure = 0f },
        Registered<FlareScene>(EffectFamily.Optics, ["flare", "anamorphic", "starburst", "double gauss"], key: "lens-flare") with {
            Exposure = 0f,
            Preset = "Lens Flare",
            Controls = [
                Effect.Setting(static (FlareScene state) => state.Lamps), Effect.Setting(static (FlareScene state) => state.Size),
                Effect.Setting(static (FlareScene state) => state.Glass), Effect.Setting(static (FlareScene state) => state.Flare.Lens.Focus.FNumber),
            ],
        },
        Registered<FlareScene>(EffectFamily.Optics, ["god rays", "sunbeams", "crepuscular"], key: "light-rays") with {
            Exposure = 0f,
            Preset = "Light Rays",
            State = FlareScene.Beams,
            Controls = [
                Effect.Setting(static (FlareScene state) => state.Lamps), Effect.Setting(static (FlareScene state) => state.Shafts.Reach), Effect.Setting(static (FlareScene state) => state.Threshold),
            ],
        },
        Registered(EffectFamily.Grading,
            ["exposure", "brightness", "light", "ev"], static (SceneExposure state) => state.Stops),
        Registered(EffectFamily.Grading,
            ["warmth", "temperature", "kelvin", "tint"], static (WhiteBalance state) => state.White.Cct),
        Registered(EffectFamily.Optics,
            ["blur", "depth of field", "dof", "bokeh"], static (Defocus state) => state.Radius.Value),
        Registered(EffectFamily.Optics,
            ["distortion", "barrel", "chromatic"], static (LensProfile state) => state.Dispersion),
        Registered(EffectFamily.Optics,
            ["color fringe", "purple fringe", "ca"], static (AxialAberration state) => state.Radius.Value),
        Registered(EffectFamily.Optics,
            ["neon", "light spill", "bounce light", "radiosity", "global illumination"], static (IndirectLight state) => state.Reach) with { Exposure = 0f },
        Registered<GlareScene>(EffectFamily.Optics, ["glow", "glare", "soft light", "diffusion", "wet lens"], key: "bloom") with { Preset = nameof(GlareScene.Bloom), Controls = Spreading },
        Registered<GlareScene>(EffectFamily.Optics, ["glare", "scatter", "wash", "haze", "eye"], key: "veiling-glare") with { Preset = "Veiling Glare", State = GlareScene.Veil, Controls = Spreading },
        Registered<GlareScene>(EffectFamily.Optics, ["starburst", "diffraction", "sunstar"], key: "star-glare") with {
            Preset = "Star Glare",
            State = GlareScene.Starburst,
            Controls = [
                Effect.Setting(Property.Of(static (Diffraction star) => star.Radius).Under<GlareScene>(static glare => glare.Star, static (glare, star) => glare with { Star = star })),
                Effect.Setting(static (GlareScene state) => state.Glare.Highlights), Effect.Setting(static (GlareScene state) => state.Glare.Threshold),
            ],
        },
        Registered<FlareScene>(EffectFamily.Optics, ["lens ghosts", "reflections", "flare"], key: "ghosts") with {
            Exposure = 0f,
            Preset = "Ghosts",
            State = FlareScene.Images,
            Controls = [Effect.Setting(static (FlareScene state) => state.Ghosts.Count), Effect.Setting(static (FlareScene state) => state.Threshold)],
        },
        Registered<Vignette>(EffectFamily.Optics, ["dark corners", "edge falloff", "frame"]),
        Registered<GlareScene>(EffectFamily.Optics, ["film glow", "red fringe", "cinestill"], key: "halation") with {
            Preset = nameof(GlareScene.Halation),
            State = GlareScene.Halation,
            Controls = Spreading,
        },
        Registered(EffectFamily.Warping,
            ["fisheye", "panini", "projection", "360"], static (Panorama state) => state.Heading),
        Registered(EffectFamily.Warping,
            ["swirl", "vortex", "spiral", "twist", "zoom"], static (RadialWarp state) => state.Turn, key: "twirl") with { Preset = "Twirl" },
        Registered(EffectFamily.Warping,
            ["pinch", "bloat", "magnify", "swell", "spherize"], static (RadialWarp state) => state.Swell, key: "bulge") with { Preset = nameof(RadialWarp.Bulge), State = RadialWarp.Bulge },
        Registered(EffectFamily.Warping,
            ["ripple", "waves", "water", "wobble", "zigzag", "pond"], static (WaveWarp state) => state.MaxAmplitude),
        Registered<RippleWarp>(EffectFamily.Warping, ["raindrop", "touch", "still water", "rings", "shock wave"], key: "ripples"),
        Registered<PoleWarp>(EffectFamily.Warping, ["attract", "repel", "magnet", "whirlpool", "vortex", "black hole", "gravity"], key: "poles"),
        Registered<LatticeWarp>(EffectFamily.Warping, ["mesh warp", "grid warp", "cage", "bend", "free transform", "puppet"], key: "lattice"),
        Registered(EffectFamily.Warping,
            ["heat haze", "shimmer", "distort", "wavy"], static (Turbulence state) => state.Noise.DriftY),
        Registered<Liquify>(EffectFamily.Warping, ["push", "smudge", "forward warp", "brush"]),
        Registered(EffectFamily.Warping,
            ["scroll", "roll", "curled paper"], static (EdgeCurl state) => state.Curl),
        Registered<MapDisplacement>(EffectFamily.Warping, ["displace", "stmap", "uv map", "refract", "motion", "optical flow"]),
        Registered(EffectFamily.Warping, ["color separation", "chromatic", "focus", "motion trail"], static (ColorOffset state) => state.Limit),
        Registered<PoseHold>(EffectFamily.Warping, ["pose", "hold", "on twos", "object", "camera"]) with { Exposure = 0f },
        Registered(EffectFamily.Warping, ["slit scan", "time", "strips", "streak"], static (SlitScan state) => state.Speed),
        Registered(EffectFamily.Warping, ["copies", "trails", "feedback", "delay"], static (Echo state) => state.Decay),
        Registered(EffectFamily.Warping,
            ["fluted", "reeded", "frosted", "pressed", "blocks", "refraction", "window"], static (Glass state) => state.Distance),
        Registered(EffectFamily.Warping, ["mirror", "symmetry", "prism"], static (RadialWarp state) => state.Mirrors, key: "kaleidoscope") with {
            Preset = nameof(RadialWarp.Kaleidoscope),
            State = RadialWarp.Kaleidoscope,
        },
        Registered(EffectFamily.Warping, ["little planet", "polar", "wrap", "tunnel"], static (RadialWarp state) => state.Unrolling, key: "polar-coordinates") with {
            Preset = nameof(RadialWarp.PolarCoordinates),
            State = RadialWarp.PolarCoordinates,
        },
        Registered(EffectFamily.Warping, ["picture in picture", "recursive", "infinite zoom", "escher", "spiral"], static (RadialWarp state) => state.Repeat, key: "droste") with {
            Preset = nameof(RadialWarp.Droste),
            State = RadialWarp.Droste,
        },
        Registered(EffectFamily.Warping,
            ["scale", "rotate", "pan", "skew", "crop", "handheld", "jitter", "tremor"], static (AffineTransform state) => state.Zoom),
        Registered<CornerPin>(EffectFamily.Warping, ["perspective", "keystone", "quad", "tilt", "mural", "anamorphosis"]),
        Registered(EffectFamily.Grading, ["replace color", "anchors", "oklab", "palette"], static (ColorMoves state) => state.Share),
        Registered(EffectFamily.Grading, ["fit primaries", "constant hue", "chroma compression"], static (GamutMapping state) => state.Onset),
        Registered<ChannelMixer>(EffectFamily.Grading, ["rgb mixer", "monochrome", "black and white"]),
        Registered(EffectFamily.Grading,
            ["lift gamma gain", "shadows", "grade"], static (ColorWheels state) => state.Global.Master),
        Registered(EffectFamily.Grading,
            ["cdl", "asc cdl", "slope offset power"], static (ColorDecisionList state) => state.Correction.Saturation),
        Registered<GradingPrimary>(EffectFamily.Grading,
            ["contrast", "punch", "saturation", "vibrance", "levels", "black point", "white point", "clipping"],
            Controls<GradingPrimary, GradingPrimary.Linear, float>(static light => light.Contrast.Master, static light => light.Pivot, static light => light.Saturation,
                static light => light.Vibrance, static light => light.Offset.Master, static light => light.Lift.Master), key: "primary-grade")
            with { Preset = "Contrast and Saturation", State = new GradingPrimary.Linear() },
        Registered(EffectFamily.Grading,
            ["lift gamma gain", "offset", "printer points", "opencolorio", "primaries"], static (GradingPrimary state) => state.Saturation) with { Preset = "Lift, Gamma and Gain" },
        Registered(EffectFamily.Grading,
            ["highlights", "shadows", "blacks", "whites"], static (ToneZones state) => state.Contrast),
        Registered(EffectFamily.Grading, ["night vision", "moonlight", "scotopic", "purkinje"], static (NightSight state) => state.Share),
        Registered(EffectFamily.Grading,
            ["rgb curve", "s-curve", "tone curve"], static (ColorCurves state) => state.PreserveHue, key: "point-curve-grade") with {
            Preset = "Curves",
            Controls = [
                Effect.Setting(static (ColorCurves state) => state.Master), Effect.Setting(static (ColorCurves state) => state.Red),
                Effect.Setting(static (ColorCurves state) => state.Green), Effect.Setting(static (ColorCurves state) => state.Blue),
            ],
        },
        Registered<ColorCurves>(EffectFamily.Grading, ["hsl", "hue vs sat", "color curves"], key: "hue-curve-grade") with { Preset = "Hue Curves" },
        Registered(EffectFamily.Grading,
            ["qualifier", "key color", "recolor"], static (SelectiveColor state) => state.Saturation),
        Registered<SelectiveColor>(EffectFamily.Grading, ["color splash", "spot color", "isolate hue"], key: "hue-isolation") with {
            Preset = nameof(SelectiveColor.HueIsolation),
            State = SelectiveColor.HueIsolation,
        },
        Registered<GradientMapping>(EffectFamily.Grading, ["duotone", "false color", "split tone"]),
        Registered<ReferenceGamutCompression>(EffectFamily.Grading, ["gamut", "aces", "out of gamut"]),
        Registered<ColorLut>(EffectFamily.Grading, ["lut", "cube", "3dl", "film look"]),
        Registered(EffectFamily.Detail,
            ["crisp", "unsharp", "focus", "detail"], static (Sharpen state) => state.Sharpness) with { Fine = true },
        Registered(EffectFamily.Film,
            ["grain", "35mm", "analog", "film"], static (FilmGrain state) => state.Intensity) with { Fine = true },
        Registered(EffectFamily.Film,
            ["negative", "print", "halation", "stock", "push", "scan", "dodge", "burn in"], static (FilmPhotograph state) => state.Process.Camera.Stops),
        Registered(EffectFamily.Optics,
            ["iso", "noise", "low light", "photon", "infrared", "night vision", "thermal", "digicam"], static (SensorCapture state) => state.Exposure.Sensitivity, key: "sensor-noise") with {
            Fine = true,
            Preset = "Camera Sensor",
        },
        Registered(EffectFamily.Detail,
            ["clarity", "texture", "structure", "shadows", "highlights", "local contrast", "detail bands"], static (LocalTone state) => state.Clarity),
        Registered(EffectFamily.Detail, ["clahe", "histogram", "adaptive contrast"], static (Equalize state) => state.Amount),
        Registered(EffectFamily.Detail, ["denoise", "grain", "iso", "chroma noise", "night", "high iso"], static (NoiseRemoval state) => state.Luminance) with {
            Fine = true,
            Controls = [Effect.Setting(static (NoiseRemoval state) => state.Luminance), Effect.Setting(static (NoiseRemoval state) => state.Chroma)],
        },
        Registered<Healing>(EffectFamily.Detail,
            ["dust", "scratches", "spots", "hair", "restore", "remove object", "retouch", "clone stamp", "content-aware fill", "spot healing", "inpaint", "wire removal"],
            [Dusted(static dust => dust.Threshold), Dusted(static dust => dust.Radius), Effect.Setting(static (Healing state) => state.Holes)]) with { Fine = true },
        Registered<Deblurring>(EffectFamily.Detail, ["deconvolution", "refocus", "shake", "camera shake", "out of focus", "sharpen"], [
            .. Controls<Deblurring, Deblurring.Focus, ShortSideLength>(static focus => focus.Radius),
            .. Controls<Deblurring, Deblurring.Shake, ShortSideLength>(static shake => shake.Length),
            .. Controls<Deblurring, Deblurring.Shake, Angle>(static shake => shake.Direction),
            Effect.Setting(static (Deblurring state) => state.Overshoot),
        ]) with { Fine = true },
        Registered(EffectFamily.Detail, ["chroma key", "green screen", "blue screen", "spill"], static (ScreenKey state) => state.Balance),
        Registered(EffectFamily.Detail, ["luma key", "threshold", "edge matte"], static (BrightnessKey state) => state.Threshold),
        Registered<Cutout>(EffectFamily.Detail, ["hair", "matte", "replace background", "replace sky", "decontaminate", "spill", "edge color", "backdrop", "relight subject"]) with { Exposure = 0f },
        Registered(EffectFamily.Detail, ["purple fringe", "chromatic aberration"], static (Defringe state) => state.Amount) with { Fine = true },
        Registered(EffectFamily.Grading, ["cmyk", "ink", "hue families", "whites", "blacks"], static (InkAdjustment state) => state.Amount),
        Registered(EffectFamily.Grading, ["black and white", "red filter", "panchromatic"], static (Monochrome state) => state.Amount),
        Registered(EffectFamily.Grading, ["color blind", "protanopia", "deuteranopia", "tritanopia", "daltonize"], static (ColorVision state) => state.Severity),
        Registered<GuidedFilter>(EffectFamily.Detail, ["edge preserving", "smooth"]),
        Registered(EffectFamily.Atmosphere, ["haze", "mist", "atmosphere"], static (Dehaze state) => state.Strength),
        Registered<DepthRelight>(EffectFamily.Grading, ["relight", "fill light", "rim light", "bounced light", "depth", "normal"]) with {
            Main = Effect.Setting(Property.Of(static (RelightLamp lamp) => lamp.Intensity).Under<DepthRelight>(
                static relight => relight.Lamps.Head, static (relight, lamp) => relight with { Lamps = lamp.Cons(relight.Lamps.Tail).Strict() })),
        },
        Registered(EffectFamily.Optics,
            ["shutter", "motion blur", "walkthrough", "camera movement"], static (CameraMotionBlur state) => state.Shutter.Seconds),
        Registered<PathBlur>(EffectFamily.Optics, ["motion blur", "spin blur", "zoom blur", "radial blur", "directional blur", "speed", "wheel"]),
        Registered(EffectFamily.Patterns,
            ["ambient", "ao", "contact", "clay"], static (AmbientOcclusion state) => state.Strength),
        Registered(EffectFamily.Patterns, ["sunlight", "shade", "daylight"], static (SunShadow state) => state.Strength),
        Registered(EffectFamily.Optics,
            ["mirror", "polished floor", "wet floor", "puddle", "water"], static (SurfaceReflection state) => state.Reflectance) with { Exposure = 0f },
        Registered(EffectFamily.Detail,
            ["cavity", "ridges", "creases", "eye-dome lighting", "point cloud", "scan"], static (SurfaceRelief state) => state.Valley),
        Registered(EffectFamily.Patterns,
            ["clay", "matcap", "gooch", "depth map", "study model"], static (SurfaceTones state) => state.Kept) with { Exposure = 0f },
        Registered<GainMap>(EffectFamily.Formation, ["HDR", "headroom", "ISO 21496"]),
        Registered<ImageFormation>(EffectFamily.Formation,
            ["tone map", "agx", "aces", "filmic"], stage: EffectStage.Formation) with { Mixes = false, Initial = true },
        Registered<ColorLut>(EffectFamily.Grading, ["display lut", "cube", "print lut"], key: "display-lut", stage: EffectStage.Display),
        Registered<GradientMapping>(EffectFamily.Print,
            ["paper", "inking", "cyanotype", "duotone", "luminance ramp"], key: "print-toning", stage: EffectStage.Display) with { Preset = "Print Toning" },
        Registered(EffectFamily.Print, ["pixelate", "pixels", "stained glass"], static (Mosaic state) => state.Size, stage: EffectStage.Display),
        Registered(EffectFamily.Print, ["bands", "quantize", "screenprint"], static (Posterize state) => state.Levels, stage: EffectStage.Display),
        Registered(EffectFamily.Print,
            ["indexed", "gif", "retro", "quantize", "gameboy", "cga", "recolor", "palette"], static (PaletteReduction state) => state.DitherStrength, stage: EffectStage.Display),
        Registered(EffectFamily.Print, ["newspaper", "cmyk", "dots", "risograph"], static (Halftone state) => state.Size, stage: EffectStage.Display),
        Registered<InkPrint>(EffectFamily.Print,
            ["newsprint", "offset", "risograph", "letterpress", "linocut", "engraving", "photocopy", "scan", "torn", "crumpled", "poster"], stage: EffectStage.Display),
        Registered(EffectFamily.Print, ["ascii", "text art", "typewriter", "matrix"], static (GlyphPage state) => state.Size, key: "glyph-cells", stage: EffectStage.Display),
        Registered(EffectFamily.Video, ["luminance", "saturation", "color difference", "planes", "ypbpr"], static (LumaChroma state) => state.Chroma, stage: EffectStage.Display),
        Registered(EffectFamily.Video, ["smear", "streak", "glitch sort", "melt"], static (PixelSort state) => state.High, stage: EffectStage.Display),
        Registered(EffectFamily.Detail, ["kuwahara", "flat patches", "brush", "paint"], static (Kuwahara state) => state.Radius, key: "painterly", stage: EffectStage.Display),
        Registered<PaintedSheet>(EffectFamily.Print, ["watercolor", "oil paint", "wash", "brush strokes", "impasto", "canvas"], stage: EffectStage.Display),
        Registered(EffectFamily.Print, ["pointillism", "ink dots", "pen"], static (Stipple state) => state.Dots, stage: EffectStage.Display) with { Fine = true },
        Registered(EffectFamily.Detail, ["coherent lines", "inking", "sketch", "line art"], static (InkLines state) => state.Width, stage: EffectStage.Display),
        Registered<EdgeDetect>(EffectFamily.Detail, ["sketch", "sobel", "ink", "line art"], stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Detail,
            ["wireframe", "toon", "cel", "contour", "pen"], static (GeometryOutline state) => state.Outer.Width.Value, stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Film,
            ["dust", "scratches", "hairs", "vintage", "gate weave", "splice"], static (WornFilm state) => state.Wear.Damage.Marking.Amount, key: "film-damage", stage: EffectStage.Display),
        Registered<WornFilm>(EffectFamily.Film, ["projector", "strobe", "flutter"], key: "film-flicker", stage: EffectStage.Display) with {
            Preset = "Film Flicker",
            State = WornFilm.Flicker,
            Main = Effect.Setting(Property.Of(static (FilmGate gate) => gate.Flicker).Under(Property.Of(static (WornFilm film) => film.Wear.Gate).Inside())),
        },
        Registered<WornFilm>(EffectFamily.Film, ["light leak", "flare", "fogged film", "roll end"], key: "light-leak", stage: EffectStage.Display) with {
            Preset = "Light Leak",
            State = WornFilm.Leaking,
            Main = Effect.Setting(Property.Of(static (LightLeak leak) => leak.Exposure).Under<WornFilm>(
                static film => film.Leaks.Head, static (film, leak) => film with { Leaks = leak.Cons(film.Leaks.Tail).Strict() })),
        },
        Registered(EffectFamily.Film,
            ["burning", "projector", "stuck film", "melt", "blisters", "hole"], static (FilmBurn state) => state.Lamp.Pace, stage: EffectStage.Display),
        Registered(EffectFamily.Video,
            ["jpeg", "compression", "artifacts", "lowres"], static (CodedVideo state) => state.Correction.Quality, key: "codec-damage", stage: EffectStage.Display) with { Fine = true, Preset = nameof(CodecDamage), State = CodedVideo.SavedAgain },
        Registered(EffectFamily.Video,
            ["torn clip", "motion", "packet loss", "video codec", "pixel bleeding"], static (CodedVideo state) => state.Damage.CorrectionsLight, key: "datamosh", stage: EffectStage.Display) with { Preset = nameof(CodedVideo.Datamosh), State = CodedVideo.Datamosh },
        Registered(EffectFamily.Video,
            ["rgb split", "tear", "corrupt"], static (Glitch state) => state.Blocks.Density.Value, stage: EffectStage.Display),
        Registered<PlayedVideo>(EffectFamily.Video,
            ["vhs", "tape", "analog video", "ntsc", "pal", "secam", "tracking", "static", "antenna", "crt", "scanlines", "phosphor", "tv", "retro", "monitor", "terminal",
                "lcd", "oled", "led wall", "e-ink", "dot matrix", "handheld", "segment digits", "subpixels", "filmed screen"], key: "video-playback", stage: EffectStage.Display) with {
            Preset = "Video Playback",
            Main = Effect.Setting(Property.Of(static (DisplayView view) => view.Zoom).Under<PlayedVideo>(
                static video => video.View || video.Display.Map(DisplayView.Straight.For), static (video, view) => video with { View = view })),
        },
        Registered(EffectFamily.Patterns,
            ["gradient", "ramp", "wash", "backdrop"], static (GradientFill state) => state.Width, stage: EffectStage.Display) with { Exposure = 0f },
        Registered<CornerGradient>(EffectFamily.Patterns, ["4-color", "mesh gradient", "corners"], stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Patterns,
            ["wash", "color points", "gradient"], static (ColorField state) => state.Falloff, stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Patterns,
            ["bars", "chevron", "herringbone", "lines"], static (Stripes state) => state.Wavelength, stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Patterns,
            ["checkerboard", "bricks", "tile", "lattice"], static (Grid state) => state.Cell, stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Patterns,
            ["circle", "box", "polygon", "mask", "stamp"], static (Shapes state) => state.First.Width, stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Patterns,
            ["petals", "leaves", "confetti", "glitter"], static (Flakes state) => state.Elements.Density.Value, stage: EffectStage.Display) with { Exposure = 0f },
        Registered<Letterbox>(EffectFamily.Patterns, ["cinema", "bars", "crop", "aspect", "matte"], stage: EffectStage.Display) with { Exposure = 0f },
        Registered(EffectFamily.Detail,
            ["banding", "gradient", "sky", "quantization"], static (Deband state) => state.Threshold, stage: EffectStage.Display) with { Fine = true },
        Registered(EffectFamily.Detail,
            ["jaggies", "aliasing", "smoothing"], static (EdgeAntialias state) => state.Threshold, stage: EffectStage.Display) with { Fine = true },
        Registered(EffectFamily.Print,
            ["pen", "engraving", "etch", "banknote", "crosshatch", "woodcut", "scraperboard"], static (HatchedDrawing state) => state.Spacing, key: "hatching", stage: EffectStage.Display) with { Fine = true },
        Registered(EffectFamily.Print,
            ["hatching", "crosshatch", "stipple", "dots", "pencil"], static (SurfacePrint state) => state.Spacing, stage: EffectStage.Display) with { Fine = true },
        Registered(EffectFamily.Print,
            ["topography", "elevation bands", "contour lines", "level lines"], static (Isolines state) => state.Interval, stage: EffectStage.Display),
        Registered(EffectFamily.Grading,
            ["reference photo", "match palette", "color transfer", "colour match"], static (ColorMatch state) => state.Strength, stage: EffectStage.Display),
        Registered(EffectFamily.Formation,
            ["dither", "banding", "blue noise", "8-bit"], static (OutputDither state) => state.Amount, stage: EffectStage.Display) with { Initial = true, Fine = true }).ThrowIfFail();

    private readonly FrozenDictionary<string, EffectKind> _byKey;
    private readonly FrozenDictionary<Type, EffectKind> _firstByType;
    private readonly Lazy<JsonTypeInfo<EffectChain>> _info;

    public Seq<EffectKind> Kinds { get; }
    public EffectChain Initial { get; }

    private EffectCatalog(Seq<EffectKind> kinds, EffectChain initial) {
        (Kinds, Initial) = (kinds, initial);
        _byKey = kinds.ToFrozenDictionary(static kind => kind.Key, StringComparer.Ordinal);
        _firstByType = kinds.AsEnumerable().DistinctBy(static kind => kind.StateType).ToFrozenDictionary(static kind => kind.StateType);
        _info = new(() => EffectChainJson.TypeInfo(this));
    }

    public JsonTypeInfo<EffectChain> Info => _info.Value;

    private static Seq<Property<Effect>> Spreading
        => [Effect.Setting(static (GlareScene state) => state.Strength), Effect.Setting(static (GlareScene state) => state.Size), Effect.Setting(static (GlareScene state) => state.Glare.Threshold)];

    // --- [CATALOG]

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

    public Option<EffectKind<T>> Find<T>() where T : class, IEffect<T>
        => _firstByType.TryGetValue(typeof(T), out EffectKind? kind) && kind is EffectKind<T> typed ? Some(typed) : None;

    // --- [REGISTRATION]

    private static Property<Effect> Dusted<T>(Expression<Func<CoverageSource.Dust, T>> setting) where T : notnull
        => Effect.Setting(Property.Of(setting).Under<Healing>(
            static healing => healing.Holes.Layers.Choose(static layer => layer.Source is CoverageSource.Dust dust ? Some(dust) : None).Head,
            static (healing, dust) => healing with { Holes = healing.Holes.Edited(dust, layer => layer.Map(held => held with { Source = dust })) }));

    private static Seq<Property<Effect>> Controls<T, TCase, TValue>(params Seq<Expression<Func<TCase, TValue>>> settings)
        where T : class, IEffect<T> where TCase : T where TValue : notnull
        => settings.Map<Property<Effect>>(static setting => Effect.Setting(Property.Of(setting).Under<T>(
            static held => held is TCase choice ? Some(choice) : None, static (_, choice) => choice))).Strict();

    private static EffectKind<T> Registered<T>(
        EffectFamily family, Seq<string> synonyms, Seq<Property<Effect>> controls = default, Option<string> key = default, Option<EffectStage> stage = default)
        where T : class, IEffect<T>
        => EffectKind.Of<T>(key.IfNone(static () => Preset.Key(typeof(T).Name)), stage.IfNone(EffectStage.SceneLight), family, controls.Head) with { Synonyms = synonyms, Controls = controls };

    private static EffectKind<T> Registered<T, TValue>(
        EffectFamily family, Seq<string> synonyms, Expression<Func<T, TValue>> main, Option<string> key = default, Option<EffectStage> stage = default)
        where T : class, IEffect<T> where TValue : notnull
        => Registered<T>(family, synonyms, key: key, stage: stage) with { Main = Effect.Setting(main) };
}
