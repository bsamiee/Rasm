using System.Numerics;
using MathNet.Numerics.Random;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Charts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Distributions {
    internal static Figure Dodged(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor radius) {
        double reach = 2d * (float)radius;
        float[] placed = Positions(frame, along, values);
        return Spread(frame, along, placed, [.. SuperEnumerable.Scan(
                Enumerable.Range(0, placed.Length).OrderBy(index => placed[index]),
                (Near: Seq<(float At, float Offset)>(), Index: 0, Offset: 0f),
                (held, index) => {
                    float at = placed[index];
                    Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
                    float offset = Cleared(from other in near
                                           let apart = (double)at - other.At
                                           let clear = Math.Sqrt((reach - apart) * (reach + apart))
                                           select (Low: other.Offset - clear, High: other.Offset + clear));
                    return (float.IsFinite(at) ? near.Add((at, offset)) : near, index, offset);
                })
            .Skip(1)
            .OrderBy(static held => held.Index)
            .Select(static held => held.Offset)]);
    }

    internal static Figure Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values),
            System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static float Cleared(Seq<(double Low, double High)> taken)
        => toSeq(taken.OrderBy(static span => span.Low))
            .Fold((Active: Option<(double Low, double High)>.None, Blocked: Option<double>.None), static (state, span) => {
                (double low, double high) = state.Active.Match(
                    Some: current => span.Low < current.High ? (current.Low, double.Max(current.High, span.High)) : span,
                    None: () => span);
                return (Some((low, high)), low < 0d && high > 0d ? Some(-double.MinMagnitude(-high, -low)) : state.Blocked);
            }).Blocked.Map(static edge => (float)edge is var at && Math.Abs(at) < Math.Abs(edge)
                ? float.CopySign(float.BitIncrement(float.Abs(at)), at) : at).IfNone(0f);

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = along.Cross.Of(new Vector2(frame.Box.MidX, frame.Box.MidY));
        return new Figure.Points(frame.Valued([.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).IfNone([]));
    }

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) {
        PhysicalAxis cross = along.Cross;
        Vector2 middle = cross.With(Vector2.Zero, frame.Plane.Value(cross, (float)Fraction.Half));
        return System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(middle, value))), at => along.Of(at));
    }
}
