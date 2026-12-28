using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Surfaces {
    internal static Fin<Work> Encode(SurfacePicture drawn, PixelExtent extent)
        => (drawn.Work switch {
            SunShadow shadow => Fault.Unless(shadow.Direction.IsSome, ImagingReason.Missing, nameof(SunShadow.Direction)).Map(_ => drawn),
            DepthRelight relight => relight.Lamps.Traverse(lamp => lamp.Place.From(drawn.View.Camera).ToFin(Fault.Of(ImagingReason.Missing, lamp.Place))).As().Map(_ => drawn),
            SurfaceTones tones => drawn.Table.Match<Fin<SurfacePicture>>(
                Some: _ => drawn,
                None: () => from ramp in RampTable.Of(tones.Colors, drawn.View.Working)
                            from row in PixelFrame.Row(ramp.Samples.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(drawn.View.Working)))
                            select drawn with { Table = Picture.Of(row) }),
            SurfacePrint print => Fault.Unless(!print.Marks.IsEmpty && print.Marks.ForAll(static mark => mark.Dashes.Count <= (int)ShadingTypes.hatch_most_dashes), ImagingReason.Miscounted, print.Marks).Map(_ => drawn),
            AmbientOcclusion or SurfaceReflection or SurfaceRelief or SurfaceTexture or SurfaceReading => Fin.Succ(drawn),
        }).Map(ready => Work.Draw(ready, extent, Drawn));

    private static unsafe IO<Unit> Drawn(CommandScope scope, SurfacePicture drawn, MPSImage destination) {
        ViewSurface view = drawn.View;
        return drawn.Work switch {
            AmbientOcclusion search => scope.Record(nameof(Planners.viewport_occlusion_plan), _ => Searched(view, search),
                (viewport_occlusion_role.picture, destination), [.. Seen<viewport_occlusion_role>(view), (viewport_occlusion_role.scene, drawn.Scene)]),
            SurfaceReading.Openness open => scope.Record(nameof(Planners.viewport_occlusion_plan), _ => Searched(view, open.Search),
                (viewport_occlusion_role.open, destination), Seen<viewport_occlusion_role>(view)),
            SurfaceReading.Bounce bounce => scope.Record(nameof(Planners.viewport_occlusion_plan), _ => Searched(view, bounce.Search),
                (viewport_occlusion_role.bounced, destination), [.. Seen<viewport_occlusion_role>(view), (viewport_occlusion_role.light, bounce.Light)]),
            SurfaceReading.Shade shade => scope.Record(nameof(Planners.imaging_relight_plan), pins => Relit(view, shade.Compared with { Lamps = [] }, pins),
                (relighting_role.light, destination), [(relighting_role.scene, shade.Scene), (relighting_role.depth, view.Distances)]),
            SurfaceReading.Fitted fit => scope.Record(nameof(Planners.viewport_normal_plan),
                _ => new viewport_normal_fit { camera = view.Camera.Metric(), reach = (float)fit.Reach.Meters, samples = (uint)fit.Samples },
                (viewport_normal_role.picture, destination), Seen<viewport_normal_role>(view)),
            SurfaceReading reading => scope.Record(nameof(Planners.viewport_measure_plan), pins => Read(view, reading, pins),
                (viewport_measure_role.picture, destination), [
                    .. Seen<viewport_measure_role>(view), (viewport_measure_role.scene, reading is SurfaceReading.Hidden hidden ? Some(hidden.Scene) : None),
                ]),
            SunShadow shadow => scope.Record(nameof(Planners.viewport_shadow_plan), _ => Cast(view, shadow),
                (viewport_shadow_role.picture, destination), [.. Seen<viewport_shadow_role>(view), (viewport_shadow_role.scene, drawn.Scene)]),
            SurfaceReflection mirror => scope.Record(nameof(Planners.viewport_reflection_plan), _ => Mirrored(view, mirror),
                (viewport_reflection_role.picture, destination), [.. Seen<viewport_reflection_role>(view), (viewport_reflection_role.scene, drawn.Scene)]),
            SurfaceRelief relief => scope.Record(nameof(Planners.viewport_relief_plan), _ => new viewport_relief {
                camera = view.Camera.Metric(), whole = view.Window.Whole(view.Camera.Metric()),
                pixel = 1f, ridge = relief.Ridge, valley = relief.Valley, edge = relief.Depth, reach = (float)relief.Reach.Meters,
                near_radius = (float)relief.Near.Pixels(Canvas(view)), far_radius = (float)relief.Far.Pixels(Canvas(view)), far_share = relief.Broad,
            }, (viewport_relief_role.picture, destination), [.. Seen<viewport_relief_role>(view), (viewport_relief_role.color, drawn.Scene)]),
            SurfaceTones tones => scope.Record(nameof(Planners.viewport_tone_plan), pins => new viewport_toning {
                table = Toned(view, tones), colors = pins.Of<Vector4>(tones.Materials.Map(view.Working.Linear).ToArray()),
            }, (viewport_tone_role.picture, destination), [
                .. Seen<viewport_tone_role>(view), (viewport_tone_role.table, drawn.Table), (viewport_tone_role.color, drawn.Scene),
                (viewport_tone_role.measure, view.Measure), (viewport_tone_role.tint, view.Tint),
            ]),
            SurfaceTexture texture => from picture in IO.pure(texture.Picture.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
                                          ? new Picture.Positional(texture.Picture, new PositionalOperation.Alpha(AlphaConvention.Straight)) : texture.Picture)
                                      from texels in scope.Texture(picture)
                                      from laid in scope.Record(nameof(Planners.viewport_texture_plan), _ => Textured(view, texture, (uint)texels.Width, (uint)texels.Height),
                                          (viewport_texture_role.result, destination), [
                                              .. Seen<viewport_texture_role>(view), (viewport_texture_role.picture, picture), (viewport_texture_role.under, drawn.Scene),
                                          ])
                                      select laid,
            DepthRelight relight => scope.Record(nameof(Planners.imaging_relight_plan), pins => Relit(view, relight, pins), (relighting_role.picture, destination), [
                (relighting_role.scene, drawn.Scene), (relighting_role.depth, view.Distances), (relighting_role.normals, view.Normals), (relighting_role.albedo, view.Albedo),
                (relighting_role.light, view.Light), (relighting_role.hidden, view.Hidden), (relighting_role.open, view.Open), (relighting_role.bounced, view.Bounced),
            ]),
            SurfacePrint print => scope.Record(nameof(Planners.viewport_mark_plan), pins => Laid(view, print, pins),
                (viewport_mark_role.picture, destination), [.. Seen<viewport_mark_role>(view), (viewport_mark_role.tone, drawn.Scene)]),
        };
    }

    // --- [LIGHT]

    private static viewport_occlusion Searched(ViewSurface view, AmbientOcclusion search)
        => new() {
            camera = view.Camera.Metric(),
            occlusion = new metal_occlusion_parameters {
                radius = (float)search.Radius.Meters, thickness = (float)search.Thickness.Meters, power = search.Strength,
                slices = (uint)search.Slices, steps = (uint)search.Steps, seed = unchecked((uint)search.Seed), frame = view.Frame,
            },
            filter = new metal_occlusion_filter {
                smoothing = (float)search.Smoothing.Meters, normal_power = search.NormalPower,
                stride = (float)search.FilterStride.Pixels(PixelExtent.Reference), pixel = (float)PixelExtent.Reference.ShortSide / Canvas(view).ShortSide,
            },
        };

    private static viewport_shadow Cast(ViewSurface view, SunShadow shadow)
        => new() {
            camera = view.Camera.Metric(),
            contact = new metal_contact_parameters {
                bias = (float)shadow.Bias.Meters, thickness = (float)shadow.Thickness.Meters, growth = shadow.Growth, soft = new Vector2(shadow.Softness.Near, shadow.Softness.Far),
                clearance = shadow.Clearance, fade = shadow.Fade, steps = (uint)shadow.Steps,
            },
            sun = Vector3.Normalize(shadow.Direction.IfNone(Vector3.UnitZ)), sun_cosine = float.Cos((float)shadow.Radius.Radians),
            up = shadow.Up == Vector3.Zero ? Vector3.Zero : Vector3.Normalize(shadow.Up), reach = (float)shadow.Reach.Meters, lift = (float)shadow.Bias.Meters,
            strength = shadow.Strength, grazing = shadow.Grazing, samples = (uint)shadow.Samples, seed = unchecked((uint)shadow.Seed), frame = view.Frame,
        };

    private static viewport_reflection Mirrored(ViewSurface view, SurfaceReflection mirror)
        => new() {
            camera = view.Camera.Metric(), environment = mirror.Surroundings.Map(view.Working.Linear).IfNone(Vector4.Zero),
            plane = mirror.Mirror.Map(plane => {
                (Vector3 across, Vector3 up) = Squared(plane);
                return new viewport_plane { origin = Apart(plane.Origin, view.Origin), across = across, up = up };
            }).IfNone(default(viewport_plane)),
            tolerance = mirror.Mirror.Map(_ => (float)mirror.Tolerance.Meters).IfNone(float.PositiveInfinity),
            alignment = mirror.Mirror.Map(_ => float.Cos((float)mirror.Turned.Radians)).IfNone(0f),
            reach = (float)mirror.Reach.Meters, thickness = (float)mirror.Thickness.Meters, lift = (float)mirror.Bias.Meters, steps = mirror.Steps,
            reflectance = mirror.Reflectance, roughness = mirror.Roughness, edge_fade = mirror.EdgeFade, distance_fade = mirror.DistanceFade,
        };

    private static unsafe Relit_scene Relit(ViewSurface view, DepthRelight relight, PinnedMemory pins) {
        Relighting_lamp[] lamps = [.. relight.Lamps.Choose(lamp => Shining(view, lamp).Map(light => new Relighting_lamp {
            light = light, range = (float)lamp.Range.Meters, shadow_distance = (float)lamp.ShadowDistance.Meters, rim = lamp.Rim,
        }))];
        return new() {
            relighting = new Relighting {
                view = view.Camera.Metric(), level = relight.Level(view.Working), retained = relight.Retained, bounce = relight.Bounce,
                ambient = view.Working.Linear(relight.AmbientColor).AsVector3() * relight.Ambient, sky = relight.Sky / float.Max(1f, relight.Sky.Length()),
                discontinuity = (float)relight.Discontinuity.Meters, shadow_bias = (float)relight.ShadowBias.Meters, roughness = relight.Roughness, lamps = (uint)lamps.Length, rays = (uint)relight.ShadowRays,
            },
            present = new Present_light { reach = relight.Compared, likeness = relight.Likeness, taps = (uint)relight.Comparisons },
            lamps = pins.Of<Relighting_lamp>(lamps),
        };
    }

    private static Option<metal_light> Shining(ViewSurface view, RelightLamp lamp) {
        Vector3 light = view.Working.Linear(lamp.Color).AsVector3() * lamp.Intensity;
        return lamp.Place is LampPlace.Shaped { Lamp: var shaped }
            ? Some(LampRecords.Placed(shaped, identity)).Map(stated => stated with { radiance = Vector3.Transform(stated.radiance, Gamut.StandardRgb.MatrixTo(view.Working)) * light })
            : lamp.Place.From(view.Camera).Map(place => LampRecords.Placed(EffectLamp.Facing(place, light, lamp.AngularRadius), identity));
    }

    // --- [TONES]

    private static viewport_tone_table Toned(ViewSurface view, SurfaceTones tones)
        => new() {
            camera = view.Camera.Metric(), across = Followed(tones.Tone, tones.Values), down = Followed(tones.RowTone, tones.RowValues),
            light = Vector3.Normalize(tones.Light.Filter(static way => way.LengthSquared() > 0f)
                .IfNone(() => Vector3.TransformNormal(new(-0.4f, 0.6f, 0.7f), view.Camera.ViewToWorld))),
            turn = (float)tones.Turn.Radians, material = tones.Kept, highlight = tones.Highlight, shininess = tones.Shininess, colors = (uint)tones.Materials.Count,
        };

    private static viewport_texturing Textured(ViewSurface view, SurfaceTexture texture, uint columns, uint rows) {
        viewport_texturing laid = new() {
            texture = new viewport_texture {
                camera = view.Camera.Metric(), tile = (float)texture.Tile.Meters, turn = (float)texture.Turn.Radians, sharpness = texture.Sharpness,
                shifting = texture.Shifting, turning = texture.Turning, blend = texture.Blend, relief = texture.Relief.IfNone(0f),
                material = texture.Material.IfNone((uint)InternalMetalTypes.viewport_every_surface), seed = unchecked((uint)texture.Seed),
                map = (texture.Relief.IsSome, texture.Signed) switch {
                    (true, true) => viewport_texture_map.signed_normal,
                    (true, false) => viewport_texture_map.normal,
                    (false, _) => texture.Picture.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque ? viewport_texture_map.opaque : viewport_texture_map.color,
                },
            },
            sheet = Sheet(texture.Plane), columns = columns, rows = rows,
        };
        Place(view.Origin).CopyTo(laid.scene);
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
            SurfaceReading.Hidden { Tolerance: var tolerance } => Alone(measure with { reading = viewport_reading.hidden, tolerance = (float)tolerance.Meters }),
            SurfaceReading.Bend(var reach) => Alone(measure with { reading = viewport_reading.curvature, reach = (float)reach.Meters }),
            SurfaceReading.Lit lit => new() {
                measure = measure with {
                    reading = viewport_reading.light,
                    axis = lit.Ground.Map(Vector3.Normalize).IfNone(Vector3.Zero),
                    ambient = lit.Ambient,
                    aspect = lit.Aspect,
                    lamps = (uint)lit.Lamps.Count,
                },
                lamps = pins.Of<metal_light>(lit.Lamps.Map(static lamp => LampRecords.Placed(lamp, identity)).ToArray()),
            },
            SurfaceReading.Openness or SurfaceReading.Bounce or SurfaceReading.Shade or SurfaceReading.Fitted => Alone(measure),
        };

        static viewport_measuring Alone(viewport_measure read) => new() { measure = read };
    }

    // --- [MARKS]

    private static unsafe viewport_marking Laid(ViewSurface view, SurfacePrint print, PinnedMemory pins) {
        PixelExtent canvas = Canvas(view);
        float pixel = view.PrintWidth.Map(width => Points(width) / canvas.Width).IfNone(1f);
        float apart = pixel * float.Max(1f, (float)print.Spacing.Pixels(canvas));
        (viewport_paper kind, Seq<ScenePlane> planes, float sharpness) = print.Sheet switch {
            MarkSheet.Model model => (model.Cuts.IsEmpty ? viewport_paper.model : viewport_paper.cut, model.Plane.Cons(model.Cuts), model.Sharpness),
            MarkSheet.Flat flat => (flat.Grounded ? viewport_paper.ground : viewport_paper.plane, Seq(flat.Plane), 0f),
            MarkSheet.Screen => (viewport_paper.screen, Seq<ScenePlane>(), 0f),
        };
        bool shown = print.Sheet is MarkSheet.Screen;
        Vector4 ink = view.Working.Linear(print.Ink);
        viewport_marking marking = new() {
            marks = new viewport_marks {
                camera = view.Camera.Metric(), paper = kind, pixel = pixel, unit = shown ? apart : print.Pitch.Map(static pitch => (float)pitch.Meters).IfNone(1e-6f),
                least = shown ? 0f : apart, growth = print.Growth, steps = print.Pitch.Bind(_ => print.Steps).Map(static steps => (float)steps).IfNone(float.PositiveInfinity),
                aspect = print.Aspect, sharpness = sharpness, softness = print.Softness, weights = print.Weights.IfNone(view.Working.Luminance),
                tone = new Vector2(print.Tone.Low, print.Tone.High), gamma = print.ToneGamma, ground = view.Working.Linear(print.Paper),
                outline = print.OutlineInk.Map(view.Working.Linear).IfNone(ink), outline_width = Points(print.Outline),
                reach = print.Reach.Map(static reach => (float)reach.Meters).IfNone(float.PositiveInfinity), count = (uint)print.Marks.Count, seed = unchecked((uint)print.Seed),
            },
            rows = pins.Of<viewport_mark>(print.Marks.Map(mark => Row(mark, (float)print.Angle.Radians, mark.Ink.Map(view.Working.Linear).IfNone(ink))).ToArray()),
            sheets = pins.Of<viewport_sheet>(planes.Map(Sheet).ToArray()), sheet_count = (uint)planes.Count, whole = view.Window.Whole(view.Camera.Metric()),
            visible = view.Height.Map(static height => (double)height.Meters).IfNone(0d),
        };
        Place(view.Origin).CopyTo(marking.scene);
        return marking;
    }

    private static viewport_mark Row(SurfaceMark mark, float turn, Vector4 ink) {
        viewport_mark row = new() {
            family = new hatch_family {
                angle = turn + (float)mark.Angle.Radians, origin = mark.Origin, spacing = mark.Spacing, shift = mark.Shift, pen = Points(mark.Pen), wander = mark.Wander, wave = mark.Wave,
                marks = new Stroke_marks {
                    length = mark.Length, width = mark.Width, onset = mark.Onset, full = mark.Full, breaking = mark.Breaking, jitter = mark.Jitter, shortening = mark.Shortening,
                    thinning = mark.Thinning, unevenness = mark.Unevenness, leaning = (float)mark.Leaning.Radians,
                    pressure = new Vector2(mark.Pressure.Start, mark.Pressure.End), taper = new Vector2(mark.Taper.Start, mark.Taper.End),
                },
                dashes = (uint)mark.Dashes.Count,
            },
            ink = ink, material = mark.Material.IfNone((uint)InternalMetalTypes.viewport_every_surface), cut = mark.Cut.IfNone((uint)InternalMetalTypes.viewport_every_surface),
        };
        mark.Dashes.AsSpan().CopyTo(row.family.lengths);
        return row;
    }

    private static viewport_sheet Sheet(ScenePlane plane) {
        (Vector3 across, Vector3 up) = Squared(plane);
        viewport_sheet row = default;
        Place(plane.Origin).CopyTo(row.origin);
        Place((across.X, across.Y, across.Z)).CopyTo(row.across);
        Place((up.X, up.Y, up.Z)).CopyTo(row.up);
        return row;
    }

    private static (Vector3 Across, Vector3 Up) Squared(ScenePlane plane) {
        Vector3 across = Vector3.Normalize(plane.Across);
        return (across, Vector3.Normalize(plane.Up - Vector3.Dot(plane.Up, across) * across));
    }

    private static double[] Place((double X, double Y, double Z) place) => [place.X, place.Y, place.Z];

    private static Vector3 Apart((double X, double Y, double Z) place, (double X, double Y, double Z) from)
        => new((float)(place.X - from.X), (float)(place.Y - from.Y), (float)(place.Z - from.Z));

    private static float Points(UnitsNet.Length length) => (float)length.DtpPoints.ToDouble();

    private static PixelExtent Canvas(ViewSurface view) => view.Window.Map(static held => held.Extent).IfNone(view.Camera.Lens.Extent);

    // --- [ISOLINES]

    internal static Fin<Work> Encode(DrawnIsolines lines, PixelExtent extent)
        => from valid in Fault.Unless(lines.Settings is { Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, BandFill: >= 0f and <= 1f, Range: { Low: var low, High: var high } } settings
                   && lines.Channel.Key is >= 0 and <= 3 && float.IsFinite(settings.Origin) && float.IsFinite(high - low) && low < high && (!settings.Logarithmic || low > 0f),
               ImagingReason.Range, (lines.Settings, lines.Channel))
           from ramp in RampTable.Of(lines.Settings.Ramp, lines.Working)
           select Work.Draw((Lines: lines, Ramp: ramp), extent, Banded);

    private static unsafe IO<Unit> Banded(CommandScope scope, (DrawnIsolines Lines, RampTable Ramp) drawn, MPSImage destination)
        => from numbers in scope.Texture(drawn.Lines.Numbers)
           from page in IO.lift(destination.Dimensions)
           from recorded in scope.Record(nameof(Planners.chart_scaled_plan), pins => Scaled(drawn.Lines, drawn.Ramp, ((uint)numbers.Width, (uint)numbers.Height), page, pins),
               (chart_scaled_role.picture, destination), [
                   (chart_scaled_role.values, drawn.Lines.Numbers), (chart_scaled_role.labels, drawn.Lines.Labels),
                   (chart_scaled_role.tones, drawn.Lines.Relief.Map(static relief => relief.Picture)),
               ])
           select recorded;

    private static unsafe chart_scaled_drawing Scaled(DrawnIsolines lines, RampTable ramp, (uint Columns, uint Rows) cells, PixelExtent page, PinnedMemory pins) {
        Isolines settings = lines.Settings;
        PixelExtent canvas = lines.Canvas.IfNone(page);
        field_knot[] knots = [.. ramp.Samples.Select((color, index) => new field_knot { at = index / float.Max(1f, ramp.Samples.Length - 1f), value = color })];
        (value_scale across, value_scale up) = (ShadingTypes.value_scale_between(0f, cells.Columns), ShadingTypes.value_scale_between(0f, cells.Rows));
        return new() {
            scaled = new chart_scaled {
                frame = new chart_frame { across = across, up = up, extent = new Vector2(page.Width, page.Height), sweep = 1f },
                lattice = new chart_lattice { across = across, up = up, columns = cells.Columns, rows = cells.Rows },
                scale = ShadingTypes.value_scale_between(settings.Range.Low, settings.Range.High) with {
                    origin = settings.Origin,
                    interval = settings.Interval,
                    banding = settings.BandFill,
                    transfer = settings.Logarithmic ? value_transfer.logarithmic : value_transfer.linear,
                },
                lines = new chart_isolines {
                    origin = settings.Origin, interval = settings.Interval, every = settings.IndexEvery, ink = lines.Working.Linear(settings.Ink),
                    widths = new Vector2((float)settings.LineWidth.Pixels(canvas), (float)settings.IndexWidth.Pixels(canvas)),
                },
                colors = new field_response { knots = new field_knot_rows { count = (uint)knots.Length }, blend = field_blend.linear },
                tones = lines.Relief.Map(static relief => new Vector2(relief.Light.Low, relief.Light.High)).IfNone(Vector2.One),
                value = (field_lane)lines.Channel.Key, coverage = field_lane.w,
            },
            knots = pins.Of<field_knot>(knots), knot_count = (nuint)knots.Length,
        };
    }

    // --- [ROLES]

    [Description("What a view shows, in the roles every plan over a surface begins with")]
    private static Seq<(TRole Role, PlannedSource Source)> Seen<TRole>(ViewSurface view) where TRole : unmanaged, Enum
        => Seq((Role: viewport_surface_role.positions, Picture: view.Located ? Some(view.Points) : None), (viewport_surface_role.normals, view.Normals),
                (viewport_surface_role.identities, view.Identities), (viewport_surface_role.depths, view.Located ? None : Some(view.Points)))
            .Map(static row => (Unsafe.BitCast<viewport_surface_role, TRole>(row.Role), new PlannedSource(row.Picture)));
}
