using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Lines of a height picture in its pixel coordinates. Cell gives meters across and down a pixel and Rise the meters per unit of height")]
public sealed record TerrainLines(Picture Heights, PixelExtent Extent, Vector2 Cell, float Rise = 1f) {
    [Description("Strokes spaced in pixels, lit from a direction across, down and above the map")]
    public sealed record Hachures(float Spacing, VectorStroke Stroke, Vector3 Light) {
        [Description("Least share of the width on ground facing the light")] public Fraction Minimum { get; init; }
        [Description("Pixels from joint to joint")] public float Step { get; init; } = 1f;
        [Description("Most steps down the slope")] public int Steps { get; init; } = 64;

        internal Seq<viewport_hachure> Starts(VectorPath path, float level, float fall)
            => path.Placements(Spacing).Map(mark => new viewport_hachure { place = mark.Place, tangent = mark.Tangent, level = level, fall = fall });
    }

    [Description("Lines over the water, numbered from one. First and growth are the distance to the first and the increase between gaps, in meters")]
    public LevelLines Water(float shore, float first, float growth, int count) {
        viewport_water_lines water = new() { cell = Cell, shore = shore, first = first, growth = growth };
        Picture field = PlannedOperation.Of(nameof(Planners.viewport_water_lines_plan), water, viewport_water_role.field, [(viewport_water_role.heights, Heights)])
            .Run(Extent, None, new KernelOutput.Picture(Extent, Channels: 1)).Picture();
        return new(field, Extent, toSeq(Range(1, count)).Map(static number => (float)number));
    }

    [Description("Strokes from contour to contour, descending the stated number of intervals even where levels are unevenly spaced")]
    public IO<VectorDrawing> Downhill(MetalRenderer renderer, Hachures pen, Seq<float> levels, int rings) {
        float[] ordered = [.. levels.Distinct().Order()];
        return rings > 0 && rings < ordered.Length
            ? new LevelLines(Heights, Extent, toSeq(ordered).Skip(rings)).Traced(renderer).Bind(lines =>
                Drawn(renderer, pen, lines.Bind(line => pen.Starts(line.Path, line.Level, line.Level - ordered[System.Array.BinarySearch(ordered, line.Level) - rings]))))
            : IO.fail<VectorDrawing>(Fault.Of(ImagingReason.Range, rings));
    }

    [Description("Strokes across ledges, starting at the height of each placement and descending by the given fall")]
    public IO<VectorDrawing> Across(MetalRenderer renderer, Hachures pen, Seq<VectorPath> ledges, float fall)
        => fall is > 0f and < float.PositiveInfinity ? Drawn(renderer, pen, ledges.Bind(path => pen.Starts(path, float.NaN, fall)))
            : IO.fail<VectorDrawing>(Fault.Of(ImagingReason.Range, fall));

    private IO<VectorDrawing> Drawn(MetalRenderer renderer, Hachures pen, Seq<viewport_hachure> starts) {
        viewport_hachure[] rows = [.. starts];
        viewport_hachures settings = new() { cell = Cell, light = pen.Light, rise = Rise, minimum = (float)pen.Minimum, step = pen.Step, steps = (uint)pen.Steps, count = (uint)rows.Length };
        return rows.Length is 0 ? IO.pure<VectorDrawing>(new VectorDrawing.Group()) : Traced();

        IO<VectorDrawing> Traced() {
            KernelRun run = PlannedOperation.Of(nameof(Planners.viewport_hachures_plan), _ => settings, Seq(viewport_hachure_role.paths, viewport_hachure_role.joints),
                [(viewport_hachure_role.heights, Heights), (viewport_hachure_role.starts, new PlannedSource(KernelRows.Of<viewport_hachure>(rows)))])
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
