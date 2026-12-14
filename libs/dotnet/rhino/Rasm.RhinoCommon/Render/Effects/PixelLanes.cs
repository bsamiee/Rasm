using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelLanes {
    internal static Fin<Memory2D<float>> Widened(Seq<(Memory2D<float> Native, int Width)> parts)
        => parts switch {
            [{ Native: var native, Width: var width }] when native.Width == 4L * width => native,
            _ => Interleaved(parts),
        };

    internal static Fin<Memory2D<float>> Interleaved(Seq<(Memory2D<float> Native, int Width)> parts)
        => from first in parts.Head.ToFin(Fault.Of(RhinoReason.Missing, parts.Count))
           let height = first.Native.Height
           let width = first.Width
           from aligned in Fault.Unless(
               parts.ForAll(part => (part.Native.Height, part.Width) == (height, width)),
               RhinoReason.Invalid, parts.Map(static part => (part.Native.Height, part.Width)))
           from sized in Fault.Unless((long)width * height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, height))
           let lanes = parts.Bind(static part => toSeq(Enumerable.Range(0, part.Native.Width / part.Width)).Map(offset => new Lane(part.Native, offset, part.Native.Width / part.Width))).Strict()
           from drawn in lanes switch {
               [var red, var green, var blue, var alpha] => Fin.Succ((Red: red, Green: green, Blue: blue, Alpha: alpha)),
               [var red, var green, var blue] => (red, green, blue, Opaque(height)),
               [var grey] => (grey, grey, grey, Opaque(height)),
               _ => Fault.Of(RhinoReason.Unsupported, lanes.Count),
           }
           select Interleaved(drawn.Red, drawn.Green, drawn.Blue, drawn.Alpha, width);

    private static Lane Opaque(int height) => new(new Memory2D<float>([.. Enumerable.Repeat(1f, height)], height, 1), Offset: 0, Step: 0);

    private static Memory2D<float> Interleaved(Lane red, Lane green, Lane blue, Lane alpha, int width) {
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * red.Samples.Height), red.Samples.Height, 4 * width);
        ParallelHelper.For(0, pixels.Height, new Interleaving(red, green, blue, alpha, pixels));
        return pixels;
    }

    private readonly record struct Lane(Memory2D<float> Samples, int Offset, int Step) {
        public ReadOnlySpan<float> Row(int y) => Samples.Span.GetRowSpan(y)[Offset..];
    }

    private readonly struct Interleaving(Lane red, Lane green, Lane blue, Lane alpha, Memory2D<float> pixels) : IAction {
        public void Invoke(int i) {
            Span<Vector4> row = MemoryMarshal.Cast<float, Vector4>(pixels.Span.GetRowSpan(i));
            ReadOnlySpan<float> r = red.Row(i);
            ReadOnlySpan<float> g = green.Row(i);
            ReadOnlySpan<float> b = blue.Row(i);
            ReadOnlySpan<float> a = alpha.Row(i);
            for (int x = 0; x < row.Length; x++)
                row[x] = new Vector4(r[red.Step * x], g[green.Step * x], b[blue.Step * x], a[alpha.Step * x]);
        }
    }
}
