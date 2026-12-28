using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DepthCue {
    private DepthCue(Seq<(UnitsNet.Length Beyond, LineWeight Weight, Ratio Screening)> steps) => Steps = steps;

    public Seq<(UnitsNet.Length Beyond, LineWeight Weight, Ratio Screening)> Steps { get; }

    [MethodShape]
    public static Fin<DepthCue> Validated(Seq<(UnitsNet.Length Beyond, LineWeight Weight, Ratio Screening)> steps)
        => (Fault.Unless(steps.Head.Exists(static step => step.Beyond == UnitsNet.Length.Zero), DraftingReason.Missing, UnitsNet.Length.Zero),
            Fault.Unless(steps.Zip(steps.Tail).ForAll(static pair => pair.First.Beyond < pair.Second.Beyond && SheetBounds.Positive(pair.Second.Beyond)),
                DraftingReason.Order, steps.Map(static step => step.Beyond)))
            .Apply((_, _) => new DepthCue(steps.Strict())).As();

    public static Fin<DepthCue> Receding(UnitsNet.Length first, Option<Ratio> farthest = default)
        => Fault.Unless(SheetBounds.Positive(first), DraftingReason.Range, first).Bind(_ => Validated([
            (UnitsNet.Length.Zero, LineWeight.Wide, Ratio.FromPercent(100)),
            (first, LineWeight.Medium, Ratio.FromPercent(100)),
            (first * 2, LineWeight.Narrow, Ratio.FromPercent(100)),
            (first * 4, LineWeight.Fine, farthest.IfNone(Ratio.FromPercent(50))),
        ]));

    public StrokeStyle Stroke(LineGroup lines, UnitsNet.Length behindCut)
        => behindCut < UnitsNet.Length.Zero
            ? lines.Stroke(LineRole.InFront)
            : Steps.Filter(step => step.Beyond <= behindCut).Last.Match(
                Some: step => new StrokeStyle(LineType.Continuous, lines.Width(step.Weight), LineCap.Butt) { Screening = step.Screening },
                None: () => lines.Stroke(LineRole.Outline));
}
