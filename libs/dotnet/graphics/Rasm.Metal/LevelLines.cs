using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Lines on which a picture takes a value, as paths to draw, cut or print again: the outline of a mask at 0.5, the contours of a height, the edge of a scanned drawing")]
public sealed record LevelLines(Picture Field, PixelExtent Extent, Seq<float> Levels) {
    [Description("Share of each channel in the value that is traced")] public Vector4 Channels { get; init; } = Vector4.UnitX;
    [Description("Pixels of the picture to units of the paths")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    [Description("Straight lines at 0, curves along the level at 1")] public float Smoothness { get; init; } = 1f;
    [Description("Values this far apart are the same, as those of an angle. None where all differ")] public Option<float> Period { get; init; }
    [Description("Length in units of the paths under which a closed line is left out, as the outline of a speck")] public float LeastLoop { get; init; }
    [Description("Change of the value to the next pixel, on the right in red and below in green, where the values are rows solved along a form")] public Option<Picture> Slopes { get; init; }

    [Description("Each line with its value, the higher values on its right. A line that meets the border of the picture or a pixel without a finite value ends there")]
    public IO<Seq<(float Level, VectorPath Path)>> Traced(MetalRenderer renderer) => Traced(renderer, [.. Levels.Order()], curves: 1 << 16, paths: 1 << 12);

    private IO<Seq<(float Level, VectorPath Path)>> Traced(MetalRenderer renderer, float[] levels, int curves, int paths) {
        KernelRun run = new(new KernelPlan(typeof(LevelLines).Assembly, BundledNativeLibrary.Export(nameof(NativeMethods.vector_contours_plan)), Extent, PlannedRun.Pinned(pins => Stated(pins, levels, curves, paths))) {
            Reads = [((uint)vector_contours_role.field, Field), .. Slopes.Map(static slopes => ((uint)vector_contours_role.slopes, (KernelResource)slopes)).ToSeq()],
            Writes = [(uint)vector_contours_role.paths, (uint)vector_contours_role.verbs, (uint)vector_contours_role.points, (uint)vector_contours_role.levels, (uint)vector_contours_role.counts],
        }, KernelOutput.Rows.Of<vector_path>(paths), KernelOutput.Rows.Of<vector_verb>(curves + 2 * paths), KernelOutput.Rows.Of<Vector2>((Smoothness > 0f ? 3 : 1) * curves + paths),
            KernelOutput.Rows.Of<uint>(paths), KernelOutput.Rows.Of<vector_contour_counts>(1));
        return from read in renderer.Measured((run.Rows(0).Read<vector_path>(), run.Rows(1).Read<vector_verb>(), run.Rows(2).Read<Vector2>(), run.Rows(3).Read<uint>(), run.Rows(4).Read<vector_contour_counts>())
                   .Apply(static (paths, verbs, points, places, counts) => (Paths: paths, Verbs: verbs, Points: points, Places: places, Counts: counts)).As())
               let counts = read.Counts.Span[0]
               from lines in counts.curve_count <= curves && counts.path_count <= paths
                   ? IO.pure(Joined(read.Paths[..(int)counts.path_count], read.Verbs[..(int)counts.verb_count], read.Points).Zip(toSeq(read.Places.ToArray()), (path, place) => (Level: levels[place], Path: path)).Strict())
                   : Traced(renderer, levels, int.CreateSaturating(uint.Max((uint)curves, counts.curve_count)), int.CreateSaturating(uint.Max((uint)paths, counts.path_count)))
               select lines;
    }

    private unsafe vector_contours Stated(PinnedMemory pins, float[] levels, int curves, int paths)
        => new() {
            frame = Transform, channels = Channels, levels = pins.Of<float>(levels), level_count = (uint)levels.Length, period = Period.IfNone(0f), smoothness = Smoothness,
            curve_capacity = (uint)curves, path_capacity = (uint)paths, least_loop = LeastLoop,
        };

    private static Seq<VectorPath> Joined(ReadOnlyMemory<vector_path> paths, ReadOnlyMemory<vector_verb> verbs, ReadOnlyMemory<Vector2> points) {
        int[] firsts = [.. toSeq(paths.ToArray()).Scan(0, static (sum, path) => sum + (int)path.verb_count)];
        int[] places = [.. toSeq(verbs.ToArray()).Scan(0, static (sum, verb) => sum + verb switch { vector_verb.close => 0, vector_verb.cubic => 3, vector_verb.quadratic or vector_verb.conic => 2, vector_verb.move or vector_verb.line => 1 })];
        return toSeq(firsts.Zip(firsts.Skip(1))).Map(row => new VectorPath(new VectorSubpath(At(places[row.First]),
            toSeq(Enumerable.Range(row.First + 1, row.Second - row.First - 1)).Choose(Segment).Strict(), Closed: verbs.Span[row.Second - 1] is vector_verb.close))).Strict();

        Complex At(int place) => new(points.Span[place].X, points.Span[place].Y);

        Option<VectorSegment> Segment(int step)
            => verbs.Span[step] switch {
                vector_verb.line => new VectorSegment.Line(At(places[step])),
                vector_verb.cubic => new VectorSegment.Cubic(At(places[step]), At(places[step] + 1), At(places[step] + 2)),
                vector_verb.move or vector_verb.quadratic or vector_verb.conic or vector_verb.close => None,
            };
    }
}
