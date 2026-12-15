using System.Numerics;
using MathNet.Numerics.Random;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Distributions {
    private const float Slack = 1e-5f;

    public static Figure.Points Dodged(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor radius) {
        float reach = 2f * (float)radius;
        float[] placed = Positions(frame, along, values);
        int[] order = [.. Enumerable.Range(0, placed.Length).OrderBy(index => placed[index])];
        float[] offsets = [.. SuperEnumerable.Scan(order, (Near: Seq<(float At, float Offset)>(), Offset: 0f), (held, index) => {
            float at = placed[index];
            Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
            float offset = Cleared([.. near.Map(other => {
                float clear = MathF.Sqrt(float.Max(0f, reach * reach - (other.At - at) * (other.At - at)));
                return (other.Offset - clear, other.Offset + clear);
            })], Slack * reach);
            return (float.IsFinite(at) ? near.Add((at, offset)) : near, offset);
        }).Skip(1).Select(static held => held.Offset)];
        System.Array.Sort(order, offsets);
        return Spread(frame, along, placed, offsets);
    }

    private static float Cleared((float Low, float High)[] taken, float slack) {
        bool Blocks((float Low, float High) span, float at) => span.Low + slack < at && at < span.High - slack;
        float up = taken.OrderBy(static span => span.Low).Aggregate(0f, (at, span) => Blocks(span, at) ? span.High : at);
        float down = taken.OrderByDescending(static span => span.High).Aggregate(0f, (at, span) => Blocks(span, at) ? span.Low : at);
        return up <= -down ? up : down;
    }

    public static Figure.Points Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values), System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = along.Cross.Of(new Vector2(frame.Box.MidX, frame.Box.MidY));
        return new Figure.Points(frame.Valued([.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).Map(static values => toSeq(values)).IfNone([]));
    }

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) => System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(Vector2.Zero, value))), at => along.Of(at));
}
