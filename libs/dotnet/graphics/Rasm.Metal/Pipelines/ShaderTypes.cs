using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Passes;
using Riok.Mapperly.Abstractions;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ShaderFunction {
    EffectBackgroundPoints, EffectBackgroundPointsVaried, EffectFlameDrawn, EffectPopulationLayer, EffectPopulationLayerVaried, EffectStarField, EffectStarFieldVaried, ImagingAcesTable,
    ImagingColorMoves, ImagingColorProgram, ImagingColorProgramDrawn, ImagingDepth, ImagingDifferenceShown,
    ImagingFilmDamage, ImagingFilmGate,
    ImagingGamutCheck, ImagingGamutFit, ImagingLightLeak, ImagingNegativeDesaturation, ImagingNormals, ImagingOpaque, ImagingOverlaid, ImagingPictureGrain,
    ImagingPremultiplied, ImagingPresentConvert, ImagingPresentConvertArray, ImagingPresentCopy, ImagingPresentCopyArray, ImagingPresentFragment, ImagingPresentPlacedVertex,
    ImagingPresentProjectedVertex, ImagingPresentSectionedFragment, ImagingPresentStep, ImagingPresentVertex, ImagingQuantized, ImagingReciprocal, ImagingSelectiveGrade,
    ImagingToneCurveLogarithmic, ImagingToneCurveNeutral, ImagingToneCurveRational, ImagingToneCurveSegmented,
    ImagingToneCurveSigmoid, ImagingTransfer, ImagingUnpremultiplied, PopulationRelax,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.SnakeCase)]
public static partial class ShaderTypes {

    // --- [CODES]

    extension(bool value) {
        public uint Flag => value ? 1u : 0u;
    }

    extension(ColorEncoding encoding) {
        internal shading_color_encoding Stored
            => new() {
                primaries = encoding.Gamut == Gamut.DisplayP3 ? shading_color_primaries.display_p3
                    : encoding.Gamut == Gamut.Rec2020 ? shading_color_primaries.rec2020 : shading_color_primaries.rec709,
                transfer = encoding.Transfer is Transfer.Linear ? shading_color_transfer.linear : shading_color_transfer.srgb,
            };
    }

    extension(Gamut gamut) {
        [Description("What its light is weighed by")] internal imaging_light_weights Weights => new() { rgb = gamut.Luminance };
    }

    internal static shading_blend_mode Code(this BlendingMode item)
        => item.Map(
            normal: shading_blend_mode.normal, multiply: shading_blend_mode.multiply, screen: shading_blend_mode.screen, overlay: shading_blend_mode.overlay,
            darken: shading_blend_mode.darken, lighten: shading_blend_mode.lighten, colorDodge: shading_blend_mode.color_dodge, colorBurn: shading_blend_mode.color_burn,
            hardLight: shading_blend_mode.hard_light, softLight: shading_blend_mode.soft_light, difference: shading_blend_mode.difference, exclusion: shading_blend_mode.exclusion,
            hue: shading_blend_mode.hue, saturation: shading_blend_mode.saturation, color: shading_blend_mode.color, luminosity: shading_blend_mode.luminosity,
            add: shading_blend_mode.add, subtract: shading_blend_mode.subtract, divide: shading_blend_mode.divide, linearLight: shading_blend_mode.linear_light,
            dissolve: shading_blend_mode.dissolve, linearBurn: shading_blend_mode.linear_burn, darkerColor: shading_blend_mode.darker_color, lighterColor: shading_blend_mode.lighter_color,
            vividLight: shading_blend_mode.vivid_light, pinLight: shading_blend_mode.pin_light, hardMix: shading_blend_mode.hard_mix);

    internal static shading_blend_settings Parameters(this BlendingSpace space, BlendingMode mode)
        => space switch {
            BlendingSpace.SceneLinear scene => new shading_blend_settings { space = shading_blend_space.scene_linear, grey = scene.Grey },
            BlendingSpace.Logarithmic log => new shading_blend_settings { space = shading_blend_space.logarithmic, grey = log.Grey, latitude = log.Latitude },
            BlendingSpace.Display => new shading_blend_settings { space = shading_blend_space.display },
            BlendingSpace.Signal => new shading_blend_settings { space = shading_blend_space.signal },
        } with { mode = mode.Code(), white = space.White, luminance = space.Working.Luminance };

    internal static imaging_channel_source Code(this ChannelSource item) => (imaging_channel_source)item.Key;

    internal static imaging_hue_curve_kind Code(this HueCurveKind item)
        => item.Map(hueHue: imaging_hue_curve_kind.hue_vs_hue, hueSat: imaging_hue_curve_kind.hue_vs_saturation, hueLum: imaging_hue_curve_kind.hue_vs_luma,
            lumSat: imaging_hue_curve_kind.luma_vs_saturation, satSat: imaging_hue_curve_kind.saturation_vs_saturation, lumLum: imaging_hue_curve_kind.luma_vs_luma,
            satLum: imaging_hue_curve_kind.saturation_vs_luma, hueFx: imaging_hue_curve_kind.hue_effects);

