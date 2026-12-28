using System.ComponentModel;
using MathNet.Numerics;
using Rasm.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VectorTip {
    [Description("Distance of the stroke's middle from the path, positive on its left")] public UnitsNet.Length Offset { get; init; }
    [Description("Share by which the nib narrows, from a round point at zero to an edge at one")] public Fraction Flattening { get; init; }
    [Description("Direction of the broad side on the page")] public Angle Angle { get; init; }
    [Description("Length over which the width grows from zero")] public UnitsNet.Length StartTaper { get; init; }
    [Description("Length over which the width falls to zero")] public UnitsNet.Length EndTaper { get; init; }
    [Description("Width of one bristle of a brushed cap and its longest reach past the end")]
    public (UnitsNet.Length Width, UnitsNet.Length Reach) Bristles { get; init; }
}

public sealed record VectorEnd(VectorCap Cap = VectorCap.Butt) {
    [Description("Farthest the line runs past its end")] public UnitsNet.Length Reach { get; init; }
    [Description("Share of that reach by which a line may fall short")] public Fraction Stray { get; init; }
    [Description("Half the dimensions of the arrowhead and how far its point leans toward its left corner, from −1 at the right to 1 at the left")]
    public (UnitsNet.Length HalfWidth, UnitsNet.Length HalfLength, float Lean) Arrow { get; init; }
}

[Description("Factors on the two half widths at a share of a contour's length. Without a tip the stroke's own tip applies")]
public sealed record VectorStation(Fraction At, float Left = 1f, float Right = 1f) {
    public Option<VectorTip> Tip { get; init; }
}

public sealed record VectorStroke(VectorPaint Paint, UnitsNet.Length Width) {
    [Description("User lengths follow the shape, drawing lengths follow the view and pixel lengths stay on the sheet at any scale")]
    public VectorUnit Unit { get; init; }
    [Description("For a length relative to the viewport, the length that covers the whole chosen side")]
    public UnitsNet.Length ViewportSpan { get; init; } = VectorDrawing.UserUnit;
    public VectorTip Tip { get; init; } = new();
    public VectorEnd Start { get; init; } = new();
    public VectorEnd End { get; init; } = new();
    [Description("Changes of width and tip in order along the contour")]
    public Seq<VectorStation> Stations { get; init => field = toSeq(value.OrderBy(static row => (float)row.At)).Strict(); }
    public VectorJoin Join { get; init; }
    [Description("Longest miter as a multiple of the width, a bevel beyond it")] public float MiterLimit { get; init; } = 4f;
    [Description("Lengths drawn and left out by turns, a dot at 0. An odd list runs twice, and one that leaves nothing out is solid. Signs do not count, so the pattern of a drafting line fits")]
    public Seq<UnitsNet.Length> Dashes { get; init; }
    [Description("Length into the pattern at which the path starts")] public UnitsNet.Length DashPhase { get; init; }
    [Description("Fit whole repeats between the ends, with a dash at either end of an open line")] public bool FitDashes { get; init; }
    [Description("Length over which the ends of a dash fade on a ribbon")] public UnitsNet.Length DashFade { get; init; }

    [Description("An even number of runs and the phase in the given measure. A solid line has none. Give the measured length of the path to fit the repeats to it")]
    public (Seq<double> Runs, double Phase) Dashed(Func<UnitsNet.Length, double> measure, double path = 0d, bool closed = false) {
        Seq<double> once = Dashes.Map(dash => double.Abs(measure(dash))).Strict();
        Seq<double> runs = int.IsOddInteger(once.Count) ? (once + once).Strict() : once;
        return runs.Map(static (run, index) => int.IsOddInteger(index) ? run : 0d).Exists(static gap => gap > 0d) ? Repeated() : ([], 0d);

        (Seq<double> Runs, double Phase) Repeated() {
            double period = runs.Sum(static run => run);
            double phase = Euclid.Modulus(measure(DashPhase), period);
            double first = closed ? 0d : runs[0];
            double repeats = double.Max(first > 0d ? 0d : 1d, double.Round((path - first) / period, MidpointRounding.AwayFromZero));
            double fit = path / (period * repeats + first);
            return FitDashes && path > 0d ? (runs.Map(run => run * fit).Strict(), closed ? phase * fit : 0d) : (runs, phase);
        }
    }
}
