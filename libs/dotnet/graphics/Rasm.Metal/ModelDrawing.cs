using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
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

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Rows there is room for while lines are found")]
internal sealed record LineRoom(int Segments, int Samples, int Joints, int Ribbons) {
    private const int Most = 1 << 30;

    internal static LineRoom Of(uint edges) {
        int segments = (int)uint.Clamp(edges / 2u, 1u << 12, 1u << 18);
        return new(segments, 8 * segments, 2 * segments, segments);
    }

    [Description("Larger room where rows went without. Past the first that did, those after it are not counted and grow alike")]
    internal Option<LineRoom> Wider(viewport_line_counts counts) {
        double growth = Seq((Segments, counts.segments), (Samples, counts.samples), (Joints, counts.joints), (Ribbons, counts.ribbons)).Map(static row => (double)row.Item2 / row.Item1).Max(0d);
        return growth <= 1d ? None : Some(new LineRoom(Grown(Segments, counts.segments), Grown(Samples, counts.samples), Grown(Joints, counts.joints), Grown(Ribbons, counts.ribbons)));

        int Grown(int held, uint needed) => (int)double.Min(double.Max(held, 1.25d * (needed is 0u ? held * growth : needed)), Most);
    }
}

internal sealed record DrawnLines(
    viewport_line_counts Counts, ReadOnlyMemory<vector_ribbon> Ribbons, ReadOnlyMemory<vector_ribbon_path> Paths, ReadOnlyMemory<vector_joint> Joints) {
    [Description("The places of a stretch in view or hidden, and whether it goes all the way round")]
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
    private const int Sights = 3;

    extension(Model model) {
        [Description("""
            The lines of the model as a camera sees them, by pen and with what is hidden parted from what is in view, as a drawing for a picture, a sheet, a mask or a tool.
            One unit is a pixel of the camera, which measures what it shows in a parallel view, so a VectorView with a scale of 0.01 lays it on a sheet at 1:100.
            In perspective a unit is 1/96 inch, and the drawing lies over the picture of the view as it is. Each shape has the number of its object
            """)]
        public IO<VectorDrawing> Drawn(MetalRenderer renderer, Camera camera, ModelLines lines)
            => (from sectioned in IO.lift(Models.Sectioned(model.Section))
                from rows in use(IO.lift(() => ModelRows.Of(renderer, model)))
                from topology in IO.lift(rows.Topology)
                from levels in IO.lift(() => Levels(model, camera, lines))
                let view = model.Seen(camera)
                from found in topology.Total is (0u, 0u, _) ? IO.pure(new DrawnLines(default, default, default, default))
                    : Found(renderer, room => Run(view, rows, topology.Rows, Settings(model, camera, lines, topology.Total, room), lines, levels, room), LineRoom.Of(topology.Total.Edges))
                select Shown(found, lines, camera)).Bracket();
    }

    // --- [FINDING]

    private static IO<DrawnLines> Found(MetalRenderer renderer, Func<LineRoom, KernelRun> run, LineRoom room)
        => renderer.Measured(Read(run(room))).Bind(read => room.Wider(read.Counts).Match(
            Some: wider => wider == room ? IO.fail<DrawnLines>(Fault.Of(MetalReason.OutOfMemory, room)) : Found(renderer, run, wider), None: () => IO.pure(read)));

    private static Reading<DrawnLines> Read(KernelRun run)
        => (run.Rows(0).Read<viewport_line_counts>(), run.Rows(1).Read<vector_ribbon>(), run.Rows(2).Read<vector_ribbon_path>(), run.Rows(3).Read<vector_joint>())
            .Apply(static (counts, ribbons, paths, joints) => new DrawnLines(counts.Span[0], ribbons, paths, joints)).As();

    private static unsafe KernelRun Run(
        ViewSurface view, ModelRows rows, viewport_topology[] topology, viewport_lines settings, ModelLines lines, Seq<viewport_level> levels, LineRoom room)
        => (PlannedOperation.Of(nameof(Planners.viewport_drawing_plan), pins => new viewport_drawing {
            lines = settings with { levels = (uint)levels.Count }, pens = pins.Of<viewport_pen>(lines.Pens.Map(Pen).ToArray()), levels = pins.Of<viewport_level>(levels.ToArray()),
        }, Seq(viewport_drawing_role.counts, viewport_drawing_role.ribbons, viewport_drawing_role.paths, viewport_drawing_role.joints), [
            .. Surfaces.Seen<viewport_drawing_role>(view with { Normals = None }), (viewport_drawing_role.bodies, new PlannedSource(KernelRows.Of<viewport_body>(rows.Bodies))),
            (viewport_drawing_role.topologies, new PlannedSource(KernelRows.Of<viewport_topology>(topology))),
        ]) with { Reached = rows.Reached }).Run(view.Camera.Lens.Extent, None, KernelOutput.Rows.Of<viewport_line_counts>(1), KernelOutput.Rows.Of<vector_ribbon>(room.Ribbons),
            KernelOutput.Rows.Of<vector_ribbon_path>(room.Segments), KernelOutput.Rows.Of<vector_joint>(room.Joints));

    private static viewport_lines Settings(Model model, Camera camera, ModelLines lines, (uint Edges, uint Triangles, uint Vertices) total, LineRoom room)
        => new() {
            section = Models.Cut(model, camera), bodies = (uint)model.Bodies.Count, edges = total.Edges, triangles = total.Triangles, vertices = total.Vertices, pens = (uint)lines.Pens.Count,
            segments = (uint)room.Segments, samples = (uint)room.Samples, joints = (uint)room.Joints, ribbons = (uint)room.Ribbons, crease = (float)lines.Crease.Radians, spacing = lines.Spacing,
            margin = 2f + (float)lines.Pens.Bind(static pen => Seq(pen.Visible, pen.Hidden, pen.Within).Somes()).Map(static stroke => (stroke.Width / VectorDrawing.UserUnit).ToDouble()).Max(0d),
            bias = lines.Bias, steadied = (uint)lines.Steadied,
        };

    [Description("Strokes of a pen numbered by its place, those in view, hidden and within one after another")]
    private static viewport_pen Pen(ModelPen pen, int place) {
        return new() { kinds = (viewport_line_flags)pen.Kinds, visible = Row(pen.Visible, 0), hidden = Row(pen.Hidden, 1), within = Row(pen.Within, 2) };

        viewport_pen_stroke Row(Option<VectorStroke> stroke, int sight)
            => new() { stroke = stroke.Map(_ => (uint)(Sights * place + sight)).IfNone(NativeMethods.viewport_none), beneath = NativeMethods.viewport_none, beneath_paint = NativeMethods.viewport_none };
    }

    // --- [LEVELS]

    private static Fin<Seq<viewport_level>> Levels(Model model, Camera camera, ModelLines lines) {
        viewport_level single = new() { interval = float.PositiveInfinity, count = 1u, material = (uint)InternalMetalTypes.viewport_every_surface };
        ModelLineKinds kinds = lines.Pens.Fold(ModelLineKinds.None, static (held, pen) => held | pen.Kinds);
        Seq<viewport_level> cuts = kinds.HasFlag(ModelLineKinds.Cut)
            ? toSeq(Range(1, model.Section.Map(static section => section.Planes.Count).IfNone(0))).Map(plane => single with { field = viewport_field.distance, kind = viewport_line_flags.cut, cut = (uint)plane }) : [];
        Seq<viewport_level> contours = kinds.HasFlag(ModelLineKinds.Contour) ? [single with { field = viewport_field.facing, kind = viewport_line_flags.contour }] : [];
        return lines.Levels.Traverse(level => level switch {
            ModelLevel.Height height => Fin.Succ(Repeated(
                single with { field = viewport_field.distance, kind = viewport_line_flags.level, plane = Surfaces.Placed(height.Plane, model.Place), material = height.Material.IfNone(single.material) },
                Span(model, Surfaces.Placed(height.Plane, model.Place)), height.Interval.Map(static rise => (double)rise.Meters), alone: 0f)),
            ModelLevel.Value value => Repeated(single with { field = viewport_field.attribute, kind = viewport_line_flags.level }, value.Range, value.Interval.Map(static step => (double)step), value.Range.Low),
            ModelLevel.Shade shade => shade.Lamp.From(camera).ToFin(Fault.Of(ImagingReason.Missing, shade.Lamp)).Map(lamp => Seq(single with {
                field = viewport_field.light,
                kind = viewport_line_flags.shade,
                light = lamp.W > 0f ? lamp : new Vector4(Vector3.Normalize(lamp.AsVector3()), 0f),
            })),
        }).As().Map(stated => (cuts + contours + stated.Flatten()).Strict());
    }

    [Description("Multiples of an interval within a range, in as many levels as they take at the most lines one can draw, or one line alone")]
    private static Seq<viewport_level> Repeated(viewport_level level, LevelRange range, Option<double> interval, float alone)
        => interval.Match(
            Some: rise => {
                double most = NativeMethods.viewport_most_steps;
                double first = double.Ceiling(range.Low / rise);
                double count = double.Floor(range.High / rise) - first + 1d;
                return toSeq(Range(0, (int)double.Clamp(double.Ceiling(count / most), 0d, NativeMethods.viewport_most_levels + 1d))).Map(part => level with {
                    first = (float)((first + part * most) * rise),
                    interval = (float)rise,
                    count = (uint)double.Min(count - part * most, most),
                }).Strict();
            },
            None: () => [level with { first = alone }]);

    [Description("Least and greatest height of a model over a plane")]
    private static LevelRange Span(Model model, viewport_plane plane)
        => model.Bounds.Map(bounds => {
            Vector3 normal = Vector3.Cross(plane.across, plane.up);
            float middle = Vector3.Dot(Vector3.Lerp(bounds.Least, bounds.Most, 0.5f) - plane.origin, normal);
            float half = Vector3.Dot(0.5f * (bounds.Most - bounds.Least), Vector3.Abs(normal));
            return new LevelRange(middle - half, middle + half);
        }).IfNone(static () => new LevelRange(0f, 0f));

    // --- [DRAWING]

    [Description("Hidden lines lie under the others and the first pen on top")]
    private static VectorDrawing Shown(DrawnLines found, ModelLines lines, Camera camera) {
        (Func<Vector3, Complex> at, UnitsNet.Length unit) = Sheet(camera);
        ILookup<uint, vector_ribbon> strokes = MemoryMarshal.ToEnumerable(found.Ribbons).Take((int)found.Counts.drawn).ToLookup(static ribbon => ribbon.stroke);
        Seq<(Func<ModelPen, Option<VectorStroke>> Stroke, int Row)> sights = [(static pen => pen.Hidden, 1), (static pen => pen.Within, 2), (static pen => pen.Visible, 0)];
        Seq<VectorDrawing> shapes = (from sight in sights
                                     from pen in lines.Pens.Map(static (pen, place) => (Pen: pen, Place: place)).Rev()
                                     from stroke in sight.Stroke(pen.Pen).ToSeq()
                                     from part in toSeq(strokes[(uint)(Sights * pen.Place + sight.Row)].GroupBy(static ribbon => ribbon.identity))
                                     select (VectorDrawing)new VectorDrawing.Shape(new VectorPath(toSeq(part).Choose(ribbon => Path(found.Line(ribbon))).Strict()), new VectorInk(stroke)) {
                                         Number = Some(part.Key),
                                     }).Strict();
        return new VectorDrawing.Group(shapes) { Unit = Some(unit) };

        Option<VectorSubpath> Path((Seq<Vector3> Places, bool Closed) line) {
            Seq<Complex> places = line.Places.Map(at).Fold(Seq<Complex>(), static (held, place) => held.Last == Some(place) ? held : held.Add(place));
            return places.Count > 1 ? Some(new VectorSubpath(places[0], places.Tail.Map(static place => (VectorSegment)new VectorSegment.Line(place)).Strict(), line.Closed)) : None;
        }
    }

    [Description("Pixels a camera shows a place at, from its top left corner, and the length one of them measures")]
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
