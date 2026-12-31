using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LevelLines(Picture Field, PixelExtent Extent, Seq<float> Levels) {
    public Vector4 Channels { get; init; } = Vector4.UnitX;
    public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    public float Smoothness { get; init; } = 1f;
    public Option<float> Period { get; init; }
    public float LeastLoop { get; init; }
    public Option<Picture> Slopes { get; init; }

    public IO<Seq<(float Level, VectorPath Path)>> Traced(MetalRenderer renderer) => Traced(renderer, [.. Levels.Order()], curves: 1 << 16, paths: 1 << 12);

    private IO<Seq<(float Level, VectorPath Path)>> Traced(MetalRenderer renderer, float[] levels, int curves, int paths) {
        KernelRun run = PlannedOperation.Of(nameof(NativeMethods.vector_contours_plan), pins => Stated(pins, levels, curves, paths),
            [vector_contours_role.paths, vector_contours_role.verbs, vector_contours_role.points, vector_contours_role.levels, vector_contours_role.counts],
            [(vector_contours_role.field, Field), (vector_contours_role.slopes, Slopes)])
            .Run(Extent, version: None, KernelOutput.Rows.Of<vector_path>(paths), KernelOutput.Rows.Of<VectorVerb>(curves + 2 * paths),
                KernelOutput.Rows.Of<Vector2>((Smoothness > 0f ? 3 : 1) * curves + paths), KernelOutput.Rows.Of<uint>(paths), KernelOutput.Rows.Of<vector_contour_counts>(1));
        return from read in renderer.Measured((run.Rows(0).Read<vector_path>(), run.Rows(1).Read<VectorVerb>(), run.Rows(2).Read<Vector2>(), run.Rows(3).Read<uint>(), run.Rows(4).Read<vector_contour_counts>())
                   .Apply(static (paths, verbs, points, places, counts) => (Paths: paths, Verbs: verbs, Points: points, Places: places, Counts: counts)).As())
               let counts = read.Counts.Span[0]
               let needed = (Curves: uint.Max((uint)curves, counts.curve_count), Paths: uint.Max((uint)paths, counts.path_count))
               from known in IO.lift(Fault.Unless(uint.Max(needed.Curves, needed.Paths) <= NativeMethods.vector_curve_limit, MetalReason.Invalid, counts))
               from lines in needed.Curves > curves || needed.Paths > paths
                   ? Traced(renderer, levels, (int)needed.Curves, (int)needed.Paths)
                   : IO.lift(Fault.Unless(counts.path_count <= read.Paths.Length && counts.path_count <= read.Places.Length
                       && counts.verb_count <= read.Verbs.Length && counts.point_count <= read.Points.Length, MetalReason.Invalid, counts))
                       .Map(_ => VectorStrokes.Joined(read.Paths[..(int)counts.path_count], read.Verbs[..(int)counts.verb_count], read.Points[..(int)counts.point_count])
                           .Zip(toSeq(MemoryMarshal.ToEnumerable(read.Places[..(int)counts.path_count])), (path, place) => (Level: levels[place], Path: path)).Strict())
               select lines;
    }

    private unsafe vector_contours Stated(PinnedMemory pins, float[] levels, int curves, int paths)
        => new() {
            frame = Transform, channels = Channels, levels = pins.Of<float>(levels), level_count = (uint)levels.Length, period = Period.IfNone(0f), smoothness = Smoothness,
            curve_capacity = (uint)curves, path_capacity = (uint)paths, least_loop = LeastLoop,
        };
}
