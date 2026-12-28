using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Hachures(float Spacing, VectorStroke Stroke, Vector3 Light) {
    public Fraction Minimum { get; init; }
    public float Step { get; init; } = 1f;
    public int Steps { get; init; } = 64;

    internal Seq<viewport_hachure> Starts(VectorPath path, float level, float fall)
        => path.Placements(Spacing).Map(mark => new viewport_hachure { place = mark.Place, tangent = mark.Tangent, level = level, fall = fall });
}

public sealed record TerrainLines(Picture Heights, PixelExtent Extent, Vector2 Cell, float Rise = 1f) {
    public LevelLines Water(float shore, float first, float growth, int count) {
        viewport_water_lines water = new() { cell = Cell, shore = shore, first = first, growth = growth };
        Picture field = PlannedOperation.Of(nameof(Planners.viewport_water_lines_plan), water, viewport_water_role.field, [(viewport_water_role.heights, Heights)])
            .Run(Extent, None, new KernelOutput.Picture(Extent, Channels: 1)).Picture();
        return new(field, Extent, toSeq(Range(1, count)).Map(static number => (float)number));
    }

    public IO<VectorDrawing> Downhill(MetalRenderer renderer, Hachures pen, Seq<float> levels, int rings) {
        float[] ordered = [.. levels.Distinct().Order()];
        return rings > 0 && rings < ordered.Length
            ? new LevelLines(Heights, Extent, toSeq(ordered).Skip(rings)).Traced(renderer).Bind(lines =>
                Drawn(renderer, pen, lines.Bind(line => pen.Starts(line.Path, line.Level, line.Level - ordered[System.Array.BinarySearch(ordered, line.Level) - rings]))))
            : IO.fail<VectorDrawing>(Fault.Of(ImagingReason.Range, rings));
    }

    public IO<VectorDrawing> Across(MetalRenderer renderer, Hachures pen, Seq<VectorPath> ledges, float fall)
        => fall is > 0f and < float.PositiveInfinity ? Drawn(renderer, pen, ledges.Bind(path => pen.Starts(path, float.NaN, fall)))
            : IO.fail<VectorDrawing>(Fault.Of(ImagingReason.Range, fall));

    private IO<VectorDrawing> Drawn(MetalRenderer renderer, Hachures pen, Seq<viewport_hachure> starts) {
        viewport_hachure[] rows = [.. starts];
        viewport_hachures settings = new() { cell = Cell, light = pen.Light, rise = Rise, minimum = (float)pen.Minimum, step = pen.Step, steps = (uint)pen.Steps, count = (uint)rows.Length };
        return rows.Length is 0 ? IO.pure<VectorDrawing>(new VectorDrawing.Group()) : Traced();

        IO<VectorDrawing> Traced() {
            KernelRun run = PlannedOperation.Of(nameof(Planners.viewport_hachures_plan), _ => settings, Seq(viewport_hachure_role.paths, viewport_hachure_role.joints),
                [(viewport_hachure_role.heights, Heights), (viewport_hachure_role.starts, new PlannedSource(KernelRows.Of(rows)))])
                .Run(Extent, None, KernelOutput.Rows.Of<vector_ribbon_path>(rows.Length), KernelOutput.Rows.Of<vector_joint>(checked(rows.Length * (pen.Steps + 1))));
            return renderer.Measured((run.Rows(0).Read<vector_ribbon_path>(), run.Rows(1).Read<vector_joint>()).Apply((paths, joints) =>
                (VectorDrawing)new VectorDrawing.Group(toSeq(MemoryMarshal.ToEnumerable(paths)).Filter(static path => path.joint_count > 1u)
                    .Map<VectorDrawing>(path => Stroke(pen.Stroke, joints.Slice((int)path.first_joint, (int)path.joint_count))).Strict())).As());
        }
    }

    private static VectorDrawing.Shape Stroke(VectorStroke stroke, ReadOnlyMemory<vector_joint> joints) {
        float length = joints.Span[^1].values.X;
        Seq<vector_joint> points = toSeq(MemoryMarshal.ToEnumerable(joints));
        Seq<VectorStation> widths = points.Map(joint => new VectorStation(Fraction.Clamped(joint.values.X / length), joint.width, joint.width)).Strict();
        VectorSubpath line = new(Place(points[0]), points.Tail.Map(static joint => (VectorSegment)new VectorSegment.Line(Place(joint))).Strict(), Closed: false);
        return new VectorDrawing.Shape(new VectorPath(line), new VectorInk(stroke with { Stations = widths }));

        static Complex Place(vector_joint joint) => new(joint.position.X, joint.position.Y);
    }
}
