using System.Numerics;
using System.Runtime.CompilerServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Surfaces {
    internal static unsafe Fin<PlannedOperation> Stated(SurfacePicture drawn, Func<Picture, Fin<IMTLTexture>> textures) {
        ViewSurface view = drawn.View;
        return drawn.Work switch {
            AmbientOcclusion search => Occluded(search, viewport_occlusion_role.picture, (viewport_occlusion_role.scene, drawn.Scene)),
            SurfaceReading.Openness open => Occluded(open.Search, viewport_occlusion_role.open),
            SurfaceReading.Bounce bounce => Occluded(bounce.Search, viewport_occlusion_role.bounced, (viewport_occlusion_role.light, bounce.Light)),
            SurfaceReading.Shade shade => PlannedOperation.Of(nameof(Planners.imaging_relight_plan), pins => Relit(view, shade.Compared, pins),
                imaging_relighting_role.light, [(imaging_relighting_role.scene, shade.Scene), (imaging_relighting_role.depth, view.Points)]),
            SurfaceReading.Fitted fit => PlannedOperation.Of(nameof(Planners.viewport_normal_plan),
                new viewport_normal_fit { camera = view.Camera.Metric(), reach = (float)fit.Reach.Meters, samples = (uint)fit.Samples }, viewport_normal_role.picture, Seen<viewport_normal_role>(view)),
            SurfaceReading.Exposure exposure => textures(exposure.Ground.Heights).Map(cells => PlannedOperation.Of(nameof(Planners.viewport_terrain_plan), pins => Models.Exposed(view, exposure, cells, pins),
                exposure.Total ? viewport_terrain_role.total : viewport_terrain_role.exposure, [
                    .. Seen<viewport_terrain_role>(view), (viewport_terrain_role.heights, exposure.Ground.Heights), (viewport_terrain_role.before, exposure.Before),
                ])),
            SurfaceReading.Visibility visibility => Measured(visibility, visibility.Positions, visibility.Depths),
            SurfaceReading reading => Measured(reading),
            SunShadow shadow => shadow.Direction.ToFin(Fault.Of(ImagingReason.Missing, nameof(SunShadow.Direction))).Map(sun => PlannedOperation.Of(nameof(Planners.viewport_shadow_plan), Cast(view, shadow, sun),
                viewport_shadow_role.picture, [.. Seen<viewport_shadow_role>(view), (viewport_shadow_role.scene, drawn.Scene)])),
            SurfaceReflection mirror => PlannedOperation.Of(nameof(Planners.viewport_reflection_plan), Mirrored(view, mirror), viewport_reflection_role.picture,
                [.. Seen<viewport_reflection_role>(view), (viewport_reflection_role.scene, drawn.Scene)]),
            SurfaceRelief relief => PlannedOperation.Of(nameof(Planners.viewport_relief_plan), new viewport_relief {
                camera = view.Camera.Metric(), whole = view.Window.Whole(view.Camera.Metric()),
                pixel = 1f, ridge = relief.Ridge, valley = relief.Valley, edge = relief.Depth, reach = (float)relief.Reach.Meters,
                near_radius = (float)relief.Near.Pixels(Canvas(view)), far_radius = (float)relief.Far.Pixels(Canvas(view)), far_share = relief.Broad,
            }, viewport_relief_role.picture, [.. Seen<viewport_relief_role>(view), (viewport_relief_role.color, drawn.Scene)]),
            SurfaceTones tones =>
                from table in drawn.Table.Match(Some: static held => held, None: () => RampTable.Of(tones.Colors, view.Working)
                    .Bind(ramp => PixelFrame.From(ramp.Samples, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(view.Working)))).Map(Picture.Of))
                select PlannedOperation.Of(nameof(Planners.viewport_tone_plan), pins => new viewport_toning {
                    table = Toned(view, tones), colors = pins.Of<Vector4>(tones.Materials.Map(view.Working.Linear).ToArray()),
                }, viewport_tone_role.picture, [
                    .. Seen<viewport_tone_role>(view), (viewport_tone_role.table, table), (viewport_tone_role.color, drawn.Scene),
                    (viewport_tone_role.measure, view.Measure), (viewport_tone_role.tint, view.Tint),
                ]),
            TriplanarTexture texture => textures(texture.Picture).Map(texels => PlannedOperation.Of(nameof(Planners.viewport_texture_plan), Textured(view, texture, (uint)texels.Width, (uint)texels.Height),
                viewport_texture_role.result, [.. Seen<viewport_texture_role>(view), (viewport_texture_role.picture, texture.Picture), (viewport_texture_role.under, drawn.Scene)])),
            DepthRelight relight => relight.Lamps.Traverse(lamp => Shining(view, lamp)).As().Map(static lamps => lamps.ToArray())
                .Map(lamps => PlannedOperation.Of(nameof(Planners.imaging_relight_plan), pins => Relit(view, relight, pins, lamps), imaging_relighting_role.picture, [
                    (imaging_relighting_role.scene, drawn.Scene), (imaging_relighting_role.depth, view.Points), (imaging_relighting_role.normals, view.Normals), (imaging_relighting_role.albedo, view.Albedo),
                    (imaging_relighting_role.light, view.Light), (imaging_relighting_role.hidden, view.Hidden), (imaging_relighting_role.open, view.Open), (imaging_relighting_role.bounced, view.Bounced),
                ])),
            SurfacePrint print => Fault.Unless(!print.Marks.IsEmpty && print.Marks.ForAll(static mark => mark.Family.Lengths.Count <= ShadingTypes.shading_hatch_most_dashes), ImagingReason.Miscounted, print.Marks)
                .Map(_ => PlannedOperation.Of(nameof(Planners.viewport_mark_plan), pins => Laid(view, print, pins), viewport_mark_role.picture,
                    [.. Seen<viewport_mark_role>(view), (viewport_mark_role.tone, drawn.Scene)])),
            SurfaceLight light => PlannedOperation.Of(nameof(Planners.viewport_lit_plan), new viewport_lighting {
                camera = view.Camera.Metric(), light = light.Camera.Metric() with { depth = light.Coding.Map(coding => coding.Parameters(light.Camera.Lens)).IfNone(ShaderTypes.Metered) },
                gain = light.Gain, tolerance = light.Tolerance, surroundings = light.Surroundings,
            }, viewport_lit_role.picture, [
                .. Seen<viewport_lit_role>(view), (viewport_lit_role.light, light.Light), (viewport_lit_role.light_depths, light.Depths), (viewport_lit_role.light_identities, light.Identities),
                (viewport_lit_role.tint, view.Tint), (viewport_lit_role.scene, drawn.Scene),
            ]),
            SurfaceBoard board => PlannedOperation.Of(nameof(Planners.viewport_board_plan), new viewport_board {
                camera = view.Camera.Metric(), plane = Placed(board.Plane, view.Origin), size = new Vector2((float)board.Width.Meters, (float)board.Height.Meters),
                opacity = board.Opacity, hidden = board.Hidden, back = board.Back, bias = board.Bias,
            }, viewport_board_role.result, [
                .. Seen<viewport_board_role>(view), (viewport_board_role.picture, board.Picture), (viewport_board_role.scene, drawn.Scene), (viewport_board_role.nearest, board.Nearest),
            ]),
            ModelLayers => Fault.Of(ImagingReason.Unsupported, nameof(ModelLayers)),
        };

        PlannedOperation Measured(SurfaceReading reading, Option<Picture> scene = default, Option<Picture> depths = default)
            => PlannedOperation.Of(nameof(Planners.viewport_measure_plan), pins => Read(view, reading, pins), viewport_measure_role.picture, [
                .. Seen<viewport_measure_role>(view), (viewport_measure_role.scene, scene), (viewport_measure_role.scene_depths, depths),
            ]);

        PlannedOperation Occluded(AmbientOcclusion search, viewport_occlusion_role wanted, params Seq<(viewport_occlusion_role Role, PlannedSource Source)> beside)
            => PlannedOperation.Of(nameof(Planners.viewport_occlusion_plan), Searched(view, search), wanted, Seen<viewport_occlusion_role>(view) + beside);
    }

    internal static viewport_plane Placed(ScenePlane plane, (double X, double Y, double Z) origin)
        => new() { origin = Apart(plane.Origin, origin), across = plane.Axes.Across, up = plane.Axes.Up };

    private static void Place(Span<double> destination, (double X, double Y, double Z) place) => (destination[0], destination[1], destination[2]) = place;

    private static Vector3 Apart((double X, double Y, double Z) place, (double X, double Y, double Z) from)
        => new((float)(place.X - from.X), (float)(place.Y - from.Y), (float)(place.Z - from.Z));

    private static float Points(UnitsNet.Length length) => (float)length.DtpPoints.ToDouble();
    private static PixelExtent Canvas(ViewSurface view) => view.Window.Map(static held => held.Extent).IfNone(view.Camera.Lens.Extent);

    internal static Seq<(TRole Role, PlannedSource Source)> Seen<TRole>(ViewSurface view) where TRole : unmanaged, Enum
        => Seq((Role: viewport_surface_role.positions, Picture: view.Located ? Some(view.Points) : None), (Role: viewport_surface_role.normals, Picture: view.Normals),
                (Role: viewport_surface_role.identities, Picture: view.Identities), (Role: viewport_surface_role.depths, Picture: view.Located ? None : Some(view.Points)))
            .Map(static row => (Unsafe.BitCast<viewport_surface_role, TRole>(row.Role), new PlannedSource(row.Picture)));

    // --- [LIGHTING]

    internal static SurfacePicture Combined(SurfacePicture drawn, AmbientOcclusion search) {
        ViewSurface view = drawn.View;
        Seq<(viewport_occlusion_role Role, SurfacePicture Field)> fields = Seq(
            Channel(view.Hidden, viewport_occlusion_role.picture, work => work is AmbientOcclusion hidden && hidden == search),
            Channel(view.Open, viewport_occlusion_role.open, work => work is SurfaceReading.Openness open && open.Search == search),
            Channel(view.Bounced, viewport_occlusion_role.bounced, work => work is SurfaceReading.Bounce bounce && bounce.Search == search)).Somes().Strict();
        if (fields.Count < 2 || !fields.ForAll(row => row.Field.View == fields[0].Field.View))
            return drawn;
        ViewSurface surface = fields[0].Field.View;
        Seq<viewport_occlusion_role> roles = fields.Map(static row => row.Role);
        Option<Picture> light = fields.Choose(static row => row.Field.Work is SurfaceReading.Bounce bounce ? Some(bounce.Light) : None).Head;
        KernelRun run = PlannedOperation.Of(nameof(Planners.viewport_occlusion_plan), _ => Searched(surface, search), roles,
            [.. Seen<viewport_occlusion_role>(surface), (viewport_occlusion_role.light, light)])
            .Run(surface.Camera.Lens.Extent, None, roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        HashMap<viewport_occlusion_role, Picture> results = toHashMap(roles.Map((role, index) => (role, run.Values(index))));
        return drawn with {
            View = view with {
                Hidden = Result(view.Hidden, viewport_occlusion_role.picture),
                Open = Result(view.Open, viewport_occlusion_role.open),
                Bounced = Result(view.Bounced, viewport_occlusion_role.bounced),
            }
        };

        static Option<(viewport_occlusion_role Role, SurfacePicture Field)> Channel(Option<Picture> given, viewport_occlusion_role role, Func<SurfaceWork, bool> accepts)
            => given.Map(static picture => picture is Picture.Reconstructed previous ? previous.Input : picture)
                .Bind(picture => picture is Picture.Generated { Generator: SurfacePicture { Scene.IsNone: true } field } && accepts(field.Work) ? Some((role, field)) : None);

        Option<Picture> Result(Option<Picture> given, viewport_occlusion_role role)
            => given.Map(picture => results.Find(role).Map(result =>
                picture is Picture.Reconstructed previous ? new Picture.Reconstructed(result, previous.Extent, previous.Method) : result).IfNone(picture));
    }

    private static viewport_occlusion Searched(ViewSurface view, AmbientOcclusion search)
        => new() {
            camera = view.Camera.Metric(),
            occlusion = new shading_visibility_occlusion {
                radius = (float)search.Radius.Meters, thickness = (float)search.Thickness.Meters, power = search.Strength,
                slices = (uint)search.Slices, steps = (uint)search.Steps, seed = unchecked((uint)search.Seed), frame = view.Frame,
            },
            filter = new shading_visibility_filter {
                smoothing = (float)search.Smoothing.Meters, normal_power = search.NormalPower,
                stride = (float)search.FilterStride.Pixels(PixelExtent.Reference), pixel = (float)PixelExtent.Reference.ShortSide / Canvas(view).ShortSide,
            },
        };

    private static viewport_shadow Cast(ViewSurface view, SunShadow shadow, Vector3 sun)
        => new() {
            camera = view.Camera.Metric(),
            contact = new shading_visibility_contact {
                bias = (float)shadow.Bias.Meters, thickness = (float)shadow.Thickness.Meters, growth = shadow.Growth, soft = new Vector2(shadow.Softness.Near, shadow.Softness.Far),
                clearance = shadow.Clearance, fade = shadow.Fade, steps = (uint)shadow.Steps,
            },
            sun = Vector3.Normalize(sun), sun_cosine = float.Cos((float)shadow.Radius.Radians),
            up = shadow.Up == Vector3.Zero ? Vector3.Zero : Vector3.Normalize(shadow.Up), reach = (float)shadow.Reach.Meters, lift = (float)shadow.Bias.Meters,
            strength = shadow.Strength, grazing = shadow.Grazing, samples = (uint)shadow.Samples, seed = unchecked((uint)shadow.Seed), frame = view.Frame,
        };

    private static viewport_reflection Mirrored(ViewSurface view, SurfaceReflection mirror)
        => new() {
            camera = view.Camera.Metric(), environment = mirror.Surroundings.Map(view.Working.Linear).IfNone(Vector4.Zero),
            plane = mirror.Mirror.Map(plane => Placed(plane, view.Origin)).IfNone(default(viewport_plane)),
            tolerance = mirror.Mirror.Map(_ => (float)mirror.Tolerance.Meters).IfNone(float.PositiveInfinity),
            alignment = mirror.Mirror.Map(_ => float.Cos((float)mirror.Turned.Radians)).IfNone(0f),
            reach = (float)mirror.Reach.Meters, thickness = (float)mirror.Thickness.Meters, lift = (float)mirror.Bias.Meters, steps = mirror.Steps,
            reflectance = mirror.Reflectance, roughness = mirror.Roughness, edge_fade = mirror.EdgeFade, distance_fade = mirror.DistanceFade,
        };

    private static unsafe imaging_relit_scene Relit(ViewSurface view, DepthRelight relight, PinnedMemory pins, ReadOnlyMemory<imaging_relighting_lamp> lamps = default)
        => new() {
            relighting = new imaging_relighting {
                view = view.Camera.Metric(), level = relight.Level(view.Working), retained = relight.Retained, bounce = relight.Bounce,
                ambient = view.Working.Linear(relight.AmbientColor).AsVector3() * relight.Ambient, sky = relight.Sky / float.Max(1f, relight.Sky.Length()),
                discontinuity = (float)relight.Discontinuity.Meters, shadow_bias = (float)relight.ShadowBias.Meters, roughness = relight.Roughness, lamps = (uint)lamps.Length, rays = (uint)relight.ShadowRays,
            },
            present = new imaging_present_light { reach = relight.Compared, likeness = relight.Likeness, taps = (uint)relight.Comparisons },
            lamps = pins.Of(lamps),
        };

    private static Fin<imaging_relighting_lamp> Shining(ViewSurface view, RelightLamp lamp) {
        Vector3 tint = view.Working.Linear(lamp.Color).AsVector3() * lamp.Intensity;
        Option<shading_light> source = lamp.Place switch {
            LampPlace.Sun or LampPlace.Light => None,
            LampPlace.At(var center) => Some(EffectLamp.Facing(center, tint, lamp.Radius).Parameters()),
            LampPlace.Toward or LampPlace.Headlight or LampPlace.Seen => lamp.Place.From(view.Camera)
                .Map(place => EffectLamp.Facing(place.AsVector3(), tint, lamp.AngularRadius).Parameters()),
            LampPlace.Shaped(var shaped) => lamp.Place.From(view.Camera).Map(_ => Tinted(shaped.Parameters())),
        };
        return source.ToFin(Fault.Of(ImagingReason.Missing, lamp.Place)).Map(light => new imaging_relighting_lamp {
            light = light, range = (float)lamp.Range.Meters, shadow_distance = (float)lamp.ShadowDistance.Meters, rim = lamp.Rim,
        });

        shading_light Tinted(shading_light light) => light with { radiance = Vector3.Transform(light.radiance, Gamut.StandardRgb.MatrixTo(view.Working)) * tint };
    }

    // --- [TONES]

    private static viewport_tone_table Toned(ViewSurface view, SurfaceTones tones)
        => new() {
            camera = view.Camera.Metric(), across = Followed(tones.Tone, tones.Values), down = Followed(tones.RowTone, tones.RowValues),
            light = Vector3.Normalize(tones.Light.Filter(static way => way.LengthSquared() > 0f)
                .IfNone(() => Vector3.TransformNormal(new(-0.4f, 0.6f, 0.7f), view.Camera.ViewToWorld))),
            turn = (float)tones.Turn.Radians, material = tones.Kept, highlight = tones.Highlight, shininess = tones.Shininess, colors = (uint)tones.Materials.Count,
        };

    private static viewport_texturing Textured(ViewSurface view, TriplanarTexture texture, uint columns, uint rows) {
        viewport_texturing laid = new() {
            texture = new viewport_texture {
                camera = view.Camera.Metric(), tile = new Vector2((float)texture.Width.Meters, (float)texture.Height.Meters), turn = (float)texture.Turn.Radians, sharpness = texture.Sharpness,
                shifting = texture.Shifting, turning = texture.Turning, blend = texture.Blend, relief = texture.Relief.IfNone(0f),
                material = texture.Material.IfNone(InternalMetalTypes.viewport_every_surface), seed = unchecked((uint)texture.Seed),
                map = (texture.Relief.IsSome, texture.Signed) switch {
                    (true, true) => viewport_texture_map.signed_normal,
                    (true, false) => viewport_texture_map.normal,
                    (false, _) => texture.Picture.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque ? viewport_texture_map.opaque : viewport_texture_map.color,
                },
            },
            sheet = Sheet(texture.Plane), columns = columns, rows = rows,
        };
        Place(laid.scene, view.Origin);
        return laid;
    }

    private static viewport_tone_axis Followed(SurfaceTone tone, LevelRange values) => new() { tone = tone.Code(), range = new Vector2(values.Low, values.High) };

    // --- [READINGS]

    private static unsafe viewport_measuring Read(ViewSurface view, SurfaceReading reading, PinnedMemory pins) {
        viewport_measure measure = new() { camera = view.Camera.Metric() };
        return reading switch {
            SurfaceReading.Slope(var up) slope => Alone(measure with {
                reading = slope.Mirrored ? viewport_reading.reflection : viewport_reading.angle,
                axis = Vector3.Normalize(up),
            }),
            SurfaceReading.Heading(var up, var north) => Alone(measure with {
                reading = viewport_reading.heading,
                axis = Vector3.Normalize(up),
                north = Vector3.Normalize(north - Vector3.Dot(north, up) / up.LengthSquared() * up),
            }),
            SurfaceReading.Height(var up, var start) => Alone(measure with { reading = viewport_reading.height, axis = Vector3.Normalize(up), origin = start }),
            SurfaceReading.Distance => Alone(measure with { reading = viewport_reading.depth }),
            SurfaceReading.Visibility(var tolerance, var hidden) => Alone(measure with { reading = hidden ? viewport_reading.hidden : viewport_reading.seen, tolerance = (float)tolerance.Meters }),
            SurfaceReading.Bend(var reach) => Alone(measure with { reading = viewport_reading.curvature, reach = (float)reach.Meters }),
            SurfaceReading.Lit lit => new() {
                measure = measure with {
                    reading = viewport_reading.light,
                    axis = lit.Ground.Map(Vector3.Normalize).IfNone(Vector3.Zero),
                    ambient = lit.Ambient,
                    aspect = lit.Aspect,
                    lamps = (uint)lit.Lamps.Count,
                },
                lamps = pins.Of<shading_light>(lit.Lamps.Map(static lamp => lamp.Parameters()).ToArray()),
            },
            SurfaceReading.Openness or SurfaceReading.Bounce or SurfaceReading.Shade or SurfaceReading.Fitted or SurfaceReading.Exposure => Alone(measure),
        };

        static viewport_measuring Alone(viewport_measure read) => new() { measure = read };
    }

    // --- [MARKS]

    private static unsafe viewport_marking Laid(ViewSurface view, SurfacePrint print, PinnedMemory pins) {
        PixelExtent canvas = Canvas(view);
        float pixel = view.PrintWidth.Map(width => Points(width) / canvas.Width).IfNone(1f);
        float apart = pixel * float.Max(1f, (float)print.Spacing.Pixels(canvas));
        Vector4 ink = view.Working.Linear(print.Ink);
        viewport_marks settings = new() {
            camera = view.Camera.Metric(), pixel = pixel, unit = print.Pitch.Map(static pitch => (float)pitch.Meters).IfNone(1e-6f), least = apart,
            frame = Placed(ScenePlane.Level, view.Origin), growth = print.Growth, steps = print.Pitch.Bind(_ => print.Steps).Map(static steps => (float)steps).IfNone(float.PositiveInfinity),
            aspect = print.Aspect, softness = print.Softness, weights = print.Weights.IfNone(view.Working.Luminance),
            tone = new Vector2(print.Tone.Low, print.Tone.High), gamma = print.ToneGamma, ground = view.Working.Linear(print.Paper),
            outline = print.OutlineInk.Map(view.Working.Linear).IfNone(ink), outline_width = Points(print.Outline),
            reach = print.Reach.Map(static reach => (float)reach.Meters).IfNone(float.PositiveInfinity), count = (uint)print.Marks.Count, seed = unchecked((uint)print.Seed),
        };
        (viewport_marks marks, Seq<ScenePlane> planes) = print.Sheet switch {
            MarkSheet.Model model => (settings with { paper = model.Cuts.IsEmpty ? viewport_paper.model : viewport_paper.cut, sharpness = model.Sharpness }, model.Plane.Cons(model.Cuts)),
            MarkSheet.Flat flat => (settings with { paper = flat.Grounded ? viewport_paper.ground : viewport_paper.plane }, Seq(flat.Plane)),
            MarkSheet.Surface surface => (settings with { paper = viewport_paper.surface, axis = surface.Axis.IfNone(Vector3.Zero), neighborhood = (float)surface.Neighborhood.Meters }, Seq(ScenePlane.Level)),
            MarkSheet.Screen => (settings with { paper = viewport_paper.screen, unit = apart, least = 0f }, Seq(ScenePlane.Level)),
        };
        ScenePlane[] sheets = [.. planes, .. print.Marks.Bind(static mark => mark.Plane.ToSeq()).Distinct()];
        viewport_marking marking = new() {
            marks = marks,
            rows = pins.Of<viewport_mark>(print.Marks.Map(mark => Row(mark, sheets, print.Angle, mark.Ink.Map(view.Working.Linear).IfNone(ink))).ToArray()),
            sheets = pins.Of<viewport_sheet>(System.Array.ConvertAll(sheets, Sheet)), sheet_count = (uint)sheets.Length, whole = view.Window.Whole(marks.camera),
            visible = view.Height.Map(static height => (double)height.Meters).IfNone(0d),
        };
        Place(marking.scene, view.Origin);
        return marking;
    }

    private static viewport_mark Row(SurfaceMark mark, ScenePlane[] sheets, UnitsNet.Angle turn, Vector4 ink)
        => new() {
            family = (mark.Family with { Angle = mark.Family.Angle + turn }).Parameters(), ink = ink,
            facing = (viewport_facing)mark.Facing, sheet = mark.Plane.Map(plane => (uint)System.Array.IndexOf(sheets, plane, 1)).IfNone(0u),
            material = mark.Material.IfNone(InternalMetalTypes.viewport_every_surface), cut = mark.Cut.IfNone(InternalMetalTypes.viewport_every_surface),
        };

    private static viewport_sheet Sheet(ScenePlane plane) {
        (Vector3 across, Vector3 up) = plane.Axes;
        viewport_sheet row = default;
        Place(row.origin, plane.Origin);
        Place(row.across, (across.X, across.Y, across.Z));
        Place(row.up, (up.X, up.Y, up.Z));
        return row;
    }

    // --- [ISOLINES]

    internal static Fin<Work> Encode(DrawnIsolines lines, PixelExtent extent)
        => from valid in Fault.Unless(lines.Settings is { Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, BandFill: >= 0f and <= 1f, Range: { Low: var low, High: var high } } settings
                   && lines.Channel.Key is >= 0 and <= 3 && float.IsFinite(settings.Origin) && float.IsFinite(high - low) && low < high && (!settings.Logarithmic || low > 0f),
               ImagingReason.Range, (lines.Settings, lines.Channel))
           from ramp in RampTable.Of(lines.Settings.Ramp, lines.Working)
           select Work.Operation((Lines: lines, Ramp: ramp), extent, static (held, size, textures) => textures(held.Lines.Numbers).Map(numbers =>
               PlannedOperation.Of(nameof(Planners.chart_scaled_plan), pins => Scaled(held.Lines, held.Ramp, ((uint)numbers.Width, (uint)numbers.Height), size, pins), chart_scaled_role.picture, [
                   (chart_scaled_role.values, held.Lines.Numbers), (chart_scaled_role.labels, held.Lines.Labels), (chart_scaled_role.tones, held.Lines.Relief.Map(static relief => relief.Picture)),
               ])));

    private static unsafe chart_scaled_drawing Scaled(DrawnIsolines lines, RampTable ramp, (uint Columns, uint Rows) cells, PixelExtent page, PinnedMemory pins) {
        Isolines settings = lines.Settings;
        PixelExtent canvas = lines.Canvas.IfNone(page);
        field_knot[] knots = [.. ramp.Samples.Select((color, index) => new field_knot { at = index / float.Max(1f, ramp.Samples.Length - 1f), value = color })];
        (shading_value_scale across, shading_value_scale up) = (ShadingTypes.shading_value_scale_between(0f, cells.Columns), ShadingTypes.shading_value_scale_between(0f, cells.Rows));
        return new() {
            scaled = new chart_scaled {
                frame = new chart_frame { across = across, up = up, extent = new Vector2(page.Width, page.Height), sweep = 1f },
                lattice = new chart_lattice { across = across, up = up, columns = cells.Columns, rows = cells.Rows },
                scale = ShadingTypes.shading_value_scale_between(settings.Range.Low, settings.Range.High) with {
                    origin = settings.Origin,
                    interval = settings.Interval,
                    banding = settings.BandFill,
                    transfer = settings.Logarithmic ? shading_value_transfer.logarithmic : shading_value_transfer.linear,
                },
                lines = new chart_isolines {
                    origin = settings.Origin, interval = settings.Interval, every = settings.IndexEvery, ink = lines.Working.Linear(settings.Ink),
                    widths = new Vector2((float)settings.LineWidth.Pixels(canvas), (float)settings.IndexWidth.Pixels(canvas)),
                    light = settings.Light, gap = (float)settings.Gap.Pixels(canvas), minimum = settings.Minimum,
                },
                colors = new field_response { knots = new field_knot_rows { count = (uint)knots.Length }, blend = field_blend.linear },
                tones = lines.Relief.Map(static relief => new Vector2(relief.Light.Low, relief.Light.High)).IfNone(Vector2.One),
                value = (FieldLane)lines.Channel.Key, coverage = FieldLane.W,
            },
            width = cells.Columns, knots = pins.Of<field_knot>(knots), knot_count = (nuint)knots.Length,
        };
    }
}
