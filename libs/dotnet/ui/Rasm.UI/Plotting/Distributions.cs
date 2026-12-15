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
        return Spread(frame, along, placed, [.. SuperEnumerable.Scan(
                Enumerable.Range(0, placed.Length).OrderBy(index => placed[index]),
                (Near: Seq<(float At, float Offset)>(), Index: 0, Offset: 0f),
                (held, index) => {
                    float at = placed[index];
                    Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
                    float offset = Cleared(from other in near
                                           let clear = MathF.Sqrt(float.Max(0f, reach * reach - (other.At - at) * (other.At - at)))
                                           select (Low: other.Offset - clear, High: other.Offset + clear), Slack * reach);
                    return (float.IsFinite(at) ? near.Add((at, offset)) : near, index, offset);
                })
            .Skip(1)
            .OrderBy(static held => held.Index)
            .Select(static held => held.Offset)]);
    }

    public static Figure.Points Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values), System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static float Cleared(Seq<(float Low, float High)> taken, float slack)
        => -float.MinMagnitude(
            -taken.OrderBy(static span => span.Low).Aggregate(0f, (at, span) => Blocks(span, at, slack) ? span.High : at),
            -taken.OrderByDescending(static span => span.High).Aggregate(0f, (at, span) => Blocks(span, at, slack) ? span.Low : at));

    private static bool Blocks((float Low, float High) span, float at, float slack) => span.Low + slack < at && at < span.High - slack;

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = along.Cross.Of(new Vector2(frame.Box.MidX, frame.Box.MidY));
        return new Figure.Points(frame.Valued([.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).Map(static values => toSeq(values)).IfNone([]));
    }

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) => System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(Vector2.Zero, value))), at => along.Of(at));
}
