using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using SuperLinq;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LineRoom(int Segments, int Samples, int Joints, int Ribbons) {
    private const int Most = 1 << 30;

    internal static LineRoom Of(uint edges) {
        int segments = (int)uint.Clamp(edges / 2u, 1u << 12, 1u << 18);
        return new(segments, 8 * segments, 2 * segments, segments);
    }

    internal Option<LineRoom> Wider(viewport_line_counts counts) {
        double growth = Seq((Segments, counts.segments), (Samples, counts.samples), (Joints, counts.joints), (Ribbons, counts.ribbons)).Map(static row => (double)row.Item2 / row.Item1).Max(0d);
        return growth <= 1d ? None : Some(new LineRoom(Grown(Segments, counts.segments), Grown(Samples, counts.samples), Grown(Joints, counts.joints), Grown(Ribbons, counts.ribbons)));

        int Grown(int held, uint needed) => (int)double.Min(double.Max(held, 1.25d * (needed is 0u ? held * growth : needed)), Most);
    }
}

internal sealed record DrawnLines(
    viewport_line_counts Counts, ReadOnlyMemory<vector_ribbon> Ribbons, ReadOnlyMemory<vector_ribbon_path> Paths, ReadOnlyMemory<vector_joint> Joints) {
    internal (Seq<Vector3> Places, bool Closed) Line(vector_ribbon ribbon) {
        vector_ribbon_path path = Paths.Span[(int)ribbon.path];
        (int first, int count) = ((int)path.first_joint, (int)path.joint_count);
        (int from, int to) = ((int)ribbon.start.piece, (int)ribbon.end.piece);
        bool closed = path.closed is not 0u && ribbon.start is { piece: 0u, share: 0f } && to == count - 1 && ribbon.end.share is 1f;
        Seq<Vector3> between = toSeq(Range(from + 1, to - from)).Map(Joint).Strict();
        return (closed ? Joint(0).Cons(between) : Along(from, ribbon.start.share).Cons(between).Add(Along(to, ribbon.end.share)), closed);

        Vector3 Joint(int at) => Joints.Span[first + at % count].position;

        Vector3 Along(int piece, float share) => Vector3.Lerp(Joint(piece), Joint(piece + 1), share);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ModelDrawing {
    extension(Model model) {
        public IO<VectorDrawing> Drawn(MetalRenderer renderer, Camera camera, ModelLines lines)
            => (from sectioned in IO.lift(Models.Sectioned(model.Section))
                from rows in use(IO.lift(() => ModelRows.Of(renderer, model)))
                from topology in IO.lift(rows.Topology)
                from levels in IO.lift(() => Levels(model, camera, lines))
                let pens = Indexed(lines.Pens)
                let sheet = Sheet(camera)
                from found in topology.Total is (0u, 0u, _) ? IO.pure(new DrawnLines(default, default, default, default))
                    : Found(renderer, model.Seen(camera), rows, topology.Rows, new viewport_lines {
                        section = Models.Cut(model, camera), bodies = (uint)model.Bodies.Count, edges = topology.Total.Edges, triangles = topology.Total.Triangles, vertices = topology.Total.Vertices,
                        pens = (uint)pens.Rows.Length, levels = (uint)levels.Count, crease = (float)lines.Crease.Radians, spacing = lines.Spacing, bias = lines.Bias, steadied = (uint)lines.Steadied,
                        stations = lines.Stations, reach = (float)lines.Reach.Meters,
                        margin = pens.Inks.Bind(static ink => ink.Strokes).Map(stroke => VectorRows.Margin(stroke, camera.Lens.Extent, sheet.Unit, lines.Pixel)).Max(0f),
                    }, pens.Rows, [.. levels])
                select (VectorDrawing)Shown(found, pens.Inks, sheet)).Bracket();
    }

    // --- [FINDING]

    private static unsafe IO<DrawnLines> Found(
        MetalRenderer renderer, ViewSurface view, ModelRows rows, viewport_topology[] topology, viewport_lines settings, viewport_pen[] pens, viewport_level[] levels) {
        Seq<(viewport_drawing_role Role, PlannedSource Source)> sources = [
            .. Surfaces.Seen<viewport_drawing_role>(view with { Normals = None }), (viewport_drawing_role.bodies, rows.Source),
            (viewport_drawing_role.topologies, new PlannedSource(KernelRows.Of(topology))),
        ];
        return Draw(LineRoom.Of(settings.edges));

        IO<DrawnLines> Draw(LineRoom room) {
            KernelRun run = (PlannedOperation.Of(nameof(Planners.viewport_drawing_plan), pins => new viewport_drawing {
                lines = settings with { segments = (uint)room.Segments, samples = (uint)room.Samples, joints = (uint)room.Joints, ribbons = (uint)room.Ribbons },
                pens = pins.Of<viewport_pen>(pens), levels = pins.Of<viewport_level>(levels),
            }, Seq(viewport_drawing_role.counts, viewport_drawing_role.ribbons, viewport_drawing_role.paths, viewport_drawing_role.joints), sources) with { Reached = rows.Reached })
                .Run(view.Camera.Lens.Extent, None, KernelOutput.Rows.Of<viewport_line_counts>(1), KernelOutput.Rows.Of<vector_ribbon>(room.Ribbons),
                    KernelOutput.Rows.Of<vector_ribbon_path>(room.Segments), KernelOutput.Rows.Of<vector_joint>(room.Joints));
            Reading<DrawnLines> reading = (run.Rows(0).Read<viewport_line_counts>(), run.Rows(1).Read<vector_ribbon>(), run.Rows(2).Read<vector_ribbon_path>(), run.Rows(3).Read<vector_joint>())
                .Apply(static (counts, ribbons, paths, joints) => new DrawnLines(counts.Span[0], ribbons, paths, joints)).As();
            return renderer.Measured(reading).Bind(read => room.Wider(read.Counts).Match(
                Some: wider => wider == room ? IO.fail<DrawnLines>(Fault.Of(MetalReason.OutOfMemory, room)) : Draw(wider), None: () => IO.pure(read)));
        }
    }

    private static (viewport_pen[] Rows, Seq<(uint Row, Seq<VectorStroke> Strokes)> Inks) Indexed(Seq<ModelPen> pens) {
        Seq<Option<VectorStroke>> strokes = (pens.Map(static pen => pen.Visible) + pens.Map(static pen => pen.Within) + pens.Map(static pen => pen.Hidden)).Strict();
        return (pens.Map((pen, index) => new viewport_pen {
            kinds = (viewport_line_flags)pen.Kinds, visible = Row(index), within = Row(pens.Count + index), hidden = Row(2 * pens.Count + index),
        }).ToArray(), strokes.Map((stroke, index) => stroke.Map(ink => ((uint)index, pens[index % pens.Count].Beneath.ToSeq().Add(ink)))).Somes().Rev().Strict());

        viewport_pen_stroke Row(int index) {
            int pen = index % pens.Count;
            uint beneath = pens[pen].Beneath.IsSome ? (uint)(strokes.Count + pen) : NativeMethods.viewport_none;
            return new() { stroke = strokes[index].IsSome ? (uint)index : NativeMethods.viewport_none, paint = (uint)index, beneath = beneath, beneath_paint = beneath };
        }
    }

    // --- [LEVELS]

    private static Fin<Seq<viewport_level>> Levels(Model model, Camera camera, ModelLines lines) {
        viewport_level single = new() { interval = float.PositiveInfinity, count = 1u, material = InternalMetalTypes.viewport_every_surface };
        ModelLineKinds kinds = lines.Pens.Fold(ModelLineKinds.None, static (held, pen) => held | pen.Kinds);
        Seq<viewport_level> cuts = kinds.HasFlag(ModelLineKinds.Cut)
            ? toSeq(Range(1, model.Section.Map(static section => section.Planes.Count).IfNone(0))).Map(plane => single with { field = viewport_field.distance, kind = viewport_line_flags.cut, cut = (uint)plane }) : [];
        Seq<viewport_level> contours = kinds.HasFlag(ModelLineKinds.Contour) ? [single with { field = viewport_field.facing, kind = viewport_line_flags.contour }] : [];
        return lines.Levels.Traverse(level => level switch {
            ModelLevel.Height height => Heights(height, Surfaces.Placed(height.Plane, model.Place)),
            ModelLevel.Value value => Repeated(single with { field = viewport_field.attribute, kind = viewport_line_flags.level }, value.Range, value.Interval.Map(static step => (double)step), value.Range.Low),
            ModelLevel.Shade shade => shade.Lamp.From(camera).ToFin(Fault.Of(ImagingReason.Missing, shade.Lamp)).Map(lamp => Seq(single with {
                field = viewport_field.light,
                kind = viewport_line_flags.shade,
                light = lamp.W > 0f ? lamp : new Vector4(Vector3.Normalize(lamp.AsVector3()), 0f),
            })),
        }).As().Map(stated => (cuts + contours + stated.Flatten()).Strict());

        Seq<viewport_level> Heights(ModelLevel.Height height, viewport_plane plane)
            => Repeated(single with { field = viewport_field.distance, kind = viewport_line_flags.level, plane = plane, material = height.Material.IfNone(single.material) },
                model.Bounds.Map(bounds => {
                    Vector3 normal = Vector3.Cross(plane.across, plane.up);
                    float middle = Vector3.Dot(Vector3.Lerp(bounds.Least, bounds.Most, 0.5f) - plane.origin, normal);
                    float half = Vector3.Dot(0.5f * (bounds.Most - bounds.Least), Vector3.Abs(normal));
                    return new LevelRange(middle - half, middle + half);
                }).IfNone(static () => new LevelRange(0f, 0f)), height.Interval.Map(static rise => (double)rise.Meters), alone: 0f);
    }

    private static Seq<viewport_level> Repeated(viewport_level level, LevelRange range, Option<double> interval, float alone)
        => interval.Match(
            Some: rise => {
                const double StepsPerLevel = NativeMethods.viewport_most_steps;
                double first = double.Ceiling(range.Low / rise);
                double count = double.Floor(range.High / rise) - first + 1d;
                return toSeq(Range(0, (int)double.Clamp(double.Ceiling(count / StepsPerLevel), 0d, NativeMethods.viewport_most_levels + 1d))).Map(part => level with {
                    first = (float)((first + part * StepsPerLevel) * rise),
                    interval = (float)rise,
                    count = (uint)double.Min(count - part * StepsPerLevel, StepsPerLevel),
                }).Strict();
            },
            None: () => [level with { first = alone }]);

    // --- [DRAWING]

    private static VectorDrawing.Group Shown(DrawnLines found, Seq<(uint Row, Seq<VectorStroke> Strokes)> inks, (Func<Vector3, Complex> At, UnitsNet.Length Unit) sheet) {
        ILookup<uint, vector_ribbon> strokes = MemoryMarshal.ToEnumerable(found.Ribbons).Take((int)found.Counts.drawn).ToLookup(static ribbon => ribbon.stroke);
        Seq<VectorDrawing> shapes = (from ink in inks
                                     from part in toSeq(strokes[ink.Row].GroupBy(static ribbon => ribbon.identity))
                                     select (VectorDrawing)new VectorDrawing.Shape(new VectorPath(toSeq(part).Choose(ribbon => Path(found.Line(ribbon))).Strict()), ink.Strokes.Map(static stroke => new VectorInk(stroke))) {
                                         Number = Some(part.Key),
                                     }).Strict();
        return new VectorDrawing.Group(shapes) { Unit = Some(sheet.Unit) };

        Option<VectorSubpath> Path((Seq<Vector3> Places, bool Closed) line) {
            Seq<Complex> places = toSeq(line.Places.Map(sheet.At).DistinctUntilChanged()).Strict();
            return places.Count > 1 ? Some(new VectorSubpath(places[0], places.Tail.Map(static place => (VectorSegment)new VectorSegment.Line(place)).Strict(), line.Closed)) : None;
        }
    }

    private static (Func<Vector3, Complex> At, UnitsNet.Length Unit) Sheet(Camera camera) {
        shading_camera_lens lens = camera.Lens.Parameters();
        Matrix4x4 eye = camera.ViewToWorld;
        bool parallel = lens.kind is shading_camera_projection.orthographic;
        double pixel = (double)lens.size.X / lens.width;
        return (place => {
            Vector3 away = place - eye.Translation;
            double depth = parallel ? 1d : -Vector3.Dot(away, eye.Z.AsVector3());
            return new((Vector3.Dot(away, eye.X.AsVector3()) / depth - lens.center.X) / lens.size.X * lens.width + 0.5d * lens.width,
                0.5d * lens.height - (Vector3.Dot(away, eye.Y.AsVector3()) / depth - lens.center.Y) / lens.size.Y * lens.height);
        }, parallel ? UnitsNet.Length.FromMeters(pixel) : VectorDrawing.UserUnit);
    }
}
