using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Surfaces {
    // --- [SHADING]

    internal static Work Encode(Shading shading, PixelExtent extent) => Work.Draw(shading, extent, Shaded);

    private static unsafe IO<Unit> Shaded(CommandScope scope, Shading shading, MPSImage destination)
        => shading switch {
            Shading.Occlusion pass => Planned(scope, nameof(Planners.viewport_occlusion_plan), _ => Hidden(pass.View, pass.Settings, pass.Period), pass.View,
                ((uint)viewport_occlusion_role.picture, destination), ((uint)viewport_occlusion_role.scene, pass.Scene)),
            Shading.Openness pass => Planned(scope, nameof(Planners.viewport_occlusion_plan), _ => Hidden(pass.View, pass.Settings, pass.Period), pass.View,
                ((uint)viewport_occlusion_role.open, destination)),
            Shading.Bounce pass => Planned(scope, nameof(Planners.viewport_occlusion_plan), _ => Hidden(pass.View, pass.Settings, pass.Period), pass.View,
                ((uint)viewport_occlusion_role.bounced, destination), ((uint)viewport_occlusion_role.light, Some(pass.Light))),
            Shading.Shadow pass => Planned(scope, nameof(Planners.viewport_shadow_plan), _ => Cast(pass), pass.View,
                ((uint)viewport_shadow_role.picture, destination), ((uint)viewport_shadow_role.scene, pass.Scene)),
            Shading.Reflection pass => Planned(scope, nameof(Planners.viewport_reflection_plan), _ => Mirrored(pass), pass.View,
                ((uint)viewport_reflection_role.picture, destination), ((uint)viewport_reflection_role.scene, Some(pass.Scene))),
            Shading.Relief pass => Planned(scope, nameof(Planners.viewport_relief_plan), _ => new viewport_relief {
                camera = pass.View.Camera.Metric(), pixel = 1f, ridge = pass.Settings.Ridge, valley = pass.Settings.Valley, edge = pass.Settings.Depth,
                reach = (float)pass.Settings.Reach.Meters, near_radius = pass.Radii.Near, far_radius = pass.Radii.Far, far_share = pass.Settings.Broad,
            }, pass.View, ((uint)viewport_relief_role.picture, destination), ((uint)viewport_relief_role.color, Some(pass.Scene))),
            Shading.Toned pass => Planned(scope, nameof(Planners.viewport_tone_plan), pins => new viewport_toning {
                table = new viewport_tone_table {
                    camera = pass.View.Camera.Metric(), across = Followed(pass.Across), down = Followed(pass.Down), light = Vector3.Normalize(pass.Light), turn = (float)pass.Turn.Radians,
                    material = pass.Kept, highlight = pass.Highlight, shininess = pass.Shininess, colors = (uint)pass.Materials.Count,
                },
                colors = pins.Of<Vector4>(pass.Materials.ToArray()),
            }, pass.View, ((uint)viewport_tone_role.picture, destination), ((uint)viewport_tone_role.table, pass.Table), ((uint)viewport_tone_role.color, pass.Color),
                ((uint)viewport_tone_role.measure, pass.Measure), ((uint)viewport_tone_role.tint, pass.Tint)),
            Shading.Measured pass => Planned(scope, nameof(Planners.viewport_measure_plan), pins => Read(pass, pins), pass.View,
                ((uint)viewport_measure_role.picture, destination), ((uint)viewport_measure_role.scene, pass.Reading is SurfaceReading.Hidden hidden ? Some(hidden.Scene) : None)),
            Shading.Fitted pass => Planned(scope, nameof(Planners.viewport_normal_plan),
                _ => new viewport_normal_fit { camera = pass.View.Camera.Metric(), reach = (float)pass.Reach.Meters, samples = (uint)pass.Samples }, pass.View,
                ((uint)viewport_normal_role.picture, destination)),
        };

    private static viewport_occlusion Hidden(ViewSurface view, AmbientOcclusion settings, uint period)
        => new() {
            camera = view.Camera.Metric(),
            occlusion = new metal_occlusion_parameters {
                radius = (float)settings.Radius.Meters, thickness = (float)settings.Thickness.Meters, power = settings.Strength,
                slices = (uint)settings.Slices, steps = (uint)settings.Steps, seed = unchecked((uint)settings.Seed), frame = period,
            },
            filter = new metal_occlusion_filter { smoothing = (float)settings.Smoothing.Meters, normal_power = settings.NormalPower, stride = (uint)settings.FilterStride },
        };

    private static viewport_shadow Cast(Shading.Shadow pass) {
        SunShadow settings = pass.Settings;
        return new() {
            camera = pass.View.Camera.Metric(),
            contact = new metal_contact_parameters {
                bias = (float)settings.Bias.Meters, thickness = (float)settings.Thickness.Meters, growth = settings.Growth, soft = new Vector2(settings.Softness.Near, settings.Softness.Far),
                clearance = settings.Clearance, fade = settings.Fade, steps = (uint)settings.Steps,
            },
            sun = Vector3.Normalize(pass.Sun), sun_cosine = float.Cos((float)settings.Radius.Radians), up = settings.Up == Vector3.Zero ? Vector3.Zero : Vector3.Normalize(settings.Up),
            reach = (float)settings.Reach.Meters, lift = (float)settings.Bias.Meters, strength = settings.Strength, grazing = settings.Grazing,
            samples = (uint)settings.Samples, seed = unchecked((uint)settings.Seed), frame = pass.Period,
        };
    }

    private static viewport_reflection Mirrored(Shading.Reflection pass) {
        SurfaceReflection settings = pass.Settings;
        return new() {
            camera = pass.View.Camera.Metric(), plane = settings.Mirror.Map(Facing).IfNone(default(viewport_plane)), environment = pass.Surroundings,
            reach = (float)settings.Reach.Meters, thickness = (float)settings.Thickness.Meters, steps = settings.Steps, reflectance = settings.Reflectance,
            tolerance = settings.Mirror.Map(static mirror => (float)mirror.Tolerance.Meters).IfNone(float.PositiveInfinity), lift = (float)settings.Bias.Meters,
            roughness = settings.Roughness, edge_fade = settings.EdgeFade, distance_fade = settings.DistanceFade,
            alignment = settings.Mirror.Map(static mirror => float.Cos((float)mirror.Turned.Radians)).IfNone(0f),
        };
    }

    private static viewport_plane Facing(MirrorPlane mirror) {
        Vector3 normal = Vector3.Normalize(mirror.Normal);
        Vector3 across = Vector3.Normalize(Vector3.Cross(float.Abs(normal.Z) < 0.9f ? Vector3.UnitZ : Vector3.UnitX, normal));
        return new() { origin = mirror.Origin, across = across, up = Vector3.Cross(normal, across) };
    }

    private static viewport_tone_axis Followed(ToneAxis axis) => new() { tone = axis.Tone.Code(), range = new Vector2(axis.Range.Low, axis.Range.High) };

    private static unsafe viewport_measuring Read(Shading.Measured pass, PinnedMemory pins) {
        viewport_measure measure = new() { camera = pass.View.Camera.Metric() };
        return pass.Reading switch {
            SurfaceReading.Slope(var up) => Alone(measure with { reading = viewport_reading.angle, axis = Vector3.Normalize(up) }),
            SurfaceReading.Heading(var up, var north) => Alone(measure with {
                reading = viewport_reading.heading,
                axis = Vector3.Normalize(up),
                north = Vector3.Normalize(north - Vector3.Dot(north, up) / up.LengthSquared() * up),
            }),
            SurfaceReading.Mirrored(var toward) => Alone(measure with { reading = viewport_reading.reflection, axis = Vector3.Normalize(toward) }),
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
        };

        static viewport_measuring Alone(viewport_measure read) => new() { measure = read };
    }

    // --- [DRAFTING]

    internal static Fin<Work> Encode(Drafting drafting, PixelExtent extent)
        => drafting switch {
            Drafting.SurfaceMarks marks => Fault.Unless(marks.Marks.ForAll(static mark => mark.Lines.Dashes.Count <= (int)ShadingTypes.hatch_most_dashes), ImagingReason.Range, marks.Marks)
                .Map(_ => Work.Draw(marks, extent, Marked)),
            Drafting.Bands { Contours: var contours } bands => Fault.Unless(contours is { Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, BandFill: >= 0f and <= 1f }
                    && bands.LineWidth is >= 0f and <= float.MaxValue && bands.IndexWidth is >= 0f and <= float.MaxValue && bands.Channel.Key is >= 0 and <= 3 && float.IsFinite(contours.Origin)
                    && float.IsFinite(contours.Range.High - contours.Range.Low) && contours.Range.Low < contours.Range.High && (!contours.Logarithmic || contours.Range.Low > 0f),
                    ImagingReason.Range, (contours, bands.Channel))
                .Map(_ => Work.Draw(bands, extent, Banded)),
        };

    private static unsafe IO<Unit> Marked(CommandScope scope, Drafting.SurfaceMarks drawn, MPSImage destination)
        => Planned(scope, nameof(Planners.viewport_mark_plan), pins => Laid(drawn, pins), drawn.View, ((uint)viewport_mark_role.picture, destination),
            ((uint)viewport_mark_role.tone, drawn.Tone.Map(static tone => tone.Picture)));

    private static unsafe viewport_marking Laid(Drafting.SurfaceMarks drawn, PinnedMemory pins) {
        MarkPaper paper = drawn.Paper;
        (viewport_paper kind, Seq<MarkSheet> sheets, float sharpness) = paper switch {
            MarkPaper.Model { Cuts.IsEmpty: true } model => (viewport_paper.model, Seq(model.Sheet), model.Sharpness),
            MarkPaper.Model model => (viewport_paper.cut, model.Sheet.Cons(model.Cuts), model.Sharpness),
            MarkPaper.Plane plane => (viewport_paper.plane, Seq(plane.Sheet), 0f),
            MarkPaper.Ground ground => (viewport_paper.ground, Seq(ground.Sheet), 0f),
            MarkPaper.Screen => (viewport_paper.screen, Seq<MarkSheet>(), 0f),
        };
        viewport_marking marking = new() {
            marks = new viewport_marks {
                camera = drawn.View.Camera.Metric(), paper = kind, pixel = paper.Pixel, unit = paper.Unit, least = paper.Least, growth = paper.Growth,
                steps = paper.Steps.Map(static steps => (float)steps).IfNone(float.PositiveInfinity), aspect = paper.Aspect, sharpness = sharpness, softness = paper.Softness,
                weights = drawn.Tone.Map(static tone => tone.Weights).IfNone(Vector3.UnitX), tone = drawn.Tone.Map(static tone => new Vector2(tone.Range.Low, tone.Range.High)).IfNone(Vector2.UnitY),
                gamma = drawn.Gamma, ground = drawn.Ground, outline = drawn.Outline.Map(static line => line.Color).IfNone(Vector4.Zero),
                outline_width = drawn.Outline.Map(static line => line.Width).IfNone(0f), reach = drawn.Reach.Map(static reach => (float)reach.Meters).IfNone(float.PositiveInfinity),
                count = (uint)drawn.Marks.Count, seed = drawn.Seed,
            },
            rows = pins.Of<viewport_mark>(drawn.Marks.Map(Row).ToArray()), sheets = pins.Of<viewport_sheet>(sheets.Map(Sheet).ToArray()), sheet_count = (uint)sheets.Count,
            visible = paper.Visible.Map(static height => (double)height.Meters).IfNone(0d),
        };
        Place(paper.Scene).CopyTo(marking.scene);
        return marking;
    }

    private static double[] Place((double X, double Y, double Z) place) => [place.X, place.Y, place.Z];

    private static viewport_sheet Sheet(MarkSheet sheet) {
        Vector3 across = Vector3.Normalize(sheet.Across);
        Vector3 up = Vector3.Normalize(sheet.Up - Vector3.Dot(sheet.Up, across) * across);
        viewport_sheet row = default;
        Place(sheet.Origin).CopyTo(row.origin);
        Place((across.X, across.Y, across.Z)).CopyTo(row.across);
        Place((up.X, up.Y, up.Z)).CopyTo(row.up);
        return row;
    }

    private static viewport_mark Row(SurfaceMark mark) {
        HatchLines lines = mark.Lines;
        viewport_mark row = new() {
            family = new hatch_family {
                angle = (float)lines.Angle.Radians, origin = lines.Origin, spacing = lines.Spacing, shift = lines.Shift, pen = lines.Pen, wander = lines.Wander, wave = lines.Wave,
                marks = new Stroke_marks {
                    length = lines.Length, width = lines.Width, onset = lines.Onset, full = lines.Full, breaking = lines.Breaking, jitter = lines.Jitter, shortening = lines.Shortening,
                    thinning = lines.Thinning, unevenness = lines.Unevenness, leaning = (float)lines.Leaning.Radians, pressure = lines.Pressure, taper = lines.Taper,
                },
                dashes = (uint)lines.Dashes.Count,
            },
            ink = mark.Ink, material = mark.Material.IfNone((uint)InternalMetalTypes.viewport_every_surface), cut = mark.Cut.IfNone((uint)InternalMetalTypes.viewport_every_surface),
        };
        lines.Dashes.AsSpan().CopyTo(row.family.lengths);
        return row;
    }

    private static unsafe IO<Unit> Banded(CommandScope scope, Drafting.Bands bands, MPSImage destination)
        => from scalar in scope.Texture(bands.Scalar)
           from page in IO.lift(destination.Dimensions)
           from drawn in Planned(scope, nameof(Planners.chart_scaled_plan), pins => Scaled(bands, ((uint)scalar.Width, (uint)scalar.Height), page, pins), None, ((uint)chart_scaled_role.picture, destination),
               ((uint)chart_scaled_role.values, Some(bands.Scalar)), ((uint)chart_scaled_role.labels, bands.LabelMask), ((uint)chart_scaled_role.tones, bands.Relief.Map(static relief => relief.Picture)))
           select drawn;

    private static unsafe chart_scaled_drawing Scaled(Drafting.Bands bands, (uint Columns, uint Rows) cells, PixelExtent page, PinnedMemory pins) {
        Isolines contours = bands.Contours;
        field_knot[] knots = [.. bands.Ramp.Samples.Select((color, index) => new field_knot { at = index / float.Max(1f, bands.Ramp.Samples.Length - 1f), value = color })];
        (value_scale across, value_scale up) = (ShadingTypes.value_scale_between(0f, cells.Columns), ShadingTypes.value_scale_between(0f, cells.Rows));
        return new() {
            scaled = new chart_scaled {
                frame = new chart_frame { across = across, up = up, extent = new Vector2(page.Width, page.Height), sweep = 1f },
                lattice = new chart_lattice { across = across, up = up, columns = cells.Columns, rows = cells.Rows },
                scale = ShadingTypes.value_scale_between(contours.Range.Low, contours.Range.High) with {
                    origin = contours.Origin,
                    interval = contours.Interval,
                    banding = contours.BandFill,
                    transfer = contours.Logarithmic ? value_transfer.logarithmic : value_transfer.linear,
                },
                lines = new chart_isolines {
                    origin = contours.Origin, interval = contours.Interval, every = contours.IndexEvery, widths = new Vector2(bands.LineWidth, bands.IndexWidth), ink = bands.Ink,
                },
                colors = new field_response { knots = new field_knot_rows { count = (uint)knots.Length }, blend = field_blend.linear },
                tones = bands.Relief.Map(static relief => new Vector2(relief.Light.Low, relief.Light.High)).IfNone(Vector2.One),
                value = (field_lane)bands.Channel.Key, coverage = field_lane.w,
            },
            knots = pins.Of<field_knot>(knots), knot_count = (nuint)knots.Length,
        };
    }

    // --- [PLANS]

    private static unsafe IO<Unit> Planned<T>(
        CommandScope scope, string planner, Func<PinnedMemory, T> record, Option<ViewSurface> view, (uint Role, MPSImage Image) written, params Seq<(uint Role, Option<Picture> Picture)> read)
        where T : unmanaged
        => from extent in IO.lift(written.Image.Dimensions)
           from held in (view.ToSeq().Bind(static held => Seen(held)) + read).MapM(row => row.Picture.Traverse(scope.Texture).As().Map(texture => (row.Role, Texture: texture)))
           from drawn in scope.Record([
               new PlannedOperation(BundledNativeLibrary.Export(planner), pins => (nint)pins.Of<T>(new[] { record(pins) }), extent, [
                   .. held.Choose(static row => row.Texture.Map(texture => new PlannedResource(row.Role, Some<IMTLResource>(texture), Filled: true))),
                   new PlannedResource(written.Role, Some<IMTLResource>(written.Image.Texture), Filled: false),
               ]) { Wanted = 1UL << (int)written.Role },
           ], planner)
           select unit;

    private static Seq<(uint Role, Option<Picture> Picture)> Seen(ViewSurface view)
        => [((uint)viewport_surface_role.positions, Some(view.Positions)), ((uint)viewport_surface_role.normals, view.Normals), ((uint)viewport_surface_role.identities, view.Identities)];
}