    internal static shading_color_alpha Code(this PixelContent content)
        => content switch {
            PixelContent.Colors colors => colors.Alpha.Map(straight: shading_color_alpha.straight, associated: shading_color_alpha.premultiplied, opaque: shading_color_alpha.opaque),
            PixelContent.Values => shading_color_alpha.opaque,
        };

    // --- [RECORDS]

    public static imaging_iris Parameters(this Iris iris) => iris.Parameters(iris.Circumradius);

    public static imaging_lens_pupil Parameters(this LensPupil pupil) => pupil.Parameters(pupil.Iris.Circumradius);

    public static imaging_lens_glass Parameters(this LensGlass glass) => glass.Parameters(new HashSeed(glass.Seed, 0u, 0u).Parameters());

    public static imaging_diffraction Parameters(this Diffraction star, PixelExtent frame, Gamut working) {
        imaging_diffraction stated = star.Parameters(star.Iris.Circumradius, new HashSeed(star.Glass.Seed, 0u, 0u).Parameters(), frame.ShortSide, working);
        return star.Lens.Map(lens => StarTypes.imaging_diffraction_through(
            stated, lens.Parameters(default(shading_camera_lens), lens.Pupil.Iris.Circumradius, new HashSeed(lens.Glass.Seed, 0u, 0u).Parameters()), (float)frame.Height / frame.ShortSide)).IfNone(stated);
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

    public static shading_camera_lens Parameters(this LensProjection lens)
        => (lens, new shading_camera_lens { width = (uint)lens.Extent.Width, height = (uint)lens.Extent.Height }) switch {
            (LensProjection.Rectilinear shape, var header) => Windowed(header with { kind = shading_camera_projection.rectilinear }, shape.Window, shape.Distortion),
            (LensProjection.Fitted shape, _) => ShadingTypes.shading_camera_straightened(shape.Distorted.Parameters(), shape.Alpha),
            (LensProjection.Orthographic shape, var header) => Windowed(header with { kind = shading_camera_projection.orthographic }, shape.Window, None),
            (LensProjection.Equirectangular, var header) => header with { kind = shading_camera_projection.equirectangular, size = new Vector2(float.Tau, float.Pi) },
            (LensProjection.Cylindrical shape, var header) => Windowed(header with { kind = shading_camera_projection.cylindrical }, shape.Window, None),
            (LensProjection.Equidistant shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.fisheye, sweep = (float)shape.Sweep.Radians }, (float)shape.Sweep.Radians, shape.Extent.ShortSide),
            (LensProjection.Equisolid shape, var header) => header with {
                kind = shading_camera_projection.fisheye,
                factor = -0.5f,
                sweep = (float)shape.Sweep.Radians,
                size = new Vector2(1f, (float)shape.Extent.Height / shape.Extent.Width) / (float)shape.FocalRatio,
            },
            (LensProjection.Stereographic shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.fisheye, factor = 0.5f }, (float)shape.Sweep.Radians, shape.Extent.Width),
            (LensProjection.Panini shape, var header) => ShadingTypes.shading_camera_spanning(
                header with { kind = shading_camera_projection.panini, panini = new Vector2(shape.Distance, shape.Compression) }, (float)shape.Field.Radians, shape.Extent.Width),
        };

    public static shading_camera_pose Parameters(this Camera camera) => new() { view_to_world = camera.ViewToWorld, lens = camera.Lens.Parameters() };

    internal static shading_camera_depth Metered { get; } = new() { scale = 1f, empty = float.PositiveInfinity };

    public static shading_camera_view Metric(this Camera camera) => new() { camera = camera.Parameters(), depth = Metered };

    private static shading_camera_lens Windowed(shading_camera_lens parameters, ViewWindow window, Option<LensDistortion> distortion)
        => parameters with {
            center = window.Center,
            size = window.Size,
            distortion = distortion.Map(static lens => ShadingTypes.shading_camera_folding(lens.Parameters())).IfNone(new shading_camera_distortion()),
        };

    // --- [MAPPINGS]

    [MapEnum(EnumMappingStrategy.ByValueCheckDefined)]
    internal static partial shading_blend_operator Code(this AlphaComposition value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial imaging_lut_interpolation Code(this LutInterpolation value);

    [MapEnum(EnumMappingStrategy.ByName, IgnoreCase = true)]
    internal static partial viewport_tone Code(this SurfaceTone value);

    public static partial shading_random_seed Parameters(this HashSeed source);

    private static shading_camera_distortion Parameters(this LensDistortion lens)
        => new() { k1 = (float)lens.K1, k2 = (float)lens.K2, p1 = (float)lens.P1, p2 = (float)lens.P2, k3 = (float)lens.K3 };

    internal static partial imaging_affine Parameters(this ColorTransform.Affine source);

    internal static imaging_range Parameters(this ColorTransform.Range range) {
        (float input, float output) = (range.Minimum || range.Maximum).IfNone(default((float, float)));
        float gain = (from bottom in range.Minimum
                      from top in range.Maximum
                      select top.In == bottom.In ? 0f : (top.Out - bottom.Out) / (top.In - bottom.In)).IfNone(1f);
        float low = range.Minimum.Map(static bound => bound.Out).IfNone(float.NegativeInfinity);
        float high = range.Maximum.Map(static bound => bound.Out).IfNone(float.PositiveInfinity);
        return new imaging_range {
            gain = gain, offset = output - input * gain, low = range.Clamps ? float.MinNumber(low, high) : float.NegativeInfinity,
            high = range.Clamps ? float.MaxNumber(low, high) : float.PositiveInfinity,
        };
    }

    internal static partial imaging_primary Parameters(this ColorTransform.Primary source, Vector3 luminance);

    internal static partial imaging_tone_curve_segmented Parameters(this ToneCurveShape.Segmented source, imaging_tone_curve tone_curve);

    internal static partial imaging_haze Parameters(this HazeRemoval source, Vector3 air);

    internal static partial imaging_tone_equalization Parameters(this ToneEqualization source, float darkest, float range);

    internal static partial imaging_adaptive_sharpen Parameters(this ImageFilter.AdaptiveSharpen source, imaging_light_weights light);

    internal static partial imaging_defect_search Parameters(this ImageFilter.Defects source, imaging_light_weights light);

    [MapProperty(nameof(ImageFilter.FringeRemoval.HueWidth), nameof(imaging_fringe_removal.width))]
    internal static partial imaging_fringe_removal Parameters(this ImageFilter.FringeRemoval source, imaging_light_weights light);

    internal static shading_random_distribution Parameters(this Distribution source, Func<Picture, shading_texture_table> bind)
        => source switch {
            Distribution.Fixed => new shading_random_distribution { law = shading_random_law.@fixed },
            Distribution.Uniform => new shading_random_distribution { law = shading_random_law.uniform },
            Distribution.Normal(var mean, var deviation) => new shading_random_distribution { law = shading_random_law.normal, location = mean, spread = deviation },
            Distribution.LogNormal(var median, var width) => new shading_random_distribution { law = shading_random_law.log_normal, location = median, spread = width },
            Distribution.Power { Exponent: var exponent } => new shading_random_distribution { law = shading_random_law.power, spread = exponent },
            Distribution.Gamma(var shape, var scale) => new shading_random_distribution { law = shading_random_law.gamma, location = scale, spread = shape },
            Distribution.Poisson { Mean: var mean } => new shading_random_distribution { law = shading_random_law.poisson, location = mean },
            Distribution.MarshallPalmer(var rainfall, var unit) => new shading_random_distribution { law = shading_random_law.marshall_palmer, location = rainfall, spread = unit },
            Distribution.Tabulated { Shares: var rows } => new shading_random_distribution {
                law = shading_random_law.tabulated, table = bind(Picture.Table([.. rows.Map(static row => new Vector4(row, 0f, 0f))]).ThrowIfFail()),
            },
        } with { least = source.Least, most = (float)source.End };

    private static partial shading_scatter_attitude Parameters(this Attitude source);

    internal static shading_scatter_settings Parameters(this PointScatter source, Func<Picture, shading_texture_table> bind) {
        Scatter places = source.Places;
        return new() {
            density = source.Density.Magnitude, size = source.Size.Magnitude, gain = source.Gain.Magnitude, attractor = source.Attractor.Magnitude,
            size_spread = places.Sizes.Parameters(bind), gain_spread = places.Lights.Parameters(bind),
            sites = source.Sites.Map(bind).IfNone(default(shading_texture_table)), stream = source.Stream.Map(bind).IfNone(default(shading_texture_table)),
            attitude = places.Attitude.Parameters(), ranks = new Vector4(places.SizeByRank, places.LightByRank, places.TintByRank, places.PhaseByRank),
            seed = source.Seed.Parameters(), variation = new Vector2(places.SizeVariation, places.BrightnessVariation), travel = source.Travel, fall = places.Fall,
            spacing = places.Spacing, separation = places.Separation.Map(static length => (float)length).IfNone(places.Evenness * places.Spacing), evenness = places.Evenness,
            attraction = places.Attraction, alignment = places.Alignment, launch = places.Launch, wander = places.Wander, wander_rate = places.WanderRate,
            lifetime = (float)places.Life.Map(static life => life.TotalSeconds).IfNone(0d), onset = places.Onset, time = (float)source.Time,
            fade = places.Fade.IfNone(places.Density.Needs.Time ? 0.1f : 0f), zoom = source.Zoom.IfNone(0f), parallax = source.Parallax, recession = places.Recession,
            levels = (uint)places.Levels, layers = (uint)places.Layers, flying = source.Zoom.IsSome.Flag,
        };
    }

    internal static effect_population_scatter Parameters(this PointPopulation source, Func<Picture, shading_texture_table> bind)
        => source.Clusters.Fold(new effect_population_scatter { elements = source.Elements.Parameters(bind) },
            (held, clusters) => held with { clusters = clusters.Places.Parameters(bind), cluster = clusters.Shape.Parameters() });

    [Description("A glitch with the fields its blocks follow, each read at the middle of a block in pixels")]
    internal static Fin<FieldChain> Followed(this ProceduralField.DamagedSignal source, PixelExtent extent) {
        ReadOnlyMemory<byte> record = MemoryMarshal.AsBytes<imaging_glitch>([new() { glitch = source.Parameters() }]).ToArray();
        return Populations.Followed(new FieldGraph { Extent = new Vector2(extent.Width, extent.Height), Time = (float)source.Blocks.Time }, source.Blocks,
            Field.Offset(static (ref imaging_glitch_settings held) => ref held.blocks)).Lowered(record);
    }

    private static imaging_glitch_settings Parameters(this ProceduralField.DamagedSignal source)
        => source.Settings switch {
            var stated => new() {
                blocks = source.Blocks.Parameters(static _ => default), shift = new Vector2(stated.BlockShift.Share, stated.BlockLift.Share), freeze = stated.Freeze,
                heading = Turned(Vector2.UnitX, stated.Heading), split = Turned(new Vector2(-(float)stated.Split, 0f), -stated.SplitDirection), lean = new Vector3(stated.RedSplit, 0f, -stated.BlueSplit), follow = Vector3.One,
                light = new imaging_light_weights { rgb = stated.Matrix.Luminance }, aspect = (float)stated.Aspect, snap = stated.Snap.Share, band = (float)stated.TearPeriod, tear = stated.Tear.Share, drift = stated.Drift.Share,
                torn = stated.Torn, ragged = (float)stated.Ragged, strip = (float)stated.Strip, evenness = stated.Evenness, joint = stated.Joint.Share, jitter = stated.SplitJitter, smear = stated.Slide,
                luma = stated.LumaCorruption, chroma = stated.ChromaCorruption, stops = stated.CorruptionStops, wraps = stated.Wraps, fall = stated.Fall, grain = stated.Grain,
                layout = stated.Divided.IsSome ? imaging_glitch_layout.nested : imaging_glitch_layout.scattered, divided = stated.Divided.IfNone(0f), speeds = new Vector2(0.1f, 1f) * stated.Waking.Share,
                motion = source.Motion.Map(static motion => motion.Field).IfNone(default(shading_motion_field)), carried = (float)stated.Carried.TotalSeconds * source.Motion.Map(static motion => motion.Pace).IfNone(0f), wrap = stated.Wrap,
            },
        };

    private static Vector2 Turned(Vector2 way, Angle turn) => Vector2.TransformNormal(way, Matrix3x2.CreateRotation((float)turn.Radians));

    internal static effect_population_style Parameters(this ShapeStyle source, HashSeed seed, float band)
        => new() {
            edge = source.EdgeNoise.At(0d, seed), band = band, outline_offset = source.OutlineOffset.Share, outline_width = source.OutlineWidth.Share,
            roughness = source.Roughness.Share, inverted = source.Inverted.Flag,
        };

    [UserMapping]
    private static float Narrow(double value) => (float)value;

    [UserMapping]
    private static float Radians(Angle value) => (float)value.Radians;

    // --- [FILM]

    internal static shading_color_gamut Parameters(this Gamut gamut)
        => new() { to_xyz = gamut.ToXyz.Packed(), from_xyz = Matrix4x4.Invert(gamut.ToXyz, out Matrix4x4 back) ? back.Packed() : default };

    internal static shading_kernel_origin Parameters(this Point origin) => new() { x = uint.CreateSaturating(origin.X), y = uint.CreateSaturating(origin.Y) };

    [UserMapping]
    private static float Micrometers(UnitsNet.Length value) => (float)value.Micrometers;

    [UserMapping]
    private static float Kelvins(UnitsNet.Temperature value) => (float)value.Kelvins;

    [UserMapping]
    private static float Kelvins(Option<UnitsNet.Temperature> value) => value.Map(Kelvins).IfNone(0f);
}
