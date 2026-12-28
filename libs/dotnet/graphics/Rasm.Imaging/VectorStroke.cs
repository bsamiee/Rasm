using MathNet.Numerics;
using Rasm.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VectorTip {
    public UnitsNet.Length Offset { get; init; }
    public Fraction Flattening { get; init; }
    public Angle Angle { get; init; }
    public UnitsNet.Length StartTaper { get; init; }
    public UnitsNet.Length EndTaper { get; init; }
    public (UnitsNet.Length Width, UnitsNet.Length Reach) Bristles { get; init; }
}

public sealed record VectorEnd(VectorCap Cap = VectorCap.Butt) {
    public UnitsNet.Length Reach { get; init; }
    public Fraction Stray { get; init; }
    public (UnitsNet.Length HalfWidth, UnitsNet.Length HalfLength, float Lean) Arrow { get; init; }
}

public sealed record VectorStation(Fraction At, float Left = 1f, float Right = 1f) {
    public Option<VectorTip> Tip { get; init; }
}

public sealed record VectorStroke(VectorPaint Paint, UnitsNet.Length Width) {
    public VectorUnit Unit { get; init; }
    public UnitsNet.Length ViewportSpan { get; init; } = VectorDrawing.UserUnit;
    public VectorTip Tip { get; init; } = new();
    public VectorEnd Start { get; init; } = new();
    public VectorEnd End { get; init; } = new();
    public Seq<VectorStation> Stations { get; init => field = toSeq(value.OrderBy(static row => (float)row.At)).Strict(); }
    public VectorJoin Join { get; init; }
    public float MiterLimit { get; init; } = 4f;
    public Seq<UnitsNet.Length> Dashes { get; init; }
    public UnitsNet.Length DashPhase { get; init; }
    public bool FitDashes { get; init; }
    public UnitsNet.Length DashFade { get; init; }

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
